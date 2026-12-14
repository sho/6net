defmodule Sixnet.Overlay.LiveFire.HeadRestartTest do
  @moduledoc """
  The head-restart scenario, decided against an injected head.

  What cannot be unit-tested is the head itself — `run/1` dials one and, in
  command mode, restarts one.
  What is tested here is everything the scenario decides WITH, and the shape of
  the run around it: the convergence predicate over cursor rows, how the change
  leg reads when it was skipped, the production refusal that runs first, and —
  with a scripted ping standing in for the head — that the scenario refuses to
  call a restart it never saw, appends its change only once the head is
  actually away, and reaps the restart command it started.

  The scripted ping records `Sixnet.Overlay.Render.Store.tail/0` at every
  ask. That log is the ordering proof: the change stream must not have moved
  until after the first ask that failed.
  """

  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import ExUnit.CaptureIO
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Head.Cursor
  alias Sixnet.Overlay.LiveFire.HeadRestart
  alias Sixnet.Overlay.LiveFire.ProductionError
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker

  # The instant the restart was issued. Everything below is judged against it.
  @restarted_at ~U[2026-09-07 03:00:00.000000Z]

  @unreachable {:error, :head_unreachable}

  describe "converged?/3" do
    test "a head that served after the restart and passed the change has converged" do
      cursor = cursor(served_at: after_restart(), acked_seq: 91)

      assert HeadRestart.converged?(cursor, @restarted_at, 91)
      assert HeadRestart.converged?(cursor, @restarted_at, 90)
    end

    test "a cursor served before the restart is the old one, whatever seq it holds" do
      cursor = cursor(served_at: before_restart(), acked_seq: 999)

      refute HeadRestart.converged?(cursor, @restarted_at, 91)
    end

    test "a head that is back but has not caught up has not converged" do
      cursor = cursor(served_at: after_restart(), acked_seq: 90)

      refute HeadRestart.converged?(cursor, @restarted_at, 91)
    end

    test "a head with no cursor row, and one that has never served, have not converged" do
      refute HeadRestart.converged?(nil, @restarted_at, 91)
      refute HeadRestart.converged?(cursor(served_at: nil, acked_seq: 0), @restarted_at, 0)
    end
  end

  describe "catch_up/2" do
    test "a change appended during the outage is what convergence is measured against" do
      assert {91, note} = HeadRestart.catch_up(90, {:ok, 91})
      assert note =~ "seq 91"
      assert note =~ "while the head was down"
    end

    test "a skipped change leg says so, and falls back to the tail before the restart" do
      assert {90, note} = HeadRestart.catch_up(90, {:skipped, "nothing to re-serve"})
      assert note =~ "no change was appended while the head was down"
      assert note =~ "nothing to re-serve"
      assert note =~ "seq 90"
    end
  end

  describe "the two ways the restart is performed" do
    test "the dev default is this checkout's own script, by absolute path" do
      assert HeadRestart.default_command() ==
               {Path.join(File.cwd!(), "bin/overlay-head"), ["--restart"]}
    end

    test "--manual tells the operator exactly what to run, staging included" do
      assert HeadRestart.instruction() ==
               "Restart the head now (staging: kamal accessory reboot head -d staging), then wait."
    end
  end

  describe "run/1" do
    test "refuses production before it touches a head or a cursor" do
      put_configured_host("head.6net.io")

      assert_raise ProductionError, fn ->
        HeadRestart.run(ping: fn _opts -> :ok end, runner: fn _exe, _args -> {"", 0} end)
      end
    end
  end

  describe "run/1 — the outage the scenario has to see" do
    setup do
      scope = overlay_scope_fixture()
      _gateway = gateway_fixture(scope)
      {node, _grant} = user_node_fixture(scope)

      assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})

      %{scope: scope, node: node}
    end

    test "a head that goes away and comes back passes, and says how long it was gone" do
      log = new_log()

      report =
        HeadRestart.run(
          ping: scripted_ping(log, [:ok, @unreachable, @unreachable, :ok]),
          runner: recording_runner(log, {"", 0}),
          every_ms: 1,
          down_timeout_ms: 1_000,
          timeout_ms: 2_000
        )

      assert %{status: :pass, reason: reason} = report
      assert reason =~ "head down for"
      assert reason =~ "a change was appended at seq"
      assert reason =~ "while the head was down"

      assert Enum.any?(entries(log), &match?({:ran, _exe, ["--restart"]}, &1))
    end

    test "the change is appended only after the head has been seen to be down" do
      log = new_log()

      assert %{status: :pass} =
               HeadRestart.run(
                 ping: scripted_ping(log, [:ok, @unreachable, @unreachable, :ok]),
                 runner: recording_runner(log, {"", 0}),
                 every_ms: 1,
                 down_timeout_ms: 1_000,
                 timeout_ms: 2_000
               )

      assert [
               {:ping, :ok, before_tail},
               {:ping, @unreachable, before_tail},
               {:ping, @unreachable, after_tail},
               {:ping, :ok, after_tail}
             ] = pings(log)

      assert after_tail == before_tail + 1
    end

    test "a head that answers ping throughout is a restart nobody saw, and fails" do
      log = new_log()
      tail_before = Store.tail()

      report =
        HeadRestart.run(
          ping: scripted_ping(log, [:ok]),
          runner: recording_runner(log, {"", 0}),
          every_ms: 1,
          down_timeout_ms: 30,
          timeout_ms: 500
        )

      assert %{status: :fail, reason: reason} = report
      assert reason =~ "no outage was observed"
      assert reason =~ "answered ping throughout"

      # Nothing was appended: there was no outage to append it during.
      assert Store.tail() == tail_before
    end

    test "a restart command that exits non-zero fails, even once the head is back" do
      log = new_log()

      report =
        HeadRestart.run(
          ping: scripted_ping(log, [:ok, @unreachable, :ok]),
          runner: recording_runner(log, {"head refused to start", 3}),
          every_ms: 1,
          down_timeout_ms: 1_000,
          timeout_ms: 2_000
        )

      assert %{status: :fail, reason: reason} = report
      assert reason =~ "exited 3"
      assert reason =~ "head refused to start"
    end

    test "--manual prints the instruction and still has to watch the head go away" do
      log = new_log()
      test_pid = self()

      output =
        capture_io(fn ->
          send(
            test_pid,
            {:report,
             HeadRestart.run(
               manual: true,
               ping: scripted_ping(log, [:ok]),
               every_ms: 1,
               down_timeout_ms: 30,
               timeout_ms: 500
             )}
          )
        end)

      assert output =~ HeadRestart.instruction()

      assert_received {:report, %{status: :fail, reason: reason}}
      assert reason =~ "no outage was observed"
    end
  end

  # ── The injected head, and the log that proves the ordering ────────────────

  # Answers `script` in order, repeating its last answer once it runs out, and
  # records the change stream's tail at every ask. A head that answers is a
  # head that is serving, so it stamps its cursor — which is what the
  # convergence poll then reads.
  defp scripted_ping(log, script) do
    {:ok, answers} = Agent.start_link(fn -> script end)

    fn _opts ->
      answer =
        Agent.get_and_update(answers, fn
          [last] -> {last, [last]}
          [next | rest] -> {next, rest}
        end)

      tail = Store.tail()
      record(log, {:ping, answer, tail})

      case answer do
        :ok -> {:ok, _cursor} = Cursor.record(Cursor.default_head_id(), tail)
        {:error, _reason} -> :not_serving
      end

      answer
    end
  end

  # Runs in the task the scenario starts, so it touches no database.
  defp recording_runner(log, result) do
    fn exe, args ->
      record(log, {:ran, exe, args})
      result
    end
  end

  defp new_log do
    {:ok, log} = Agent.start_link(fn -> [] end)

    log
  end

  defp record(log, entry), do: Agent.update(log, &[entry | &1])

  defp entries(log), do: log |> Agent.get(& &1) |> Enum.reverse()

  defp pings(log), do: Enum.filter(entries(log), &match?({:ping, _answer, _tail}, &1))

  defp cursor(fields), do: struct!(Cursor, [head_id: Cursor.default_head_id()] ++ fields)

  defp before_restart, do: DateTime.add(@restarted_at, -1, :second)
  defp after_restart, do: DateTime.add(@restarted_at, 1, :second)

  # The refusal reads the deployment's own declared public host, `PHX_HOST` —
  # unset in a worktree, and one of the two kamal destinations' otherwise.
  defp put_configured_host(host) do
    previous = System.get_env("PHX_HOST")

    on_exit(fn ->
      if previous, do: System.put_env("PHX_HOST", previous), else: System.delete_env("PHX_HOST")
    end)

    System.put_env("PHX_HOST", host)
  end
end
