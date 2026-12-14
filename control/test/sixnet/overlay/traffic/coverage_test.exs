defmodule Sixnet.Overlay.Traffic.CoverageTest do
  use Sixnet.DataCase, async: true

  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Traffic.Coverage
  alias Sixnet.Overlay.Traffic.CoverageBucket

  # 2026-10-31 08:00:00 UTC, a minute boundary. The clock reads @t0 + 30.
  @t0 1_793_433_600

  setup do
    stub_head!()
    scope = overlay_scope_fixture()
    {mac, _mac_grant} = user_node_fixture(scope, name: "mac")
    {ryzen, _ryzen_grant} = user_node_fixture(scope, name: "ryzen")

    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @t0 + 30)
    server = traffic_coverage!(clock: fn -> :atomics.get(clock, 1) end)

    %{mac: mac, ryzen: ryzen, clock: clock, server: server}
  end

  test "a resent batch adds no coverage (A2), and a reporter's minute is one row", ctx do
    assert {:ok, %{covered: 3}} = Coverage.cover(ctx.mac.id, [{@t0 + 1, @t0 + 3}], ctx.server)
    assert {:ok, %{covered: 0}} = Coverage.cover(ctx.mac.id, [{@t0 + 1, @t0 + 3}], ctx.server)
    assert {:ok, %{covered: 1}} = Coverage.cover(ctx.mac.id, [{@t0 + 3, @t0 + 4}], ctx.server)

    :ok = Coverage.flush(ctx.server)
    # Written, and still remembered: a resend after the write counts nothing.
    assert {:ok, %{covered: 0}} = Coverage.cover(ctx.mac.id, [{@t0 + 1, @t0 + 4}], ctx.server)
    :ok = Coverage.flush(ctx.server)

    assert [%CoverageBucket{} = row] = Repo.all(CoverageBucket)
    assert {row.reporter_node_id, row.bucket_seconds, row.seconds_seen} == {ctx.mac.id, 60, 4}
    assert row.bucket_start == ~U[2026-10-31 08:00:00.000000Z]
  end

  test "covered seconds are answered per reporter, from a second on", ctx do
    {:ok, %{covered: 3}} =
      Coverage.cover(ctx.mac.id, [{@t0 + 1, @t0 + 2}, {@t0 + 5, @t0 + 5}], ctx.server)

    assert Coverage.covered_seconds([ctx.mac.id, ctx.ryzen.id], @t0 + 2, ctx.server) == %{
             ctx.mac.id => MapSet.new([@t0 + 2, @t0 + 5]),
             ctx.ryzen.id => MapSet.new()
           }
  end

  test "seconds outside the window by our clock cover nothing, and are counted", ctx do
    now = @t0 + 30
    outside = [{now - 905, now - 900}, {now + 61, now + 62}]

    assert {:ok, %{covered: 0, out_of_window: 8}} =
             Coverage.cover(ctx.mac.id, outside, ctx.server)

    # A range across the window's edge covers its inside and counts its outside.
    assert {:ok, %{covered: 2, out_of_window: 1}} =
             Coverage.cover(ctx.mac.id, [{now - 900, now - 898}], ctx.server)
  end

  test "the window forgets a minute once it is past fifteen minutes", ctx do
    {:ok, %{covered: 1}} = Coverage.cover(ctx.mac.id, [{@t0 + 1, @t0 + 1}], ctx.server)
    :atomics.put(ctx.clock, 1, @t0 + 959)
    send(ctx.server, :tick)

    assert Coverage.covered_seconds([ctx.mac.id], 0, ctx.server) == %{ctx.mac.id => MapSet.new()}
    # The tick wrote the minute before forgetting it.
    assert [%CoverageBucket{seconds_seen: 1}] = Repo.all(CoverageBucket)
  end

  test "a stray message is logged and ignored", ctx do
    log =
      capture_log(fn ->
        send(ctx.server, :stray)

        assert Coverage.covered_seconds([ctx.mac.id], 0, ctx.server) == %{
                 ctx.mac.id => MapSet.new()
               }
      end)

    assert log =~ "6net traffic coverage ignored an unexpected message: :stray"
  end

  test "terminate writes what it holds", ctx do
    {:ok, %{covered: 2}} = Coverage.cover(ctx.mac.id, [{@t0 + 1, @t0 + 2}], ctx.server)

    :ok = stop_supervised(Coverage)

    assert [%CoverageBucket{seconds_seen: 2}] = Repo.all(CoverageBucket)
  end
end
