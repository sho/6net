defmodule Sixnet.Overlay.LiveFire.HeadRestart do
  @moduledoc """
  S9 Phase D's head-restart scenario: take the head away, watch it go, put it
  back, and watch it reconcile from its own cursor.

  The claim under test is the one the whole registry channel rests on — a head
  is disposable. It holds no truth this app cannot regenerate, so losing it
  costs an outage and nothing else: the replacement resumes from the cursor
  recorded here, catches up on what it missed, and the data plane goes on
  talking through it all.

  `run/1` is live-fire and is not unit-tested against a real head — it stops one
  and waits for one. Everything
  it decides WITH is pure and is tested in full, and the shape of the run
  around it is tested against an injected `:ping` and `:runner`.

  ## The outage has to be SEEN

  A scenario that issues a restart and then waits for convergence is not
  measuring a restart. The head's own changes stream has a fifteen-minute
  response deadline; when it lapses the head reconnects, full-refreshes every
  cached World and stamps its cursor — which satisfies convergence exactly as a
  restart would. A staging run once reported `PASS head_restart (192706 ms)`
  with nobody having restarted anything.

  So the outage is a *precondition*, polled for like any other: after the
  restart is issued, `ping` is asked until it FAILS, and the instant it first
  fails is the instant convergence is judged against. A head that answered
  throughout is a fail — `"no outage was observed"` — because a restart nothing
  could see is not evidence of anything.

  ## What can be observed from here, and what cannot

  The head's own cached World is **not** readable from this side.
  `Sixnet.Overlay.head_world/1` reads the revision THIS app stored, not the
  copy the head holds, so "every node's cached World matches `world_revisions`"
  — which is what the S9 plan asked for — is not a question Sixnet can ask.
  What it can ask is the control plane's own record of the head's progress:

    1. `Sixnet.Overlay.Head.Client.ping/1` answers, then stops answering,
       then answers again;
    2. `Sixnet.Overlay.Head.Cursor` shows a `served_at` later than the
       instant the head went away — a head that came back and served — and an
       `acked_seq` at or past the change appended during the outage.

  Both together are convergence. Either alone is not: a cursor that moved
  without `served_at` moving is a stale row, and a `served_at` that moved
  without the seq catching up is a head that reconnected and fell behind.

  ## The change made during the outage

  A restart that had nothing to catch up on would prove only that the head
  boots, so one change is appended while it is away through
  `Sixnet.Overlay.LiveFire.republish_world/0`, whose own doc is where the
  reasons that door may be written through at all — and what it must never grow
  into — are set out.

  It is appended once `ping` has actually failed, not merely once the restart
  was issued, so *"a change was appended while the head was down"* is a sentence
  about something that happened rather than about something that was asked for.

  An installation with no rendered World to re-serve — a fresh worktree — skips
  that leg and measures convergence against the tail as it stood.

  ## Why the command runs concurrently

  `bin/overlay-head --restart` rebuilds and returns having already started the
  replacement, so the whole outage lives INSIDE the command. Waiting for it to
  exit before the first ping is how dev masked the weakness staging exposed.
  The command is therefore started with `Task.async` — through the injectable
  `:runner` — and the outage is polled for while it runs; it is reaped once the
  head is back, and a non-zero exit fails the scenario then.

  `Sixnet.Overlay.LiveFire.perform/3` is deliberately not used here: its
  contract is "run the command, and poll only on exit 0", which is the wrong
  order for a restart whose outage is inside the command, and is right for
  every other scenario.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Head.Cursor
  alias Sixnet.Overlay.LiveFire
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Repo

  # The fork reconnects with a 3 s backoff doubling to 60 s, and every
  # reconnect full-refreshes every cached World, so a head that comes back
  # while the backoff is at its widest is still a head that converges — two
  # minutes covers it with room for the rebuild `--restart` does first.
  @default_timeout_ms 120_000

  # How long the head has to go away. An operator restarting staging by hand
  # gets the same two minutes; a command that has already been started gets
  # thirty seconds, which is longer than `--restart` takes to reach its stop.
  @manual_down_timeout_ms 120_000
  @command_down_timeout_ms 30_000

  # A second between asks, for the two polls that wait for something to settle.
  # `poll_until/2`'s hundred milliseconds is right for a condition read out of a
  # struct and wrong for one that dials a head over HTTP.
  @poll_every_ms 1_000

  # The outage is the one thing here that is transient rather than settling — a
  # dev head can be away for a couple of seconds — so it is asked for more
  # often, at the cost of a few more pings against a head that is still up.
  @down_every_ms 200

  @instruction "Restart the head now (staging: kamal accessory reboot head -d staging), then wait."

  @doc """
  Restarts the head and reports whether it went away, came back and caught up.

  Options:

    * `:manual` — print `instruction/0` and wait for the operator, instead of
      running `default_command/0`. This is how staging is done: the code does
      not hold the operator's kamal.
    * `:down_timeout_ms` — how long the head has to stop answering before the
      scenario concludes nobody restarted it. Default
      #{@manual_down_timeout_ms} with `manual: true`, #{@command_down_timeout_ms}
      for a command this started itself.
    * `:timeout_ms` — how long the head has to answer again, and then how long
      it has to converge. Default #{@default_timeout_ms}.
    * `:ping` and `:runner` — the head probe and the shell-out, injectable so a
      test never dials and never restarts anything.
  """
  @spec run(keyword()) :: LiveFire.report()
  def run(opts \\ []) do
    LiveFire.refuse_production!()

    started = System.monotonic_time(:millisecond)

    LiveFire.report(:head_restart, started, scenario(opts))
  end

  @doc """
  The one command the dev head is restarted with, by absolute path.

  This checkout's own script and no other: a worktree runs its own head on its
  own port, and a relative path would restart whichever head the caller
  happened to be standing in.
  """
  @spec default_command() :: {String.t(), [String.t()]}
  def default_command, do: {Path.join(File.cwd!(), "bin/overlay-head"), ["--restart"]}

  @doc "What `manual: true` tells the operator to do."
  @spec instruction() :: String.t()
  def instruction, do: @instruction

  @doc """
  Has `cursor` proved the head came back and caught up?

  Both halves, and neither on its own. `served_at` after `went_down_at` — the
  instant `ping` first failed — is a head that has served since the outage;
  `acked_seq` at or past `seq` is that head having walked to the change made
  while it was away. A cursor that has never served, or none at all, is a head
  that has not come back.
  """
  @spec converged?(Cursor.t() | nil, DateTime.t(), non_neg_integer()) :: boolean()
  def converged?(nil, _went_down_at, _seq), do: false
  def converged?(%Cursor{served_at: nil}, _went_down_at, _seq), do: false

  def converged?(%Cursor{served_at: served_at, acked_seq: acked_seq}, went_down_at, seq),
    do: DateTime.after?(served_at, went_down_at) and acked_seq >= seq

  @doc """
  What the head has to catch up to, and the sentence the report says it in.

  `tail` is the change stream as it stood before the restart, and is what
  convergence falls back to when nothing was appended during the outage — a
  head that comes back and re-serves what it already had is still a head that
  came back.
  """
  @spec catch_up(non_neg_integer(), {:ok, pos_integer()} | {:skipped, String.t()}) ::
          {non_neg_integer(), String.t()}
  def catch_up(_tail, {:ok, seq}),
    do: {seq, "a change was appended at seq #{seq} while the head was down"}

  def catch_up(tail, {:skipped, reason}),
    do:
      {tail,
       "no change was appended while the head was down (#{reason}), " <>
         "so convergence was measured against seq #{tail}"}

  # ── The scenario ──────────────────────────────────────────────────────────

  defp scenario(opts) do
    ping = Keyword.get(opts, :ping, &Client.ping/1)

    case ping.([]) do
      :ok ->
        restart(opts, ping)

      {:error, reason} ->
        {:fail, "the head did not answer ping before the restart: #{inspect(reason)}"}
    end
  end

  defp restart(opts, ping) do
    tail = Store.tail()
    presence_before = presence()
    issued = issue(opts)

    case outage(opts, ping, issued) do
      {:ok, {went_down_at, came_back_at, change}} ->
        converge(opts, went_down_at, came_back_at, tail, change, presence_before)

      {:fail, _reason} = failure ->
        failure
    end
  end

  # The head going away, the change made while it is away, and the head coming
  # back — in that order, which is the whole point of this scenario.
  defp outage(opts, ping, issued) do
    down_timeout_ms = Keyword.get(opts, :down_timeout_ms, default_down_timeout(opts))

    polled =
      LiveFire.poll_until(down_probe(ping),
        deadline_ms: down_timeout_ms,
        every_ms: every_ms(opts, @down_every_ms)
      )

    case polled do
      {:ok, went_down_at} ->
        back(opts, ping, issued, went_down_at, LiveFire.republish_world())

      {:error, {:deadline, _still_answering}} ->
        fail(
          opts,
          issued,
          "no outage was observed: the head answered ping throughout the #{down_timeout_ms} ms " <>
            "after the restart was issued, so nothing here saw it go away"
        )
    end
  end

  defp back(opts, ping, issued, went_down_at, change) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    polled =
      LiveFire.poll_until(up_probe(ping),
        deadline_ms: timeout_ms,
        every_ms: every_ms(opts, @poll_every_ms)
      )

    case polled do
      {:ok, came_back_at} ->
        case reap(issued, timeout_ms) do
          :ok -> {:ok, {went_down_at, came_back_at, change}}
          {:error, message} -> {:fail, message}
        end

      {:error, {:deadline, last}} ->
        fail(opts, issued, "the head did not answer ping after the restart: #{inspect(last)}")
    end
  end

  # Every failure still reaps the command, and a command that failed is the
  # better answer: "no outage was observed" is misleading when the restart
  # never ran.
  defp fail(opts, issued, message) do
    case reap(issued, Keyword.get(opts, :timeout_ms, @default_timeout_ms)) do
      :ok -> {:fail, message}
      {:error, command_message} -> {:fail, command_message}
    end
  end

  defp converge(opts, went_down_at, came_back_at, tail, change, presence_before) do
    {target, note} = catch_up(tail, change)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    down_for = DateTime.diff(came_back_at, went_down_at, :millisecond)

    polled =
      LiveFire.poll_until(
        fn ->
          cursor = Cursor.get()

          if converged?(cursor, went_down_at, target),
            do: {:ok, cursor},
            else: {:pending, cursor}
        end,
        deadline_ms: timeout_ms,
        every_ms: every_ms(opts, @poll_every_ms)
      )

    case polled do
      {:ok, cursor} ->
        {:pass,
         "the head answered ping and caught up to #{describe(cursor)}; " <>
           "head down for #{down_for} ms; #{note}; #{presence_note(presence_before)}"}

      {:error, {:deadline, {:pending, cursor}}} ->
        {:fail,
         "the head answered ping but its cursor did not reach seq #{target} within " <>
           "#{timeout_ms} ms; head down for #{down_for} ms; #{note}; " <>
           "last saw #{describe(cursor)}"}
    end
  end

  # ── Making the restart happen, and reaping it ─────────────────────────────

  defp issue(opts) do
    if manual?(opts) do
      IO.puts(@instruction)
      :manual
    else
      {exe, args} = Keyword.get(opts, :command, default_command())
      runner = Keyword.get(opts, :runner, &default_runner/2)

      {:command, Task.async(fn -> runner.(exe, args) end)}
    end
  end

  defp reap(:manual, _timeout_ms), do: :ok

  defp reap({:command, task}, timeout_ms) do
    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {_output, 0}} ->
        :ok

      {:ok, {output, status}} ->
        {:error, "the restart command exited #{status}: #{String.trim(output)}"}

      nil ->
        {:error, "the restart command had not returned #{timeout_ms} ms after the head came back"}
    end
  end

  defp default_runner(exe, args), do: System.cmd(exe, args, stderr_to_stdout: true)

  defp manual?(opts), do: Keyword.get(opts, :manual, false)

  defp default_down_timeout(opts) do
    if manual?(opts), do: @manual_down_timeout_ms, else: @command_down_timeout_ms
  end

  defp every_ms(opts, default), do: Keyword.get(opts, :every_ms, default)

  defp down_probe(ping) do
    fn ->
      case ping.([]) do
        {:error, _reason} -> {:ok, DateTime.utc_now()}
        :ok -> {:pending, :still_answering}
      end
    end
  end

  defp up_probe(ping) do
    fn ->
      case ping.([]) do
        :ok -> {:ok, DateTime.utc_now()}
        {:error, reason} -> {:pending, reason}
      end
    end
  end

  # ── What the data plane did meanwhile ─────────────────────────────────────

  # Reported, never asserted on. A node heartbeats through the gateway and not
  # through the head, so a fleet that kept reporting across a head outage is
  # the point being made — but a dev installation may honestly have no nodes,
  # and a scenario that failed on that would be measuring the worktree rather
  # than the restart.
  defp presence_note(before) do
    advanced =
      Enum.count(presence(), fn {node_id, seen} -> advanced?(Map.get(before, node_id), seen) end)

    "#{advanced} of #{map_size(before)} node presence rows advanced across the restart"
  end

  defp presence do
    Map.new(Repo.all(from(row in NodePresence, select: {row.node_id, row.last_seen_at})))
  end

  # A row that did not exist before the restart is a node that started
  # reporting during it, which is an advance by any reading.
  defp advanced?(nil, _seen), do: true
  defp advanced?(was, seen), do: DateTime.after?(seen, was)

  defp describe(nil), do: "no cursor at all — this head has never served"

  defp describe(%Cursor{acked_seq: acked_seq, served_at: nil}),
    do: "seq #{acked_seq}, never served"

  defp describe(%Cursor{acked_seq: acked_seq, served_at: served_at}),
    do: "seq #{acked_seq}, served at #{DateTime.to_iso8601(served_at)}"
end
