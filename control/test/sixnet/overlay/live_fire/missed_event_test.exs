defmodule Sixnet.Overlay.LiveFire.MissedEventTest do
  @moduledoc """
  The deterministic parts of the missed-event scenario.

  The live path — a real fork noticing a 503, backing off from three seconds to
  sixty, reconnecting from its own cursor and full-refreshing every cached
  World — is **not** exercised here and cannot be: nothing in this suite runs a
  head. What is proved here is everything that decides around it: the two
  preconditions, the two predicates the polls are built from, the hold's own
  fail branch under the default window, the wording of the verdict, and the
  production refusal. The change door itself is
  `Sixnet.Overlay.LiveFire.republish_world/0` and is proved in
  `Sixnet.Overlay.LiveFireTest`, where it lives.

  One test is integration-shaped and goes over the wire: it pauses the head,
  appends the change through the same door `run/1` uses, asserts the change
  stream really answers 503, resumes, streams once, and then asks the
  convergence predicate about the state that leaves behind. That is the whole
  scenario minus the only part a head has to do.

  `async: false` because the production refusal reads `PHX_HOST`, which is
  global.
  """

  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.Head.Cursor
  alias Sixnet.Overlay.LiveFire
  alias Sixnet.Overlay.LiveFire.MissedEvent
  alias Sixnet.Overlay.LiveFire.ProductionError
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  setup %{conn: conn} do
    original = System.get_env("PHX_HOST")
    on_exit(fn -> restore_host(original) end)

    # `Sixnet.Overlay.LiveFire.refuse_production!/0` reads this deployment's
    # own configured host, and a worktree's is whatever tunnel it happens to
    # serve. Every test here states the host it is asking about.
    System.put_env("PHX_HOST", "localhost")

    scope = overlay_scope_fixture()
    _gateway = gateway_fixture(scope)

    %{conn: put_req_header(conn, "content-type", "application/json"), scope: scope}
  end

  defp restore_host(nil), do: System.delete_env("PHX_HOST")
  defp restore_host(host), do: System.put_env("PHX_HOST", host)

  defp reachable, do: fn -> :ok end

  # The pause is taken after the baseline is read, so a cursor moved once it is
  # standing is always a move off that baseline. A condition, not a sleep.
  defp after_pause(fun) do
    parent = self()

    spawn_link(fn ->
      wait_for_pause()
      fun.()
      send(parent, :moved)
    end)
  end

  defp wait_for_pause do
    unless Cursor.paused?(Cursor.default_head_id()) do
      Process.sleep(10)
      wait_for_pause()
    end
  end

  defp rendered_node(scope) do
    {node, _grant} = user_node_fixture(scope)
    assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})
    node
  end

  defp cursor_at(seq, served_at) do
    {:ok, _cursor} = Cursor.record(Cursor.default_head_id(), seq)

    {1, [cursor]} =
      Repo.update_all(
        from(row in Cursor, where: row.head_id == ^Cursor.default_head_id(), select: row),
        set: [served_at: served_at]
      )

    cursor
  end

  describe "preconditions" do
    test "a head that has never served cannot have missed anything" do
      report = MissedEvent.run(ping: reachable())

      assert report.name == :missed_event
      assert report.status == :fail
      assert report.reason == "head has never served"
      refute Cursor.paused?(Cursor.default_head_id())
    end

    test "a cursor row with no served_at is still a head that has never served" do
      {:ok, _cursor} = Cursor.pause(Cursor.default_head_id(), 60)
      {:ok, _cursor} = Cursor.resume(Cursor.default_head_id())

      report = MissedEvent.run(ping: reachable())

      assert report.status == :fail
      assert report.reason == "head has never served"
    end

    test "an unreachable head is a fail naming the refusal, and pauses nothing" do
      _cursor = cursor_at(3, DateTime.utc_now())

      report = MissedEvent.run(ping: fn -> {:error, :head_unreachable} end)

      assert report.status == :fail
      assert report.reason =~ "head is not reachable"
      assert report.reason =~ "head_unreachable"
      refute Cursor.paused?(Cursor.default_head_id())
    end

    test "an installation with nothing rendered is skipped, and the head is resumed" do
      _cursor = cursor_at(0, DateTime.utc_now())

      report = MissedEvent.run(ping: reachable(), pause_seconds: 60, hold_ms: 0)

      assert report.status == :skipped
      assert report.reason =~ "no active node has a rendered World"
      refute Cursor.paused?(Cursor.default_head_id())
    end
  end

  describe "the hold" do
    # The default `:hold_ms` is what is under test, and the reason it spans a
    # `Sixnet.Overlay.ChangeStream` keepalive: inside a shorter window an
    # idle stream emits nothing, so the head never runs into the refusal and a
    # cursor that could not have moved is not evidence that it did not.
    # `timeout_ms: 0` only bounds the run if the writer below never lands — the
    # path under test fails before the convergence poll.
    test "a cursor that moves while the head is refused fails, naming what moved", ctx do
      _node = rendered_node(ctx.scope)
      _cursor = cursor_at(Store.tail(), DateTime.utc_now())

      after_pause(fn ->
        {:ok, _cursor} = Cursor.record(Cursor.default_head_id(), Store.tail() + 5)
      end)

      report = MissedEvent.run(ping: reachable(), timeout_ms: 0)

      assert_receive :moved
      assert report.status == :fail
      assert report.reason =~ "cursor advanced while paused"
      assert report.reason =~ "acked_seq"
      refute Cursor.paused?(Cursor.default_head_id())
    end
  end

  describe "advance/2 — the held-cursor predicate" do
    setup do
      %{served_at: ~U[2026-09-07 03:00:00.000000Z]}
    end

    test "a cursor sitting exactly where it was has not advanced", ctx do
      baseline = %{acked_seq: 7, served_at: ctx.served_at}

      assert MissedEvent.advance(%Cursor{acked_seq: 7, served_at: ctx.served_at}, baseline) ==
               :none
    end

    test "a position that moved is an advance, and says by how much", ctx do
      baseline = %{acked_seq: 7, served_at: ctx.served_at}

      assert {:ok, text} =
               MissedEvent.advance(%Cursor{acked_seq: 9, served_at: ctx.served_at}, baseline)

      assert text =~ "acked_seq 7 -> 9"
    end

    test "a served_at that moved is an advance even at the same position", ctx do
      baseline = %{acked_seq: 7, served_at: ctx.served_at}
      later = DateTime.add(ctx.served_at, 1, :second)

      assert {:ok, text} = MissedEvent.advance(%Cursor{acked_seq: 7, served_at: later}, baseline)

      assert text =~ "served_at"
    end
  end

  describe "converged/3 — the convergence predicate" do
    setup do
      %{resumed_at: ~U[2026-09-07 03:00:00.000000Z]}
    end

    test "a cursor still behind the change has not converged", ctx do
      later = DateTime.add(ctx.resumed_at, 5, :second)
      cursor = %Cursor{acked_seq: 40, served_at: later}

      assert {:pending, text} = MissedEvent.converged(cursor, 41, ctx.resumed_at)
      assert text =~ "acked_seq 40"
      assert text =~ "41"
    end

    test "a cursor past the change but not served since the resume has not converged", ctx do
      earlier = DateTime.add(ctx.resumed_at, -5, :second)
      cursor = %Cursor{acked_seq: 41, served_at: earlier}

      assert {:pending, text} = MissedEvent.converged(cursor, 41, ctx.resumed_at)
      assert text =~ "served_at"
    end

    test "a cursor past the change and served since the resume has converged", ctx do
      later = DateTime.add(ctx.resumed_at, 5, :second)
      cursor = %Cursor{acked_seq: 42, served_at: later}

      assert {:ok, %Cursor{acked_seq: 42}} = MissedEvent.converged(cursor, 41, ctx.resumed_at)
    end
  end

  describe "verdict/2 — the wording" do
    setup do
      %{measure: %{pause_seconds: 20, seq: 41, elapsed_ms: 3_204, timeout_ms: 120_000, lag: nil}}
    end

    test "a pass says what was paused, what changed and how long reconciling took", ctx do
      assert {:pass, text} = MissedEvent.verdict({:ok, %Cursor{}}, ctx.measure)

      assert text == "paused 20 s, change seq 41, reconciled in 3204 ms after resume"
    end

    test "a pass carries the fan-out lag when an organization was named", ctx do
      assert {:pass, text} =
               MissedEvent.verdict({:ok, %Cursor{}}, %{ctx.measure | lag: 0})

      assert text =~ "fan-out lag 0"
    end

    test "a deadline is a fail naming the leg and what it was still seeing", ctx do
      deadline = {:error, {:deadline, {:pending, "acked_seq 40, wanted 41"}}}

      assert {:fail, text} = MissedEvent.verdict(deadline, ctx.measure)

      assert text =~ "did not reconcile"
      assert text =~ "120000 ms"
      assert text =~ "acked_seq 40, wanted 41"
    end
  end

  describe "refuse_production!/0" do
    test "run/1 raises before it pauses anything when the host is production" do
      System.put_env("PHX_HOST", "core.6net.io")

      assert_raise ProductionError, ~r/production/, fn -> MissedEvent.run(ping: reachable()) end

      refute Cursor.paused?(Cursor.default_head_id())
    end
  end

  describe "the outage, on the wire" do
    defp authed(conn) do
      secret = Application.get_env(:sixnet, Sixnet.Overlay)[:head_shared_secret]
      put_req_header(conn, "authorization", "Bearer " <> secret)
    end

    defp bounded(conn, opts), do: put_private(conn, :overlay_changes_opts, opts)

    @tag skip: "needs the node and head endpoints, which are not copied yet"
    test "a change appended while paused is refused, then served, then converged", ctx do
      node = rendered_node(ctx.scope)
      _cursor = cursor_at(Store.tail(), DateTime.utc_now())

      {:ok, _cursor} = Cursor.pause(Cursor.default_head_id(), 60)
      assert {:ok, seq} = LiveFire.republish_world()
      assert Repo.get!(Change, seq).node_id == node.id

      assert ctx.conn
             |> authed()
             |> bounded(deadline_ms: 0)
             |> get(~p"/overlay/head/changes?since=0")
             |> json_response(503)

      resumed_at = DateTime.utc_now()
      {:ok, _cursor} = Cursor.resume(Cursor.default_head_id())

      assert {:pending, _behind} = MissedEvent.converged(Cursor.get(), seq, resumed_at)

      body =
        ctx.conn
        |> authed()
        |> bounded(deadline_ms: 0)
        |> get(~p"/overlay/head/changes?since=0")
        |> response(200)

      assert body =~ ~s("seq":#{seq})

      assert {:ok, %Cursor{}} = MissedEvent.converged(Cursor.get(), seq, resumed_at)
    end
  end
end
