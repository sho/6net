defmodule Sixnet.Overlay.LiveFire.RevocationTest do
  @moduledoc """
  The deterministic parts of the revocation live-fire: the per-leg convergence
  record, the two-second verdict over it, the pre-dial warm-up, and the two
  refusals that happen before anything is read.

  The live path is not unit-tested — it needs a case node an operator stood up
  with `bin/overlay-dev`, and a connector process this repository does not own.
  Same split as `Sixnet.Overlay.LiveFire`.
  """

  use ExUnit.Case, async: false

  alias Sixnet.Overlay.LiveFire
  alias Sixnet.Overlay.LiveFire.ProductionError
  alias Sixnet.Overlay.LiveFire.Revocation

  @revoked_at ~U[2026-09-07 04:04:15.175128Z]

  describe "observe/3" do
    test "a leg that holds records the poll it first held at" do
      legs = Revocation.observe(Revocation.pending_legs(), readers(:inactive, absent()), at(28))

      assert legs.grant.held_at == at(28)
      assert legs.grant.seen == :inactive
      assert legs.head.held_at == at(28)
    end

    test "a leg that does not hold records only what it saw" do
      legs = Revocation.observe(Revocation.pending_legs(), readers(:active, present()), at(0))

      assert legs.grant.held_at == nil
      assert legs.grant.seen == :active
      assert legs.head.held_at == nil
      assert legs.head.seen == {:ok, :present}
    end

    # A head that could not be ASKED has said nothing about the node, which is
    # not the same as saying it has forgotten it.
    test "a head that could not be asked has not held" do
      legs =
        Revocation.observe(
          Revocation.pending_legs(),
          readers(:inactive, fn -> {:error, :head_unreachable} end),
          at(0)
        )

      assert legs.head.held_at == nil
      assert legs.head.seen == {:error, :head_unreachable}
    end

    test "the legs are clocked separately: one may hold polls before the other" do
      legs =
        Revocation.pending_legs()
        |> Revocation.observe(readers(:inactive, present()), at(28))
        |> Revocation.observe(readers(:inactive, absent()), at(214))

      assert legs.grant.held_at == at(28)
      assert legs.head.held_at == at(214)
    end

    # The recorded instant is the FIRST poll at which the leg held, so a leg
    # already held is never read again — the reader here would fail the test if
    # it were.
    test "a leg that already held keeps its first instant and is not re-read" do
      held = Revocation.observe(Revocation.pending_legs(), readers(:inactive, absent()), at(28))

      legs =
        Revocation.observe(
          held,
          [grant: fn -> flunk("re-read a held leg") end, head: fn -> flunk("re-read") end],
          at(900)
        )

      assert legs.grant.held_at == at(28)
      assert legs.head.held_at == at(28)
    end
  end

  describe "settled?/1" do
    test "both legs holding is settled" do
      legs = Revocation.observe(Revocation.pending_legs(), readers(:inactive, absent()), at(28))

      assert Revocation.settled?(legs)
    end

    test "one leg still pending is not settled" do
      legs = Revocation.observe(Revocation.pending_legs(), readers(:inactive, present()), at(28))

      refute Revocation.settled?(legs)
    end
  end

  describe "verdict/3" do
    test "a pass carries all three legs, each with its own number" do
      assert {:pass, text} =
               Revocation.verdict(settled(28, 214), @revoked_at, {:fail_closed, 2004, :curl})

      assert text =~ "grant inactive +28 ms"
      assert text =~ "head absent +214 ms"
      assert text =~ "dial refused after 2004 ms (fail-closed)"
    end

    # The dial is proof of fail-closed, not a latency measurement: it is
    # floored by its own `--max-time` and is deliberately outside the bound.
    test "the dial's own milliseconds are not under the two-second bound" do
      assert {:pass, _text} =
               Revocation.verdict(settled(28, 214), @revoked_at, {:fail_closed, 2004, :curl})
    end

    test "the SLA applies to the later of the two platform legs" do
      assert {:fail, text} =
               Revocation.verdict(settled(28, 2_400), @revoked_at, {:fail_closed, 2004, :curl})

      assert text =~ "head absent +2400 ms"
      assert text =~ "2000 ms ceiling"
    end

    test "two seconds is the master's ceiling, not a target to reach" do
      assert {:fail, text} =
               Revocation.verdict(settled(28, 2_000), @revoked_at, {:fail_closed, 2004, :curl})

      assert text =~ "2000 ms ceiling"
    end

    test "a leg that never held names the leg and what was last seen" do
      legs =
        Revocation.pending_legs()
        |> Revocation.observe(readers(:inactive, present()), at(28))

      assert {:fail, text} = Revocation.verdict(legs, @revoked_at, :not_reached)

      assert text =~ "head"
      assert text =~ "never held"
      assert text =~ ":present"
      assert text =~ "grant inactive +28 ms"
    end

    test "both legs missing names both" do
      legs = Revocation.observe(Revocation.pending_legs(), readers(:active, present()), at(0))

      assert {:fail, text} = Revocation.verdict(legs, @revoked_at, :not_reached)

      assert text =~ "grant"
      assert text =~ "head"
      assert text =~ "never held"
    end

    test "a proxy that still answers after revocation is a finding, not a pass" do
      assert {:fail, text} =
               Revocation.verdict(settled(28, 214), @revoked_at, {:reachable, 180})

      assert text =~ "180 ms"
      assert text =~ "still"
    end

    test "a skipped dial leg is said out loud, so nobody reads the pass as broader than it is" do
      assert {:pass, text} = Revocation.verdict(settled(28, 214), @revoked_at, :skipped)

      assert text =~ "SKIPPED"
    end
  end

  describe "warm_up/2" do
    # A cold tunnel's first CONNECT can take seconds (S9 Phase D, finding 2), so
    # the pre-dial is polled rather than being one bounded attempt.
    test "a cold tunnel that comes up inside the warm-up is a working proxy" do
      assert {:ok, :dialed} =
               Revocation.warm_up(failing_then_ok(2), warmup_ms: 1_000, every_ms: 1)
    end

    test "a proxy that never works fails, and says the warm-up is what expired" do
      assert {:fail, text} =
               Revocation.warm_up(fn -> {:error, {:curl, 28, "timed out"}} end,
                 warmup_ms: 10,
                 every_ms: 1
               )

      assert text =~ "proxy"
      assert text =~ "28"
    end
  end

  describe "the verdict as a report" do
    # `verdict/3` answers a `LiveFire.outcome`, so the measured milliseconds
    # reach the PASS line an operator pastes rather than being printed
    # somewhere alongside it.
    test "a pass line carries the numbers the scenario exists to measure" do
      report =
        LiveFire.report(
          :revocation,
          System.monotonic_time(:millisecond),
          Revocation.verdict(settled(28, 214), @revoked_at, {:fail_closed, 2004, :curl})
        )

      assert %{name: :revocation, status: :pass} = report
      assert LiveFire.format(report) =~ "PASS revocation"
      assert LiveFire.format(report) =~ "grant inactive +28 ms"
      assert LiveFire.format(report) =~ "head absent +214 ms"
    end
  end

  describe "run/1" do
    test "refuses to run against production, before it reads anything" do
      put_configured_host("core.6net.io")

      assert_raise ProductionError, fn -> Revocation.run(run_id: "irrelevant") end
    end

    test "a scenario with no runtime to revoke names the flag that supplies one" do
      report = Revocation.run([])

      assert %{name: :revocation, status: :fail} = report
      assert report.reason =~ "--run"
    end
  end

  defp at(ms), do: DateTime.add(@revoked_at, ms, :millisecond)

  defp readers(grant, head), do: [grant: fn -> grant end, head: head]

  defp absent, do: fn -> {:ok, :absent} end
  defp present, do: fn -> {:ok, :present} end

  defp settled(grant_ms, head_ms) do
    Revocation.pending_legs()
    |> Revocation.observe(readers(:inactive, present()), at(grant_ms))
    |> Revocation.observe(readers(:inactive, absent()), at(head_ms))
  end

  # Two refusals and then a success, the shape a cold tunnel actually has.
  defp failing_then_ok(failures) do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    fn ->
      attempt = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})

      if attempt > failures, do: :ok, else: {:error, {:curl, 28, "timed out"}}
    end
  end

  # The refusal reads the deployment's own declared public host, `PHX_HOST` —
  # unset in a worktree, `core.6net.io` on the production destination.
  defp put_configured_host(host) do
    previous = System.get_env("PHX_HOST")

    on_exit(fn ->
      if previous, do: System.put_env("PHX_HOST", previous), else: System.delete_env("PHX_HOST")
    end)

    System.put_env("PHX_HOST", host)
  end
end
