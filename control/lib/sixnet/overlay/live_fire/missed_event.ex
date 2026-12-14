defmodule Sixnet.Overlay.LiveFire.MissedEvent do
  @moduledoc """
  S9 Phase D task D3: the head misses an event, and reconciles from its own
  cursor rather than from a replay.

  The scenario, and no process is killed anywhere in it:

    1. the head is reachable and has served at least once — a head that has
       never connected cannot miss anything;
    2. `Sixnet.Overlay.Head.Cursor.pause/2` makes the change stream answer
       **503** for the next `:pause_seconds`, which is a real outage from the
       head's side: the fork treats any non-410 as a fault, backs off from
       three seconds to sixty, and full-refreshes every cached World when it
       reconnects (`registry_listener.go`);
    3. one change is appended while the head is refused;
    4. the cursor is watched for `:hold_ms` and must not move — an outage
       nothing observed is not evidence of anything, which is why the hold
       spans a `Sixnet.Overlay.ChangeStream` keepalive (see `hold_ms/0`);
    5. the head is resumed, and the cursor must pass the change's seq **and**
       be stamped after the resume, within `:timeout_ms`. The deadline covers
       the fork's whole backoff ladder, which is why its default is two
       minutes rather than the ten seconds a healthy reconnect takes.

  The head is resumed on **every** exit path past step 2 — pass, fail or skip —
  and the pause deadline is the backstop for the run that dies before it gets
  there. Nothing here uses `try`.

  ## The change door

  Step 3's change is appended through
  `Sixnet.Overlay.LiveFire.republish_world/0`, whose own doc is where the
  reasons that door may be written through at all — and what it must never grow
  into — are set out; a dev or staging installation with nothing rendered has
  no door and the scenario reports `SKIPPED`.

  ## What is not tested

  `Sixnet.Overlay.LiveFire.MissedEventTest` covers the preconditions, both
  predicates, the verdict wording and the production refusal, and drives the
  pause/503/resume/serve sequence over the wire. What it cannot cover is the
  only part that needs a head: a real fork noticing the 503 and coming back on
  its own. That is what running this is for.
  """

  alias Sixnet.Overlay.ChangeStream
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Head.Cursor
  alias Sixnet.Overlay.Health
  alias Sixnet.Overlay.LiveFire
  alias Sixnet.Overlay.Render.Store

  @name :missed_event

  # The interval the outage window is sampled at. The window itself is
  # `hold_ms/0` below.
  @hold_every_ms 250

  # The fork's backoff runs 3 s, 6 s, 12 s, 24 s, 48 s, 60 s. Two minutes
  # covers the whole ladder with room for the reconnect it ends in.
  @timeout_ms 120_000
  @converge_every_ms 500

  @doc """
  Runs the scenario and reports one verdict.

  Options: `:pause_seconds` (`pause_seconds/0`), `:hold_ms` (`hold_ms/0`),
  `:timeout_ms` (#{@timeout_ms}), `:org` (an organization slug, for the
  fan-out lag in the pass text) and `:ping` — a 0-arity function standing in
  for `Sixnet.Overlay.Head.Client.ping/1`, which is how the preconditions
  are tested without a head.
  """
  @spec run(keyword()) :: LiveFire.report()
  def run(opts \\ []) do
    LiveFire.refuse_production!()

    started = System.monotonic_time(:millisecond)

    LiveFire.report(@name, started, scenario(opts))
  end

  @doc """
  The window the outage is observed over.

  Must span at least one `Sixnet.Overlay.ChangeStream` keepalive. An idle
  stream emits nothing between heartbeats, so inside a shorter window the
  head's open response is never written to, never refused, and the pause is
  not something the head ran into: the run would report a held cursor it had
  no chance to see move. The S9 staging run held for five seconds and proved
  nothing; in dev it read as a pass only because the render's own wake made
  the emission immediate.

  A function rather than a module attribute because an attribute reading
  `ChangeStream.keepalive_ms()` is a compile-time call, and
  `Sixnet.Overlay.ChangeStream` sits inside the app's large compile cycle —
  so this scenario would recompile with it
  (`test/sixnet/architecture/compile_coupling_test.exs`). It is read once
  per live-fire run.
  """
  @spec hold_ms() :: pos_integer()
  def hold_ms, do: ChangeStream.keepalive_ms() + 5_000

  @doc """
  How long the head is refused for.

  Long enough that a fork which reconnects immediately still finds the refusal
  standing, and longer than `hold_ms/0` — an outage that expires while it is
  still being watched lets the head back in mid-window and moves the cursor
  the hold is asserting on. Short enough that a run which dies mid-scenario
  leaves the head refused for well under a minute.
  """
  @spec pause_seconds() :: pos_integer()
  def pause_seconds, do: div(hold_ms(), 1_000) + 10

  defp scenario(opts) do
    head_id = Cursor.default_head_id()

    with :ok <- reachable(opts),
         {:ok, baseline} <- baseline(head_id) do
      pause_seconds = Keyword.get(opts, :pause_seconds, pause_seconds())
      {:ok, _paused} = Cursor.pause(head_id, pause_seconds)

      paused(head_id, opts, baseline, pause_seconds)
    end
  end

  # Everything past the pause, and the one place the head is resumed. A
  # `with` whose failing branch resumes rather than a `try`: the outage is
  # ended by this function on every path out of it, and by the pause deadline
  # if this function never runs at all.
  defp paused(head_id, opts, baseline, pause_seconds) do
    case outage(head_id, opts, baseline) do
      {:ok, seq} ->
        resumed_at = DateTime.utc_now()
        resumed_mono = System.monotonic_time(:millisecond)
        {:ok, _resumed} = Cursor.resume(head_id)

        reconciled(opts, seq, resumed_at, resumed_mono, pause_seconds)

      unpassed ->
        {:ok, _resumed} = Cursor.resume(head_id)

        unpassed
    end
  end

  defp outage(head_id, opts, baseline) do
    with {:ok, seq} <- appended(baseline.tail),
         :ok <- held(head_id, baseline, opts) do
      {:ok, seq}
    end
  end

  defp appended(tail) do
    case LiveFire.republish_world() do
      {:ok, seq} when seq > tail ->
        {:ok, seq}

      {:ok, seq} ->
        {:fail, "the change did not move the stream: tail was #{tail}, change seq #{seq}"}

      {:skipped, reason} ->
        {:skipped, reason}
    end
  end

  defp held(head_id, baseline, opts) do
    hold_ms = Keyword.get(opts, :hold_ms, hold_ms())
    poll = fn -> advance(Cursor.get(head_id), baseline) end

    case LiveFire.poll_until(poll, deadline_ms: hold_ms, every_ms: @hold_every_ms) do
      {:error, {:deadline, :none}} -> :ok
      {:ok, moved} -> {:fail, "cursor advanced while paused: " <> moved}
    end
  end

  defp reconciled(opts, seq, resumed_at, resumed_mono, pause_seconds) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)
    poll = fn -> converged(Cursor.get(), seq, resumed_at) end

    result =
      LiveFire.poll_until(poll, deadline_ms: timeout_ms, every_ms: @converge_every_ms)

    verdict(result, %{
      pause_seconds: pause_seconds,
      seq: seq,
      elapsed_ms: System.monotonic_time(:millisecond) - resumed_mono,
      timeout_ms: timeout_ms,
      lag: lag(opts)
    })
  end

  @doc """
  Has the cursor moved off `baseline` — that is, did the outage leak?

  `{:ok, text}` naming what moved, or `:none`. The shape is
  `Sixnet.Overlay.LiveFire.poll_until/2`'s: what is being polled FOR here is
  the failure, so a hold that ends on the deadline is the outage holding.
  """
  @spec advance(Cursor.t(), %{acked_seq: non_neg_integer(), served_at: DateTime.t()}) ::
          {:ok, String.t()} | :none
  def advance(%Cursor{acked_seq: acked, served_at: served_at}, baseline) do
    cond do
      acked != baseline.acked_seq ->
        {:ok, "acked_seq #{baseline.acked_seq} -> #{acked}"}

      DateTime.compare(served_at, baseline.served_at) != :eq ->
        {:ok, "served_at #{stamp(baseline.served_at)} -> #{stamp(served_at)}"}

      true ->
        :none
    end
  end

  @doc """
  Has the head caught up past `seq` since `resumed_at`?

  Both halves are needed. A cursor already past `seq` proves nothing on its own
  — it could be the position the head held before the outage — so it must also
  have been stamped after the resume, which only serving something does.
  """
  @spec converged(Cursor.t(), non_neg_integer(), DateTime.t()) ::
          {:ok, Cursor.t()} | {:pending, String.t()}
  def converged(%Cursor{acked_seq: acked} = cursor, seq, resumed_at) do
    cond do
      acked < seq ->
        {:pending, "acked_seq #{acked}, wanted #{seq}"}

      not served_since?(cursor.served_at, resumed_at) ->
        {:pending,
         "acked_seq #{acked}, but served_at #{stamp(cursor.served_at)} " <>
           "is not after the resume at #{stamp(resumed_at)}"}

      true ->
        {:ok, cursor}
    end
  end

  @doc """
  The verdict, from what the convergence poll came back with.

  `measure` carries `:pause_seconds`, `:seq`, `:elapsed_ms`, `:timeout_ms` and
  `:lag` — the last one `nil` unless an organization was named, because
  `Sixnet.Overlay.Health.report/1` is org-scoped.
  """
  @spec verdict({:ok, Cursor.t()} | {:error, {:deadline, term()}}, map()) ::
          {:pass, String.t()} | {:fail, String.t()}
  def verdict({:ok, %Cursor{}}, measure) do
    {:pass,
     "paused #{measure.pause_seconds} s, change seq #{measure.seq}, " <>
       "reconciled in #{measure.elapsed_ms} ms after resume" <> lag_text(measure.lag)}
  end

  def verdict({:error, {:deadline, last}}, measure) do
    {:fail,
     "the head did not reconcile within #{measure.timeout_ms} ms after resume " <>
       "(paused #{measure.pause_seconds} s, change seq #{measure.seq}): #{pending_text(last)}"}
  end

  defp reachable(opts) do
    ping = Keyword.get(opts, :ping, &ping/0)

    case ping.() do
      :ok -> :ok
      refusal -> {:fail, "head is not reachable: #{inspect(refusal)}"}
    end
  end

  defp ping, do: Client.ping([])

  defp baseline(head_id) do
    case Cursor.get(head_id) do
      nil ->
        {:fail, "head has never served"}

      %Cursor{served_at: nil} ->
        {:fail, "head has never served"}

      %Cursor{acked_seq: acked, served_at: served_at} ->
        {:ok, %{acked_seq: acked, served_at: served_at, tail: Store.tail()}}
    end
  end

  # Read after the convergence poll rather than before it, so the number in the
  # pass text is the lag the run ended with. It is evidence, not an assertion:
  # the cursor check is what decides the verdict, and a lag that disagrees with
  # it would be a bug in `Sixnet.Overlay.Health` rather than in the head.
  defp lag(opts) do
    case Keyword.get(opts, :org) do
      nil ->
        nil

      slug ->
        %{fan_out: %{lag: lag}} =
          Network |> Sixnet.Repo.get_by!(slug: slug) |> Health.report()

        lag
    end
  end

  defp served_since?(nil, _resumed_at), do: false
  defp served_since?(served_at, resumed_at), do: DateTime.after?(served_at, resumed_at)

  defp stamp(nil), do: "never"
  defp stamp(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp lag_text(nil), do: ""
  defp lag_text(lag), do: ", fan-out lag #{lag}"

  defp pending_text({:pending, text}), do: text
  defp pending_text(other), do: inspect(other)
end
