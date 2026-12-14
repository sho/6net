defmodule Sixnet.Overlay.LiveFireTest do
  @moduledoc """
  The deterministic parts of the live-fire helper, in full.

  Everything here is pure or injected: the production refusal is a predicate on
  a host string plus one config read, `poll_until/2` runs on tiny millisecond
  budgets, and `perform/3`'s command path takes its runner from the options so
  no test shells out. The scenarios that use this helper are live-fire and are
  not unit-tested.

  The one exception is `republish_world/0`, the change door both head
  scenarios append through. It writes rows, so it is proved against the
  database here — once, where it lives — rather than in either scenario's test.

  `async: false` because the production refusal reads `PHX_HOST`, which is
  global.
  """

  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import ExUnit.CaptureIO
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.LiveFire
  alias Sixnet.Overlay.LiveFire.ProductionError
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker

  describe "production_host?/1" do
    test "every 6net.io host is production, including the apex" do
      for host <- ~w(core.6net.io 6net.io admin.6net.io head.6net.io) do
        assert LiveFire.production_host?(host), "#{host} must be refused as production"
      end
    end

    test "staging, loopback and worktree hosts are not production" do
      hosts =
        ~w(staging.6net.io core.staging.6net.io head.staging.6net.io
           localhost 127.0.0.1 mcp.localhost)

      for host <- hosts do
        refute LiveFire.production_host?(host), "#{host} must not be refused as production"
      end
    end
  end

  describe "refuse_production!/0" do
    test "raises when the app's own configured host is production" do
      put_configured_host("core.6net.io")

      assert_raise ProductionError, fn -> LiveFire.refuse_production!() end
    end

    test "passes for this worktree's own configured host" do
      assert LiveFire.refuse_production!() == :ok
    end
  end

  describe "poll_until/2" do
    test "returns the first {:ok, _} the condition gives" do
      {:ok, attempts} = Agent.start_link(fn -> 0 end)

      condition = fn ->
        attempt = Agent.get_and_update(attempts, &{&1 + 1, &1 + 1})
        if attempt >= 3, do: {:ok, attempt}, else: {:pending, attempt}
      end

      assert LiveFire.poll_until(condition, deadline_ms: 1_000, every_ms: 1) == {:ok, 3}
    end

    test "gives the deadline and the last answer when the condition never holds" do
      assert LiveFire.poll_until(fn -> {:pending, :cursor_stuck} end,
               deadline_ms: 5,
               every_ms: 1
             ) == {:error, {:deadline, {:pending, :cursor_stuck}}}
    end
  end

  describe "report/3 and format/1" do
    test "a pass carries no reason and prints its elapsed milliseconds" do
      report = LiveFire.report(:head_restart, started_ms(), :pass)

      assert %{name: :head_restart, status: :pass, reason: nil} = report
      assert report.elapsed_ms >= 0
      assert LiveFire.format(report) == "PASS head_restart (#{report.elapsed_ms} ms)"
    end

    test "a pass may carry a note, for what the scenario saw and did not assert on" do
      report =
        LiveFire.report(:head_restart, started_ms(), {:pass, "3 of 4 nodes kept heartbeating"})

      assert %{status: :pass, reason: "3 of 4 nodes kept heartbeating"} = report

      assert LiveFire.format(report) ==
               "PASS head_restart (#{report.elapsed_ms} ms): 3 of 4 nodes kept heartbeating"
    end

    test "a failure carries its reason" do
      report =
        LiveFire.report(:missed_event, started_ms(), {:fail, "cursor advanced while paused"})

      assert %{name: :missed_event, status: :fail, reason: "cursor advanced while paused"} =
               report

      assert LiveFire.format(report) == "FAIL missed_event: cursor advanced while paused"
    end

    test "a skip carries its reason" do
      report = LiveFire.report(:revocation, started_ms(), {:skipped, "no --proxy was given"})

      assert %{name: :revocation, status: :skipped, reason: "no --proxy was given"} = report
      assert LiveFire.format(report) == "SKIPPED revocation: no --proxy was given"
    end
  end

  describe "perform/3" do
    test "the manual seam prints the operator's instruction and then polls" do
      instruction = "Run: kamal accessory reboot head -d staging"

      output =
        capture_io(fn ->
          assert LiveFire.perform(
                   [manual: true, deadline_ms: 100, every_ms: 1],
                   instruction,
                   fn -> {:ok, :head_up} end
                 ) == {:ok, :head_up}
        end)

      assert output =~ instruction
    end

    test "the command seam runs the exact exe and args, then polls" do
      test_pid = self()

      runner = fn exe, args ->
        send(test_pid, {:ran, exe, args})
        {"", 0}
      end

      assert LiveFire.perform(
               [
                 command: {"bin/overlay-head", ["--restart"]},
                 runner: runner,
                 deadline_ms: 100,
                 every_ms: 1
               ],
               "restart the dev head",
               fn -> {:ok, :head_up} end
             ) == {:ok, :head_up}

      assert_received {:ran, "bin/overlay-head", ["--restart"]}
    end

    test "a non-zero exit surfaces the status and output, and nothing is polled" do
      test_pid = self()

      assert LiveFire.perform(
               [
                 command: {"bin/overlay-head", ["--restart"]},
                 runner: fn _exe, _args -> {"head refused to start", 3} end,
                 deadline_ms: 100,
                 every_ms: 1
               ],
               "restart the dev head",
               fn ->
                 send(test_pid, :polled)
                 {:ok, :head_up}
               end
             ) == {:error, {:command, 3, "head refused to start"}}

      refute_received :polled
    end

    test "neither a manual instruction nor a command is refused, never guessed at" do
      assert LiveFire.perform([deadline_ms: 100], "restart the dev head", fn -> {:ok, :up} end) ==
               {:error, :no_way_to_perform}
    end
  end

  describe "republish_world/0 — the change door" do
    setup do
      scope = overlay_scope_fixture()
      _gateway = gateway_fixture(scope)

      %{scope: scope}
    end

    test "appends one change and one identical World revision", ctx do
      node = rendered_node(ctx.scope)
      before = Store.latest_world(node.id)
      tail = Store.tail()

      assert {:ok, seq} = LiveFire.republish_world()

      assert seq > tail

      change = Repo.get!(Change, seq)
      assert change.node_id == node.id
      assert change.world_revision == before.revision + 1

      now = Store.latest_world(node.id)
      assert now.revision == before.revision + 1
      assert now.renderer_version == before.renderer_version
      assert now.rendered["revision"] == before.revision + 1

      # Everything the node acts on is byte-identical: only the counter the
      # head is meant to track moved.
      assert Map.delete(now.rendered, "revision") == Map.delete(before.rendered, "revision")
    end

    test "a re-render after it reports :unchanged and spends no further seq", ctx do
      node = rendered_node(ctx.scope)
      assert {:ok, seq} = LiveFire.republish_world()

      assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})

      assert Store.tail() == seq
    end

    test "an installation with no rendered World has no door" do
      assert {:skipped, reason} = LiveFire.republish_world()
      assert reason =~ "no active node has a rendered World"
    end
  end

  defp rendered_node(scope) do
    {node, _grant} = user_node_fixture(scope)
    assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})

    node
  end

  defp started_ms, do: System.monotonic_time(:millisecond)

  # The refusal reads the deployment's own declared public host, `PHX_HOST` —
  # unset in a worktree, `core.6net.io` and `core.staging.6net.io` on
  # the two kamal destinations.
  defp put_configured_host(host) do
    previous = System.get_env("PHX_HOST")

    on_exit(fn ->
      if previous, do: System.put_env("PHX_HOST", previous), else: System.delete_env("PHX_HOST")
    end)

    System.put_env("PHX_HOST", host)
  end
end
