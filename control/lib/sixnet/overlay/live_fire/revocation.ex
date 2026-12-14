defmodule Sixnet.Overlay.LiveFire.Revocation do
  @moduledoc """
  Master §4.4's two-second revocation, measured against a node that is really
  on the network.

  `Sixnet.Overlay.Revocation` already proves the LOCAL half in the suite:
  `revoke_runtime/1` ends the node, its runtime tokens and its reach grants in
  one transaction, inside two seconds, and survives a head that refuses the
  delete (`test/sixnet/overlay/revocation_test.exs`). What no test can say
  is when the rest of the world agrees — the head still holds the node until
  the out-of-band delete or the render reaches it, and a proxy the sandbox is
  already using keeps working until its address stops resolving. This scenario
  clocks that: from the `revoked` event to the moment the head and the
  projection each agree the node is gone, and then whether a real dial through
  the node's own proxy is refused.

  ## It does not stand a node up

  A case node is joined by a `connector` process the operator owns, so this
  takes one that is already there. `bin/overlay-dev` mints an enrollment for a
  fresh case runtime and prints its `agent_runs` id on the line

      case runtime  <uuid>

  — that uuid is `:run_id`. `bin/overlay-dev --run` prints the same line and
  then runs the connector in the foreground, which is the shortest path to a
  node this can revoke. A runtime enrols once, so every attempt needs its own
  fresh `bin/overlay-dev`.

  ## Two clocked legs, and a third that is proof rather than a measurement

  The SLA is measured on the two PLATFORM legs, each with its own clock from
  the `revoked` event's `inserted_at`: the grant going inactive, and the head
  answering absent. `< 2000 ms` applies to the LATER of the two, which is what
  master §4.4 means by revocation taking effect within two seconds.

  The dial is not one of them. It runs ONCE, after both platform legs hold, and
  it is asked a different question: is the node still reachable? A tsnet dial
  to a departed peer does not refuse, it stalls, so the dial costs its whole
  `--max-time` and reports a number that measures curl rather than the overlay
  (S9 Phase D, finding 6: a dial run on every poll floored the whole scenario
  at the very ceiling it was checking). Its milliseconds are reported and
  bounded, never compared to the SLA.

  ## The dial leg is optional, and says so when it is missing

  Without `:proxy` the scenario measures the head and the projection only, and
  reports the dial leg `SKIPPED` in the pass text — a PASS nobody should read
  as broader than it is. With `--proxy http://127.0.0.1:<port>`, the case
  node's own `connector proxy` address, it first proves the path works and
  then requires it to break: exactly the two curls the S6 staging egress check
  ran by hand (`docs/plans/2026-09-05-overlay-s6-staging-egress-livecheck.md`).

  That first curl is POLLED, not attempted once. A cold tunnel's first CONNECT
  takes seconds — over five, measured — while every later one takes about two
  hundred milliseconds (S9 Phase D, finding 2), so a single bounded pre-dial
  would report a working proxy as broken. `warm_up/2` gives it `:warmup_ms` to
  come up, with a generous per-attempt ceiling; only a proxy that never answers
  inside that window fails the scenario.

  The dial is `curl` and not `Req` on purpose. Every request this app makes
  leaves through `Sixnet.Net.request/3`, which refuses a plain-http
  destination and would need a policy exemption to reach a loopback proxy —
  and the thing under test is a `CONNECT` tunnel through somebody else's
  process, not an HTTP call this app is making. `:dial` replaces the shell-out
  under test, the same seam `Sixnet.Overlay.LiveFire.perform/3` gives its
  runner.

  ## Not unit-tested, and which parts are

  The live path needs a connector process this repository does not own, so it
  is not exercised by the suite. `observe/3`, `settled?/1`, `verdict/3` and `warm_up/2` carry the
  whole of the judgement and are unit-tested over injected readers and an
  injected dial.
  """

  import Ecto.Query

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.LiveFire
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  @name :revocation

  # Master §4.4. The local transaction is already asserted against it
  # (`revocation_test.exs`); this is the same ceiling applied to the world's
  # agreement, which is the number that was never measured.
  @sla_ms 2_000

  # How long the platform legs are waited for before the scenario reports what
  # it was still seeing. Five times the SLA: a head that has not caught up in
  # ten seconds is not slow, it is a finding.
  @default_timeout_ms 10_000

  @poll_every_ms 100

  # How long a cold tunnel is given to come up before the scenario starts, and
  # the ceiling on each of those attempts. Thirty seconds is six warm-up curls
  # of the shape finding 2 measured, which is a tunnel that is never coming up.
  @default_warmup_ms 30_000
  @warmup_max_time_seconds 10

  # The allowlisted host `bin/overlay-dev --egress` and the S6 staging check
  # both use, and the two-second bound the S6 curls were timed with. Past
  # revocation this is a ceiling on a stall, not a latency to beat.
  @dial_url "https://api.github.com/zen"
  @dial_max_time_seconds 2

  @typedoc """
  One clocked platform leg: the last thing its reader said, and the instant of
  the FIRST poll at which it held. `held_at` is `nil` until it does.
  """
  @type leg :: %{seen: term(), held_at: DateTime.t() | nil}

  @typedoc """
  The two platform legs, clocked separately. The grant holds at `:inactive`,
  the head at `{:ok, :absent}`.
  """
  @type legs :: %{grant: leg(), head: leg()}

  @typedoc """
  What the one dial said. `:skipped` when the scenario was given no proxy;
  `:not_reached` when a platform leg never held, so the dial was never run.
  """
  @type dial_outcome ::
          :skipped
          | :not_reached
          | {:fail_closed, non_neg_integer(), term()}
          | {:reachable, non_neg_integer()}

  @typedoc """
  This scenario's judgement — a `Sixnet.Overlay.LiveFire.outcome/0`, narrowed:
  a revocation that was measured either met §4.4 or did not, and there is
  nothing here to skip.
  """
  @type verdict :: {:pass, String.t()} | {:fail, String.t()}

  @doc """
  Revoke the runtime named by `:run_id` and clock the world's agreement.

  Options:

    * `:run_id` — required, an `agent_runs` id whose case node has joined. See
      the moduledoc for where `bin/overlay-dev` prints it.
    * `:proxy` — the case node's `connector proxy` as an `HTTPS_PROXY` URL
      (`http://host:port`). Given, the dial leg runs; omitted, it is `SKIPPED`.
    * `:timeout_ms` — how long the platform legs are waited for (default
      #{@default_timeout_ms}).
    * `:warmup_ms` — how long the pre-dial is given to bring a cold tunnel up
      before anything is revoked (default #{@default_warmup_ms}).
    * `:head`, `:revoke`, `:dial` — the three seams, for tests and for an
      operator reproducing a failure by hand.

  Answers a `Sixnet.Overlay.LiveFire` report. A pass carries all three legs'
  measured milliseconds as its `:reason`, which `format/1` prints: the
  scenario's whole claim is those numbers, so they travel on the PASS line an
  operator pastes rather than only in whatever ran it.
  """
  @spec run(keyword()) :: LiveFire.report()
  def run(opts \\ []) do
    :ok = LiveFire.refuse_production!()

    started_at = System.monotonic_time(:millisecond)

    LiveFire.report(@name, started_at, scenario(opts))
  end

  @doc """
  The zero of the per-leg record: neither leg read, neither held.
  """
  @spec pending_legs() :: legs()
  def pending_legs do
    %{grant: %{seen: nil, held_at: nil}, head: %{seen: nil, held_at: nil}}
  end

  @doc """
  Fold one poll's readings into `legs`, stamping a leg that has just held `at`.

  Each reader is a 0-arity fun, which is what lets the live scenario and the
  suite ask the same question of different worlds. A leg that has already held
  is NOT read again: the number this scenario reports is the first poll at
  which the leg held, and re-reading could only overwrite it.

  A head that could not be ASKED has not held: it has said nothing about the
  node, which is not the same as saying it has forgotten it.
  """
  @spec observe(legs(), keyword(), DateTime.t()) :: legs()
  def observe(legs, readers, at) do
    %{
      grant: observe_leg(legs.grant, Keyword.fetch!(readers, :grant), &(&1 == :inactive), at),
      head: observe_leg(legs.head, Keyword.fetch!(readers, :head), &(&1 == {:ok, :absent}), at)
    }
  end

  defp observe_leg(%{held_at: %DateTime{}} = leg, _reader, _holds?, _at), do: leg

  defp observe_leg(leg, reader, holds?, at) do
    seen = reader.()

    if holds?.(seen), do: %{seen: seen, held_at: at}, else: %{leg | seen: seen}
  end

  @doc """
  Have both platform legs held? Only then is the dial worth running.
  """
  @spec settled?(legs()) :: boolean()
  def settled?(legs) do
    match?(%DateTime{}, legs.grant.held_at) and match?(%DateTime{}, legs.head.held_at)
  end

  @doc """
  Master §4.4 applied to the two platform legs, plus what the dial then said.

  Each leg is clocked from `revoked_at`, and the ceiling applies to the LATER
  of the two: strictly under #{@sla_ms} ms passes, #{@sla_ms} ms itself does
  not, because the master states the SLA as a ceiling the system stays under
  rather than a deadline it may land on.

  The dial is judged, not timed: it must fail (the node is gone, so nothing
  should reach through it) and its milliseconds are reported for the record.
  A pass with the dial leg `SKIPPED` is a narrower claim than one without, and
  reads that way. A fail names the leg that missed and what was last seen.
  """
  @spec verdict(legs(), DateTime.t(), dial_outcome()) :: verdict()
  def verdict(legs, revoked_at, dial) do
    case Enum.filter([:grant, :head], &is_nil(legs[&1].held_at)) do
      [] -> settled_verdict(legs, revoked_at, dial)
      missed -> {:fail, missed_text(legs, revoked_at, missed)}
    end
  end

  @doc """
  Poll `dial` until it works, or `:warmup_ms` passes.

  `{:ok, :dialed}` once one attempt succeeds, `{:fail, reason}` if none does.
  A cold tunnel's first CONNECT can take longer than a bounded dial's whole
  ceiling, so this is what stands between a warming proxy and a scenario that
  reports it broken.

  Options: `:warmup_ms` (default #{@default_warmup_ms}), `:every_ms`.
  """
  @spec warm_up((-> :ok | {:error, term()}), keyword()) :: {:ok, :dialed} | {:fail, String.t()}
  def warm_up(dial, opts \\ []) when is_function(dial, 0) do
    warmup_ms = Keyword.get(opts, :warmup_ms, @default_warmup_ms)

    poll =
      LiveFire.poll_until(fn -> attempt(dial) end,
        deadline_ms: warmup_ms,
        every_ms: Keyword.get(opts, :every_ms, @poll_every_ms)
      )

    case poll do
      {:ok, :dialed} ->
        {:ok, :dialed}

      {:error, {:deadline, last}} ->
        {:fail,
         "the node's proxy never worked in #{warmup_ms} ms of warm-up before revocation, " <>
           "last #{inspect(last)}"}
    end
  end

  defp attempt(dial) do
    case dial.() do
      :ok -> {:ok, :dialed}
      other -> other
    end
  end

  defp settled_verdict(legs, revoked_at, dial) do
    elapsed = %{
      grant: since(legs.grant, revoked_at),
      head: since(legs.head, revoked_at)
    }

    {slowest, slowest_ms} = Enum.max_by(elapsed, fn {_leg, ms} -> ms end)

    legs_text = "#{leg_phrase(:grant, elapsed.grant)}, #{leg_phrase(:head, elapsed.head)}"

    if slowest_ms >= @sla_ms do
      {:fail,
       "#{legs_text} — #{leg_phrase(slowest, slowest_ms)}, the later of the two, is over " <>
         "master §4.4's #{@sla_ms} ms ceiling"}
    else
      dial_verdict(legs_text, dial)
    end
  end

  defp dial_verdict(legs_text, :skipped),
    do: {:pass, "#{legs_text}, dial leg SKIPPED (no --proxy was given)"}

  defp dial_verdict(legs_text, {:fail_closed, ms, _reason}),
    do: {:pass, "#{legs_text}, dial refused after #{ms} ms (fail-closed)"}

  defp dial_verdict(legs_text, {:reachable, ms}) do
    {:fail,
     "#{legs_text}, but the dial still succeeded after #{ms} ms — the revoked node's proxy " <>
       "is still reaching the world"}
  end

  defp missed_text(legs, revoked_at, missed) do
    never =
      Enum.map_join(missed, " and ", fn leg ->
        "the #{leg} leg never held (last seen #{inspect(legs[leg].seen)})"
      end)

    case Enum.reject([:grant, :head], &(&1 in missed)) do
      [] ->
        never

      held ->
        "#{never}; #{Enum.map_join(held, ", ", &leg_phrase(&1, since(legs[&1], revoked_at)))}"
    end
  end

  defp since(%{held_at: %DateTime{} = at}, revoked_at),
    do: DateTime.diff(at, revoked_at, :millisecond)

  defp leg_phrase(:grant, ms), do: "grant inactive +#{ms} ms"
  defp leg_phrase(:head, ms), do: "head absent +#{ms} ms"

  defp scenario(opts) do
    with {:ok, run} <- load_run(opts),
         {:ok, node} <- load_node(run),
         :ok <- head_lists(opts, node),
         {:ok, dial} <- warm_dial(opts) do
      revoke_and_clock(opts, run, node, dial)
    end
  end

  # `:run_id` and not a runtime struct: the operator has a uuid off a terminal,
  # and the scenario is the thing that knows which row it names.
  defp load_run(opts) do
    case Keyword.get(opts, :run_id) do
      nil ->
        {:fail,
         "no runtime to revoke: pass --run <agent_runs id>, which bin/overlay-dev " <>
           "prints as \"case runtime <uuid>\""}

      run_id ->
        case Repo.get(Subject, run_id) do
          nil -> {:fail, "no agent_runs row #{run_id}"}
          %Subject{kind: "runtime"} = run -> {:ok, run}
        end
    end
  end

  # `node_with_presence/1` is the mothership's own join evidence — the
  # active case node for the runtime that has heartbeated at least once — so it
  # answers "is there a node" and "did it actually join" in one read. A node
  # holding no active grant has no address in any organization and is nothing
  # this could measure the death of.
  defp load_node(%Subject{kind: "runtime", id: run_id} = run) do
    case Overlay.node_with_presence(run) do
      {:error, :not_yet} -> {:fail, "run has no active node (#{run_id})"}
      {:ok, %Node{} = node} -> node_with_active_grant(node, run_id)
    end
  end

  defp node_with_active_grant(%Node{} = node, run_id) do
    case grant_status(node.id) do
      :active ->
        {:ok, node}

      :inactive ->
        {:fail, "run has no active node (#{run_id}): the node's grants are already inactive"}
    end
  end

  defp head_lists(opts, %Node{head_node_id: head_node_id}) do
    case head_reader(opts, head_node_id).() do
      {:ok, :present} ->
        :ok

      other ->
        {:fail,
         "head does not list the node before revocation " <>
           "(#{head_node_id}: #{inspect(other)})"}
    end
  end

  # The dial leg proves the path WORKS before it is asked to prove it broke. A
  # proxy that was already refusing would make the dial hold on nothing and the
  # measurement mean nothing — so this is polled, with a per-attempt ceiling
  # generous enough for a tunnel's first CONNECT.
  defp warm_dial(opts) do
    case Keyword.get(opts, :proxy) do
      nil ->
        {:ok, :skipped}

      proxy ->
        case warm_up(dial_reader(opts, proxy, @warmup_max_time_seconds), opts) do
          {:ok, :dialed} -> {:ok, {:dialed, dial_reader(opts, proxy, @dial_max_time_seconds)}}
          {:fail, reason} -> {:fail, reason}
        end
    end
  end

  defp revoke_and_clock(opts, run, node, dial) do
    with {:ok, _revoked} <- revoke(opts, run),
         {:ok, revoked_at} <- revoked_at(node) do
      legs = await_legs(opts, node)

      verdict(legs, revoked_at, dial_after(legs, dial))
    end
  end

  # `{:ok, :already_revoked}` is idempotence answering a caller that asked
  # twice; here it means the node this scenario measured went away between the
  # read and the revoke, and there is no `revoked` event of ours to clock from.
  defp revoke(opts, run) do
    case revoker(opts).(run) do
      {:ok, :already_revoked} ->
        {:fail, "the runtime was already revoked before this scenario reached it"}

      {:ok, revoked} ->
        {:ok, revoked}

      {:error, reason} ->
        {:fail, "revoke_runtime refused: #{inspect(reason)}"}
    end
  end

  # No dial here: it is the FINDING-6 stall, and running it on every poll would
  # floor every leg's number at the dial's own ceiling.
  defp await_legs(opts, %Node{} = node) do
    readers = [
      grant: fn -> grant_status(node.id) end,
      head: head_reader(opts, node.head_node_id)
    ]

    deadline = monotonic_ms() + Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    poll_legs(pending_legs(), readers, deadline)
  end

  defp poll_legs(legs, readers, deadline) do
    legs = observe(legs, readers, DateTime.utc_now())
    remaining = deadline - monotonic_ms()

    if settled?(legs) or remaining <= 0 do
      legs
    else
      Process.sleep(min(@poll_every_ms, remaining))
      poll_legs(legs, readers, deadline)
    end
  end

  # Once, and only once both platform legs hold: what it answers is whether the
  # node is still reachable, and a dial before the world has agreed would be
  # asking a question nobody has finished answering.
  defp dial_after(legs, dial) do
    if settled?(legs), do: dial_once(dial), else: :not_reached
  end

  defp dial_once(:skipped), do: :skipped

  defp dial_once({:dialed, dial}) do
    started_at = monotonic_ms()
    outcome = dial.()
    elapsed_ms = monotonic_ms() - started_at

    case outcome do
      :ok -> {:reachable, elapsed_ms}
      {:error, reason} -> {:fail_closed, elapsed_ms, reason}
    end
  end

  defp head_reader(opts, head_node_id) do
    case Keyword.get(opts, :head) do
      nil -> fn -> Client.node(head_node_id) end
      head when is_function(head, 0) -> head
    end
  end

  defp revoker(opts) do
    case Keyword.get(opts, :revoke) do
      nil -> &Overlay.request_runtime_revocation/1
      revoke when is_function(revoke, 1) -> revoke
    end
  end

  # One `CONNECT` through the node's own proxy, bounded: `max_time_seconds` is
  # generous while the tunnel is warming and tight afterwards, when a stalled
  # dial is the expected shape and the wait is pure cost.
  defp dial_reader(opts, proxy, max_time_seconds) do
    case Keyword.get(opts, :dial) do
      nil -> fn -> curl(proxy, Keyword.get(opts, :dial_url, @dial_url), max_time_seconds) end
      dial when is_function(dial, 0) -> dial
    end
  end

  defp curl(proxy, url, max_time_seconds) do
    args = ["-sS", "-o", "/dev/null", "--max-time", to_string(max_time_seconds), url]

    case System.cmd("curl", args,
           env: [{"HTTPS_PROXY", proxy}, {"https_proxy", proxy}],
           stderr_to_stdout: true
         ) do
      {_output, 0} -> :ok
      {output, status} -> {:error, {:curl, status, String.trim(output)}}
    end
  end

  # The projection, not the ledger: what a reader of `node_grants` sees is what
  # every address lookup sees. A node holds a grant per organization and all of
  # them die together, so one still active is not yet revoked.
  defp grant_status(node_id) do
    active =
      Repo.aggregate(
        from(grant in NodeGrant, where: grant.node_id == ^node_id and grant.status == :active),
        :count
      )

    if active == 0, do: :inactive, else: :active
  end

  # The clock's zero, and it comes from the ledger rather than from a
  # `monotonic_time` around the call: the revocation is a fact with an instant,
  # and the SLA is measured from when it happened, not from when this process
  # got its reply. `node_events` has no reader of its own — the only one is
  # `Sixnet.Overlay.Inspection.timeline/2`, which is org-scoped and merges
  # six ledgers — so this asks for the one event it needs.
  defp revoked_at(%Node{id: node_id}) do
    query =
      from(event in NodeEvent,
        where: event.node_id == ^node_id and event.kind == "revoked",
        order_by: [desc: event.seq],
        limit: 1,
        select: event.inserted_at
      )

    case Repo.one(query) do
      nil -> {:fail, "the revocation appended no revoked event for node #{node_id}"}
      %DateTime{} = at -> {:ok, at}
    end
  end

  defp monotonic_ms, do: System.monotonic_time(:millisecond)
end
