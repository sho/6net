defmodule Sixnet.Overlay.Traffic.LiveTest do
  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Traffic
  alias Sixnet.Overlay.Traffic.Bucket
  alias Sixnet.Overlay.Traffic.Coverage
  alias Sixnet.Overlay.Traffic.Live

  # 2026-10-31 08:00:00 UTC, a minute boundary. The clock reads @t0 + 30.
  @t0 1_793_433_600

  setup do
    stub_head!()
    scope = overlay_scope_fixture()
    {mac, mac_grant} = user_node_fixture(scope, name: "mac")
    {ryzen, ryzen_grant} = user_node_fixture(scope, name: "ryzen")

    # An atomics cell rather than an Agent: the processes hold the reference,
    # so their clock outlives this test process if it has to.
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @t0 + 30)
    now = fn -> :atomics.get(clock, 1) end
    coverage = traffic_coverage!(clock: now)
    org_id = scope.network_id
    pid = traffic_live!(org_id, clock: now, coverage: coverage)

    %{
      org_id: org_id,
      pid: pid,
      clock: clock,
      coverage: coverage,
      mac: mac,
      mac_address: grant_address_string(mac_grant),
      ryzen: ryzen,
      ryzen_address: grant_address_string(ryzen_grant)
    }
  end

  # What `mac` says it exchanged with `ryzen`, from second `from`.
  defp row(ctx, from, rx, tx) do
    %{
      peer_address: ctx.ryzen_address,
      peer_node_id: ctx.ryzen.id,
      from: from,
      rx: rx,
      tx: tx,
      last_handshake_at: nil
    }
  end

  defp watcher do
    spawn(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end

  # Bounded: the registry value changes when the process handles a message.
  defp eventually(check, tries \\ 50) do
    cond do
      check.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(check, tries - 1)
    end
  end

  defp mac_to_ryzen(ctx, edge) do
    {a, _b} = Enum.min_max([ctx.mac.id, ctx.ryzen.id])
    if a == ctx.mac.id, do: edge.a_to_b_bytes, else: edge.b_to_a_bytes
  end

  test "the same batch posted twice counts once (A2)", ctx do
    batch = [row(ctx, @t0 + 1, [10, 20, 30], [100, 200, 300])]

    assert {:ok, %{accepted: 3, duplicate: 0}} = Live.ingest(ctx.org_id, ctx.mac.id, batch)
    assert {:ok, %{accepted: 0, duplicate: 3}} = Live.ingest(ctx.org_id, ctx.mac.id, batch)

    :ok = Live.flush(ctx.org_id)

    assert [%Bucket{} = minute] = Repo.all(Bucket)
    assert {minute.rx_bytes, minute.tx_bytes, minute.seconds_seen} == {60, 600, 3}
    assert minute.bucket_start == ~U[2026-10-31 08:00:00.000000Z]
    assert minute.reporter_node_id == ctx.mac.id
    assert minute.peer_node_id == ctx.ryzen.id
  end

  # The connector resends a batch whose answer it lost, and the resend can
  # land after its minute was flushed: the ring, not the unflushed minute,
  # is what remembers the seconds.
  test "a batch resent after its minute was flushed counts once (A2)", ctx do
    batch = [row(ctx, @t0 + 1, [10, 20, 30], [100, 200, 300])]

    assert {:ok, %{accepted: 3}} = Live.ingest(ctx.org_id, ctx.mac.id, batch)
    :ok = Live.flush(ctx.org_id)

    assert {:ok, %{accepted: 0, duplicate: 3}} = Live.ingest(ctx.org_id, ctx.mac.id, batch)
    :ok = Live.flush(ctx.org_id)

    assert [%Bucket{} = minute] = Repo.all(Bucket)
    assert {minute.rx_bytes, minute.tx_bytes, minute.seconds_seen} == {60, 600, 3}
  end

  test "a late second for a flushed minute adds to its row", ctx do
    Live.ingest(ctx.org_id, ctx.mac.id, [row(ctx, @t0 + 1, [1, 1], [10, 10])])
    :ok = Live.flush(ctx.org_id)
    Live.ingest(ctx.org_id, ctx.mac.id, [row(ctx, @t0 + 5, [2], [20])])
    :ok = Live.flush(ctx.org_id)

    assert [%Bucket{rx_bytes: 4, tx_bytes: 40, seconds_seen: 3}] = Repo.all(Bucket)
  end

  test "seconds outside the ring's window are counted, not kept", ctx do
    now = @t0 + 30
    stale = row(ctx, now - 901, [1, 1], [1, 1])
    future = row(ctx, now + 61, [1], [1])

    assert {:ok, %{accepted: 0, out_of_window: 3}} =
             Live.ingest(ctx.org_id, ctx.mac.id, [stale, future])

    assert {:ok, []} = Live.rows(ctx.org_id, 0)
  end

  test "the partial minute is written when a deploy stops the process", ctx do
    Live.ingest(ctx.org_id, ctx.mac.id, [row(ctx, @t0 + 1, [7], [70])])

    :ok = DynamicSupervisor.terminate_child(Sixnet.Overlay.Traffic.Supervisor, ctx.pid)

    assert [%Bucket{rx_bytes: 7, tx_bytes: 70}] = Repo.all(Bucket)
  end

  test "a watcher makes the organization watched until it goes away", ctx do
    pid = watcher()

    refute Live.watched?(ctx.org_id)
    assert Traffic.next_interval_ms([ctx.org_id]) == 10_000

    assert {:ok, live, %{seconds: 900}} = Live.watch(ctx.org_id, pid)
    assert live == ctx.pid
    assert Live.watched?(ctx.org_id)
    assert Traffic.next_interval_ms([ctx.org_id]) == 2_000

    Process.exit(pid, :kill)

    assert eventually(fn -> not Live.watched?(ctx.org_id) end)
    assert Traffic.next_interval_ms([ctx.org_id]) == 10_000
  end

  test "a watcher whose process crashed watches again, restarting it", ctx do
    pid = watcher()
    {:ok, live, _ring} = Live.watch(ctx.org_id, pid)
    ref = Process.monitor(live)

    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, ^live, :killed}
    assert eventually(fn -> not Live.watched?(ctx.org_id) end)

    # What the channel does on the process's DOWN.
    assert {:ok, fresh, %{seconds: 900}} = Live.watch(ctx.org_id, pid)
    assert fresh != live
    assert Live.watched?(ctx.org_id)
  end

  test "a watcher is handed the fifteen-minute ring", ctx do
    Live.ingest(ctx.org_id, ctx.mac.id, [row(ctx, @t0 + 26, [500], [1_000])])

    assert {:ok, _live, %{from: from, seconds: 900, edges: [edge]}} =
             Live.watch(ctx.org_id, watcher())

    assert from == @t0 + 30 - 899

    {a, b} = Enum.min_max([ctx.mac.id, ctx.ryzen.id])
    assert {edge.a, edge.b} == {a, b}
    bytes = mac_to_ryzen(ctx, edge)
    assert length(bytes) == 900
    assert Enum.at(bytes, @t0 + 26 - from) == 1_000
    assert Enum.at(bytes, 0) == nil
  end

  test "the ring tells a measured idle second from a silent one, asking coverage", ctx do
    Live.ingest(ctx.org_id, ctx.mac.id, [row(ctx, @t0 + 26, [500], [1_000])])

    {:ok, %{covered: 2}} =
      Coverage.cover(ctx.mac.id, [{@t0 + 25, @t0 + 25}, {@t0 + 27, @t0 + 27}], ctx.coverage)

    {:ok, %{covered: 1}} = Coverage.cover(ctx.ryzen.id, [{@t0 + 20, @t0 + 20}], ctx.coverage)

    assert {:ok, _live, %{from: from, edges: [edge]}} = Live.watch(ctx.org_id, watcher())
    bytes = mac_to_ryzen(ctx, edge)

    assert Enum.at(bytes, @t0 + 26 - from) == 1_000
    assert Enum.at(bytes, @t0 + 25 - from) == 0
    assert Enum.at(bytes, @t0 + 27 - from) == 0
    # Either end's coverage counts for a link.
    assert Enum.at(bytes, @t0 + 20 - from) == 0
    assert Enum.at(bytes, @t0 + 28 - from) == nil
  end

  test "the ring counts a straddling burst once: a measuring sender's silence is no bytes", ctx do
    Live.ingest(ctx.org_id, ctx.mac.id, [row(ctx, @t0 + 26, [0], [1_000])])

    # ryzen files the same burst a second later, when mac was measuring and
    # reported nothing toward it.
    Live.ingest(ctx.org_id, ctx.ryzen.id, [
      %{
        row(ctx, @t0 + 27, [1_000], [0])
        | peer_address: ctx.mac_address,
          peer_node_id: ctx.mac.id
      }
    ])

    {:ok, %{covered: 2}} = Coverage.cover(ctx.mac.id, [{@t0 + 26, @t0 + 27}], ctx.coverage)

    assert {:ok, _live, %{from: from, edges: [edge]}} = Live.watch(ctx.org_id, watcher())
    bytes = mac_to_ryzen(ctx, edge)

    assert Enum.at(bytes, @t0 + 26 - from) == 1_000
    assert Enum.at(bytes, @t0 + 27 - from) == 0
    assert bytes |> Enum.reject(&is_nil/1) |> Enum.sum() == 1_000
  end

  test "a watcher's ring waits on coverage in the watcher, never in the process", ctx do
    Live.ingest(ctx.org_id, ctx.mac.id, [row(ctx, @t0 + 26, [500], [1_000])])
    :ok = :sys.suspend(ctx.coverage)

    watching = Task.async(fn -> Live.watch(ctx.org_id, watcher()) end)
    assert eventually(fn -> Live.watched?(ctx.org_id) end)

    # The process answers while the ring is still being built in the caller.
    assert {:ok, [_row]} = Live.rows(ctx.org_id, 0)
    refute Task.yield(watching, 50)

    :ok = :sys.resume(ctx.coverage)
    assert {:ok, _live, %{edges: [_edge]}} = Task.await(watching)
  end

  test "link rates go out once a second only while somebody watches", ctx do
    :ok = Live.subscribe(ctx.org_id)

    Live.ingest(ctx.org_id, ctx.mac.id, [
      row(ctx, @t0 + 26, [500, 500, 500], [1_000, 1_000, 1_000])
    ])

    send(ctx.pid, :tick)
    refute_receive {:traffic_rates, _payload}, 200

    {:ok, _live, _ring} = Live.watch(ctx.org_id, watcher())
    send(ctx.pid, :tick)

    assert_receive {:traffic_rates, %{edges: [edge]}}
    {a, b} = Enum.min_max([ctx.mac.id, ctx.ryzen.id])

    expected =
      if a == ctx.mac.id,
        do: %{a: a, b: b, a_to_b_bps: 8_000, b_to_a_bps: 4_000},
        else: %{a: a, b: b, a_to_b_bps: 4_000, b_to_a_bps: 8_000}

    assert edge == expected
  end

  test "fifteen minutes without bytes stop the process while coverage keeps flowing", ctx do
    ref = Process.monitor(ctx.pid)

    for minute <- 1..15 do
      now = @t0 + 30 + minute * 60
      :atomics.put(ctx.clock, 1, now)
      assert {:ok, %{covered: 60}} = Coverage.cover(ctx.mac.id, [{now - 59, now}], ctx.coverage)
      send(ctx.pid, :tick)
    end

    assert_receive {:DOWN, ^ref, :process, _pid, :normal}
    assert Live.rows(ctx.org_id, 0) == :not_running
  end

  test "a watched organization is never idle", ctx do
    {:ok, _live, _ring} = Live.watch(ctx.org_id, watcher())
    :atomics.put(ctx.clock, 1, @t0 + 30 + 3_600)
    send(ctx.pid, :tick)

    assert {:ok, _rows} = Live.rows(ctx.org_id, 0)
    assert Live.running?(ctx.org_id)
  end
end
