defmodule Sixnet.Overlay.LiveFire do
  @moduledoc """
  The shared parts of the overlay live-fire scenarios: the production refusal,
  condition-based polling, the PASS/FAIL/SKIPPED report, the seam by which
  something out there is made to happen, and the one change a scenario appends
  to give an absent head something to catch up on (`republish_world/0`).

  Each scenario is a module under this one whose `run/1` is callable from
  `bin/sixnet eval` — a release has no Mix, and the staging database is only
  reachable from inside the app container, so the Mix tasks are dev wrappers
  and never the scenario itself.

  ## "Which deployment am I" is not an argument

  There is no `--target` and no flag that reaches production: the refusal reads
  this deployment's OWN declared public host, `PHX_HOST`, and raises on any
  `6net.io` host that is not `staging.6net.io` or `*.staging.6net.io`.

  `PHX_HOST` is the fact and the two nearby ones are not. The endpoint's
  `url: [host: …]` is the same value, but reading it here would be domain code
  reaching into a surface, which `Sixnet.Architecture.BoundaryTest` refuses.
  `:deploy_base_url` looks like the same fact and is a different one: in dev it
  is the public tunnel a laptop is reachable at, which may be a `6net.io` host
  serving a worktree.

  ## Nothing here guesses a process

  `perform/3` either prints an instruction for the operator and waits for the
  condition it names, or runs one exact command it was handed. It never matches
  a process by name and never kills something it did not start.
  """

  import Ecto.Query

  alias Sixnet.Overlay.LiveFire.ProductionError
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  @type outcome :: :pass | {:pass, term()} | {:fail, term()} | {:skipped, term()}

  @type report :: %{
          name: atom() | String.t(),
          status: :pass | :fail | :skipped,
          elapsed_ms: integer(),
          reason: nil | term()
        }

  @doc """
  `:ok`, or raise `ProductionError` when this deployment is production.

  Every scenario's `run/1` calls this first.
  """
  @spec refuse_production!() :: :ok
  def refuse_production! do
    host = configured_host()

    if production_host?(host) do
      raise ProductionError, host: host
    else
      :ok
    end
  end

  @doc """
  Is `host` a production host?

  Every `6net.io` host is, the apex included — the deployment answers to
  more names than a short allowlist would remember (`admin`, `www`, `head`,
  `derp`) — and the two staging shapes are the only exceptions. Everything
  else, loopback and worktree hosts among them, passes.
  """
  @spec production_host?(String.t()) :: boolean()
  def production_host?(host) when is_binary(host) do
    host = host |> String.trim() |> String.downcase()

    sixnet_io?(host) and not staging?(host)
  end

  @doc """
  Call `fun` until it returns `{:ok, value}`, or the deadline passes.

  `{:ok, value}` comes back as-is; anything else is a not-yet and is polled
  again after `:every_ms` (default 100). On the deadline the answer is
  `{:error, {:deadline, last}}` carrying the last thing `fun` returned, so a
  failing scenario reports what it was still seeing. Nothing raises here: what
  a missed condition means is the scenario's to say.

  Options: `:deadline_ms` (required), `:every_ms`.
  """
  @spec poll_until((-> {:ok, term()} | term()), keyword()) ::
          {:ok, term()} | {:error, {:deadline, term()}}
  def poll_until(fun, opts) when is_function(fun, 0) do
    deadline = monotonic_ms() + Keyword.fetch!(opts, :deadline_ms)
    every_ms = Keyword.get(opts, :every_ms, 100)

    do_poll_until(fun, deadline, every_ms)
  end

  @doc """
  One scenario's verdict, clocked from `started_at_monotonic_ms`.

  `{:pass, reason}` is a pass that saw something worth reporting and did not
  assert on it — a count the scenario is not entitled to a number for, because
  a dev installation may honestly have none of whatever was counted. It is a
  note, never a condition: anything a scenario is willing to fail on belongs in
  the predicate it polls, not in this string.
  """
  @spec report(atom() | String.t(), integer(), outcome()) :: report()
  def report(name, started_at_monotonic_ms, outcome) when is_integer(started_at_monotonic_ms) do
    {status, reason} = status_and_reason(outcome)

    %{
      name: name,
      status: status,
      elapsed_ms: monotonic_ms() - started_at_monotonic_ms,
      reason: reason
    }
  end

  @doc """
  The one line a Mix wrapper prints and the E1 commit body pastes.
  """
  @spec format(report()) :: String.t()
  def format(%{status: :pass, name: name, elapsed_ms: elapsed_ms, reason: nil}),
    do: "PASS #{name} (#{elapsed_ms} ms)"

  def format(%{status: :pass, name: name, elapsed_ms: elapsed_ms, reason: reason}),
    do: "PASS #{name} (#{elapsed_ms} ms): #{reason_text(reason)}"

  def format(%{status: :fail, name: name, reason: reason}),
    do: "FAIL #{name}: #{reason_text(reason)}"

  def format(%{status: :skipped, name: name, reason: reason}),
    do: "SKIPPED #{name}: #{reason_text(reason)}"

  @doc """
  Make the thing happen, then wait for `condition`.

  Two ways, and no third:

    * `manual: true` prints `instruction` — a sentence telling the operator
      exactly what to run — and polls `condition`. This is how a staging
      accessory is rebooted: the code does not hold the operator's kamal.
    * `command: {exe, args}` runs that one command with `stderr_to_stdout: true`
      and polls `condition` on exit 0. A non-zero exit is
      `{:error, {:command, status, output}}` and nothing is polled. `:runner` (a
      2-arity fun taking the exe and the args, answering as `System.cmd/3` does)
      replaces the shell-out under test.

  With neither, `{:error, :no_way_to_perform}`: a scenario that cannot say how
  something is stopped does not go looking for it by name.

  The remaining options are `poll_until/2`'s.
  """
  @spec perform(keyword(), String.t(), (-> {:ok, term()} | term())) ::
          {:ok, term()} | {:error, term()}
  def perform(opts, instruction, condition)
      when is_binary(instruction) and is_function(condition, 0) do
    manual? = Keyword.get(opts, :manual, false)
    command = Keyword.get(opts, :command)

    cond do
      manual? ->
        IO.puts(instruction)
        poll_until(condition, opts)

      is_tuple(command) ->
        run_command(command, opts, condition)

      true ->
        {:error, :no_way_to_perform}
    end
  end

  @nothing_rendered "no active node has a rendered World to republish"

  @doc """
  Re-publishes the newest active node's own current World, one revision on.

  `{:ok, seq}` — the `overlay_changes` row this appended — or
  `{:skipped, reason}` on an installation where no active node has a rendered
  World yet, which is the ordinary state of a fresh worktree.

  ## Why this may write through `Store`, and what it must never grow into

  A scenario that takes the head away has to give it something to catch up on,
  or it proves only that the head boots.
  `Sixnet.Overlay.Render.Store.put_world/4` is the only writer of
  `overlay_changes`, and it writes a change and a World revision together by
  design: a change with no revision is a cursor pointing at nothing. There is
  therefore no bare change-append to borrow, and this is the least invasive
  thing there is — it re-publishes the newest active node's **own current
  document** under the next revision number, so what the head fetches back is
  byte-identical to what it already holds apart from the counter it exists to
  track.

  That makes this the one caller of `Store`'s writes outside
  `Sixnet.Overlay.RenderWorker`, which is a claim worth being uncomfortable
  about. It is allowed because the row it writes is derived state with no
  product meaning: no ledger event, no grant, no node state, no render
  watermark, and a document byte-identical to the one already served.
  `RenderWorker`'s own `moved?/2` compares documents with `"revision"`
  deleted, so the next real render of that node reports `:unchanged` and spends
  no further seq, and retention prunes the revision like any other superseded
  one. What it must never become is a shortcut for changing what a node is
  told — that is the renderer's, through a fact.

  The read and the write are under one `overlay:render` lock, like every other
  writer of these tables, so the revision this stamps is the one the write
  actually allocates. The renderer stamps that number INTO the document, so
  leaving the old one behind would serve the head a World whose revision
  disagreed with its own row.
  """
  @spec republish_world() :: {:ok, pos_integer()} | {:skipped, String.t()}
  def republish_world do
    outcome =
      AfterCommit.transact(fn ->
        Store.lock!(Repo)

        case newest_world() do
          nil -> {:error, :nothing_rendered}
          %WorldRevision{} = latest -> republish(latest)
        end
      end)

    case outcome do
      {:ok, seq} -> {:ok, seq}
      {:error, :nothing_rendered} -> {:skipped, @nothing_rendered}
    end
  end

  defp republish(%WorldRevision{} = latest) do
    rendered = Map.put(latest.rendered, "revision", latest.revision + 1)

    with {:ok, {_world, change}} <-
           Store.put_world(Repo, latest.node_id, latest.renderer_version, rendered),
         do: {:ok, change.seq}
  end

  # The newest revision written for an active node, which is that node's
  # latest: revisions per node only ever increase, and the `overlay:render`
  # lock this is read under is what orders them. A revoked node's World is
  # never re-served — it has no place anywhere and the head has already been
  # told to forget it.
  defp newest_world do
    Repo.one(
      from(revision in WorldRevision,
        join: node in Node,
        on: node.id == revision.node_id,
        where: node.status == :active,
        order_by: [desc: revision.at, desc: revision.revision],
        limit: 1
      )
    )
  end

  defp run_command({exe, args}, opts, condition) do
    runner = Keyword.get(opts, :runner, &default_runner/2)

    case runner.(exe, args) do
      {_output, 0} -> poll_until(condition, opts)
      {output, status} -> {:error, {:command, status, output}}
    end
  end

  defp default_runner(exe, args), do: System.cmd(exe, args, stderr_to_stdout: true)

  defp do_poll_until(fun, deadline, every_ms) do
    case fun.() do
      {:ok, value} ->
        {:ok, value}

      last ->
        remaining = deadline - monotonic_ms()

        if remaining <= 0 do
          {:error, {:deadline, last}}
        else
          Process.sleep(min(every_ms, remaining))
          do_poll_until(fun, deadline, every_ms)
        end
    end
  end

  # A deployment declares the host it is served at in `PHX_HOST`, which
  # `config/runtime.exs` feeds straight into the endpoint's `url: [host: …]`;
  # both kamal destinations set it (`config/deploy.{production,staging}.yml`).
  # A checkout that declares none is a laptop, and says so.
  defp configured_host, do: System.get_env("PHX_HOST", "localhost")

  defp sixnet_io?(host),
    do: host == "6net.io" or String.ends_with?(host, ".6net.io")

  defp staging?(host),
    do: host == "staging.6net.io" or String.ends_with?(host, ".staging.6net.io")

  defp status_and_reason(:pass), do: {:pass, nil}
  defp status_and_reason({:pass, reason}), do: {:pass, reason}
  defp status_and_reason({:fail, reason}), do: {:fail, reason}
  defp status_and_reason({:skipped, reason}), do: {:skipped, reason}

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  defp monotonic_ms, do: System.monotonic_time(:millisecond)
end
