defmodule Sixnet.Overlay.TrafficTest do
  use Sixnet.DataCase, async: true

  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Traffic
  alias Sixnet.Overlay.Traffic.Bucket
  alias Sixnet.Overlay.Traffic.Coverage
  alias Sixnet.Overlay.Traffic.CoverageBucket
  alias Sixnet.Overlay.Traffic.Live
  alias Sixnet.Overlay.Traffic.Store

  setup do
    stub_head!()
    scope = overlay_scope_fixture()
    other = overlay_scope_fixture()
    {mac, mac_grant} = user_node_fixture(scope, name: "mac")
    {ryzen, ryzen_grant} = user_node_fixture(scope, name: "ryzen")
    {box, box_grant} = machine_node_fixture(other, name: "box")

    # The platform gateway, placed for both organizations: one node, a grant
    # in each.
    %{node: gateway} = gateway_fixture(scope)

    {:ok, _placement} =
      Overlay.place_gateway(platform_scope(scope), gateway, network_of(other))

    for org <- [network_of(scope), network_of(other)], do: traffic_live!(org.id)

    %{
      scope: scope,
      other: other,
      mac: mac,
      mac_grant: mac_grant,
      mac_address: grant_address_string(mac_grant),
      ryzen: ryzen,
      ryzen_grant: ryzen_grant,
      ryzen_address: grant_address_string(ryzen_grant),
      box: box,
      box_address: grant_address_string(box_grant),
      gateway: gateway
    }
  end

  defp now, do: System.os_time(:second)

  defp peer(address) do
    %{peer: address, from: now() - 5, rx: [10, 20], tx: [100, 200], last_handshake: now() - 30}
  end

  defp batch(peers, covered \\ []),
    do: %{peers: peers, covered: covered, dropped_from: nil, dropped_to: nil}

  describe "record/2" do
    test "a gateway's batch splits across the organizations it serves", ctx do
      assert {:ok, %{accepted: 4, refused: 0, unplaced: 0}} =
               Traffic.record(ctx.gateway, batch([peer(ctx.mac_address), peer(ctx.box_address)]))

      assert {:ok, ours} = Live.rows(ctx.scope.network_id, 0)
      assert {:ok, theirs} = Live.rows(ctx.other.network_id, 0)

      assert ours |> Enum.map(& &1.peer_node_id) |> Enum.uniq() == [ctx.mac.id]
      assert theirs |> Enum.map(& &1.peer_node_id) |> Enum.uniq() == [ctx.box.id]
      assert Enum.all?(ours ++ theirs, &(&1.reporter_node_id == ctx.gateway.id))
    end

    test "a node naming another organization's peer files nothing there (A1)", ctx do
      log =
        capture_log(fn ->
          assert {:ok, %{accepted: 0, refused: 1}} =
                   Traffic.record(ctx.mac, batch([peer(ctx.box_address)]))
        end)

      assert {:ok, []} = Live.rows(ctx.other.network_id, 0)
      assert log =~ "node #{ctx.mac.id} named 1 peer row(s) in organization"
      assert log =~ "holds no grant; not stored"
    end

    test "a node whose grant here ended files nothing here (A1)", ctx do
      {:ok, _ended} = Overlay.deactivate_address(ctx.scope, ctx.mac_grant, "traffic test")

      log =
        capture_log(fn ->
          assert {:ok, %{accepted: 0, refused: 1}} =
                   Traffic.record(ctx.mac, batch([peer(ctx.ryzen_address)]))
        end)

      assert log =~ "holds no grant; not stored"
      assert {:ok, []} = Live.rows(ctx.scope.network_id, 0)
      :ok = Live.flush(ctx.scope.network_id)
      assert Repo.all(Bucket) == []
    end

    test "a peer whose grant ended, or that no node holds, is counted and logged, not stored",
         ctx do
      {:ok, _ended} = Overlay.deactivate_address(ctx.scope, ctx.ryzen_grant, "traffic test")

      # An address in this organization's /64 that no grant has ever held.
      {:ok, tuple} = ctx.ryzen_address |> String.to_charlist() |> :inet.parse_ipv6strict_address()
      unheld = tuple |> put_elem(7, 0xFFF0) |> :inet.ntoa() |> to_string()

      log =
        capture_log(fn ->
          assert {:ok, %{accepted: 0, unresolved: 2}} =
                   Traffic.record(ctx.mac, batch([peer(ctx.ryzen_address), peer(unheld)]))
        end)

      assert log =~
               "traffic: node #{ctx.mac.id} named 2 peer row(s) in organization " <>
                 "#{ctx.scope.network_id} that no node with a grant there holds; not stored"

      assert {:ok, []} = Live.rows(ctx.scope.network_id, 0)
      :ok = Live.flush(ctx.scope.network_id)
      assert Repo.all(Bucket) == []
    end

    test "every spelling of a peer address is one canonical peer", ctx do
      {:ok, tuple} = ctx.ryzen_address |> String.to_charlist() |> :inet.parse_ipv6strict_address()

      expanded =
        tuple
        |> Tuple.to_list()
        |> Enum.map_join(":", &(&1 |> Integer.to_string(16) |> String.pad_leading(4, "0")))

      Traffic.record(ctx.mac, batch([peer(expanded)]))

      assert {:ok, rows} = Live.rows(ctx.scope.network_id, 0)
      assert rows |> Enum.map(& &1.peer_address) |> Enum.uniq() == [ctx.ryzen_address]
      assert rows |> Enum.map(& &1.peer_node_id) |> Enum.uniq() == [ctx.ryzen.id]
    end

    test "an address outside every organization's /80 is counted, not stored", ctx do
      log =
        capture_log(fn ->
          assert {:ok, %{accepted: 0, unplaced: 3}} =
                   Traffic.record(
                     ctx.mac,
                     batch([peer("fd06:6e7:0:ffff::1"), peer("10.0.0.1"), peer("nonsense")])
                   )
        end)

      assert log =~ "outside every organization's /80"
      assert {:ok, []} = Live.rows(ctx.scope.network_id, 0)
    end

    test "the same batch posted twice counts once (A2)", ctx do
      repeated = batch([peer(ctx.ryzen_address)])

      assert {:ok, %{accepted: 2}} = Traffic.record(ctx.mac, repeated)
      assert {:ok, %{accepted: 0, duplicate: 2}} = Traffic.record(ctx.mac, repeated)

      :ok = Live.flush(ctx.scope.network_id)
      assert Repo.all(Bucket) |> Enum.map(& &1.tx_bytes) |> Enum.sum() == 300
    end

    test "an idle gateway writes ONE coverage row a minute, and covers every org it serves at read",
         ctx do
      coverage = traffic_coverage!()
      minute = div(now(), 60) * 60 - 120
      covered = [{minute, minute + 1}]

      assert {:ok, %{covered: 2, accepted: 0}} =
               Traffic.record(ctx.gateway, batch([], covered), coverage: coverage)

      # A resent batch adds no coverage (A2).
      assert {:ok, %{covered: 0}} =
               Traffic.record(ctx.gateway, batch([], covered), coverage: coverage)

      :ok = Coverage.flush(coverage)

      assert [%CoverageBucket{} = row] = Repo.all(CoverageBucket)
      assert {row.reporter_node_id, row.seconds_seen} == {ctx.gateway.id, 2}

      # Both organizations read the same row for the gateway they share.
      iso = minute |> DateTime.from_unix!() |> DateTime.to_iso8601()

      for org <- [network_of(ctx.scope), network_of(ctx.other)] do
        assert {:ok, summary} = Traffic.summary(org, %{"machine" => ctx.gateway.id})
        point = Enum.find(summary.series, &(&1.at == iso))
        assert {point.in_bytes, point.out_bytes} == {0, 0}
      end
    end

    @tag :capture_log
    test "a batch's coverage is the reporter's own, whatever it names", ctx do
      second = now() - 5

      assert {:ok, %{covered: 2}} =
               Traffic.record(ctx.mac, batch([peer(ctx.box_address)], [{second, second + 1}]))

      assert Coverage.covered_seconds([ctx.mac.id, ctx.box.id], 0) == %{
               ctx.mac.id => MapSet.new([second, second + 1]),
               ctx.box.id => MapSet.new()
             }
    end

    test "covered seconds outside the window are counted and logged, not covered", ctx do
      coverage = traffic_coverage!()
      stale = now() - 3_600
      fresh = now() - 5

      log =
        capture_log(fn ->
          assert {:ok, %{covered: 1, coverage_out_of_window: 2}} =
                   Traffic.record(ctx.mac, batch([], [{stale, stale + 1}, {fresh, fresh}]),
                     coverage: coverage
                   )
        end)

      assert log =~ "node #{ctx.mac.id} covered 2 second(s) outside the last fifteen minutes"
    end

    test "the answer is two seconds while anyone watches an organization the node serves",
         ctx do
      assert {:ok, %{next_interval_ms: 10_000}} = Traffic.record(ctx.gateway, batch([]))

      {:ok, _pid, _ring} = Live.watch(ctx.other.network_id, self())

      assert {:ok, %{next_interval_ms: 2_000}} = Traffic.record(ctx.gateway, batch([]))
      assert {:ok, %{next_interval_ms: 10_000}} = Traffic.record(ctx.mac, batch([]))
    end
  end

  describe "summary/3" do
    setup ctx do
      minute = div(now(), 60) * 60 - 120

      Store.add([
        %{
          organization_id: ctx.scope.network_id,
          bucket_start: Store.at(minute),
          bucket_seconds: 60,
          reporter_node_id: ctx.mac.id,
          peer_node_id: ctx.ryzen.id,
          peer_address: ctx.ryzen_address,
          rx_bytes: 100,
          tx_bytes: 1_000,
          seconds_seen: 60,
          last_handshake_at: nil
        }
      ])

      :ok
    end

    test "one machine over an hour: totals, sixty points, named peers", ctx do
      assert {:ok, summary} =
               Traffic.summary(network_of(ctx.scope), %{
                 "machine" => ctx.mac.id,
                 "window" => "1h"
               })

      assert summary.window == "1h"
      assert summary.machine == ctx.mac.id
      assert summary.peer == nil
      assert summary.totals == %{in_bytes: 100, out_bytes: 1_000}
      assert length(summary.series) == 60

      assert [%{node_id: node_id, name: "ryzen", in_bytes: 100, out_bytes: 1_000}] =
               summary.top_peers

      assert node_id == ctx.ryzen.id
    end

    test "naming a peer reads the link from the machine's side", ctx do
      assert {:ok, %{totals: totals, peer: peer}} =
               Traffic.summary(network_of(ctx.scope), %{
                 "machine" => ctx.ryzen.id,
                 "peer" => ctx.mac.id
               })

      assert totals == %{in_bytes: 1_000, out_bytes: 100}
      assert peer == ctx.mac.id
    end

    test "a machine's inbound bytes are the sender's, wherever the sender was measuring", ctx do
      minute = div(now(), 60) * 60 - 120

      # ryzen files mac's burst a minute after mac sent it, in a minute mac
      # was measuring and reported nothing toward ryzen: it counts once.
      Store.add([
        %{
          organization_id: ctx.scope.network_id,
          bucket_start: Store.at(minute + 60),
          bucket_seconds: 60,
          reporter_node_id: ctx.ryzen.id,
          peer_node_id: ctx.mac.id,
          peer_address: ctx.mac_address,
          rx_bytes: 1_000,
          tx_bytes: 0,
          seconds_seen: 60,
          last_handshake_at: nil
        }
      ])

      Store.add_coverage(
        for at <- [minute, minute + 60] do
          %{
            reporter_node_id: ctx.mac.id,
            bucket_start: Store.at(at),
            bucket_seconds: 60,
            seconds_seen: 60
          }
        end
      )

      assert {:ok, summary} =
               Traffic.summary(network_of(ctx.scope), %{"machine" => ctx.ryzen.id})

      assert summary.totals == %{in_bytes: 1_000, out_bytes: 100}
      assert [%{name: "mac", in_bytes: 1_000, out_bytes: 100}] = summary.top_peers
    end

    test "a reporting idle minute reads 0 and a silent one nil", ctx do
      quiet = div(now(), 60) * 60 - 600

      Store.add_coverage([
        %{
          reporter_node_id: ctx.mac.id,
          bucket_start: Store.at(quiet),
          bucket_seconds: 60,
          seconds_seen: 60
        }
      ])

      assert {:ok, summary} =
               Traffic.summary(network_of(ctx.scope), %{"machine" => ctx.mac.id})

      point = fn unix ->
        iso = unix |> DateTime.from_unix!() |> DateTime.to_iso8601()
        summary.series |> Enum.find(&(&1.at == iso)) |> Map.take([:in_bytes, :out_bytes])
      end

      assert point.(quiet) == %{in_bytes: 0, out_bytes: 0}
      assert point.(quiet - 60) == %{in_bytes: nil, out_bytes: nil}
    end

    test "a node that left reads nil where it only covered; its rows here still show", ctx do
      {:ok, _ended} = Overlay.deactivate_address(ctx.scope, ctx.mac_grant, "traffic test")
      quiet = div(now(), 60) * 60 - 600

      # Coverage is the node's wherever it measures: here, its time in
      # another organization.
      Store.add_coverage([
        %{
          reporter_node_id: ctx.mac.id,
          bucket_start: Store.at(quiet),
          bucket_seconds: 60,
          seconds_seen: 60
        }
      ])

      point = fn summary, unix ->
        iso = unix |> DateTime.from_unix!() |> DateTime.to_iso8601()
        summary.series |> Enum.find(&(&1.at == iso)) |> Map.take([:in_bytes, :out_bytes])
      end

      assert {:ok, machine} =
               Traffic.summary(network_of(ctx.scope), %{"machine" => ctx.mac.id})

      assert machine.totals == %{in_bytes: 100, out_bytes: 1_000}
      assert point.(machine, quiet) == %{in_bytes: nil, out_bytes: nil}

      # The same when the node that left is a link's far end.
      assert {:ok, link} =
               Traffic.summary(network_of(ctx.scope), %{
                 "machine" => ctx.ryzen.id,
                 "peer" => ctx.mac.id
               })

      assert point.(link, quiet) == %{in_bytes: nil, out_bytes: nil}
    end

    test "a query string's top is read as a number", ctx do
      org = network_of(ctx.scope)

      assert {:ok, %{top_peers: [%{name: "ryzen"}]}} =
               Traffic.summary(org, %{"machine" => ctx.mac.id, "top" => "10"})

      for top <- ["0", "51", "10x", " 10", ""] do
        assert Traffic.summary(org, %{"machine" => ctx.mac.id, "top" => top}) ==
                 {:error, :invalid_top}
      end
    end

    test "fifteen minutes reads the live ring: a reporting idle bin 0, a silent one nil", ctx do
      coverage = traffic_coverage!()
      unix = now()
      second = unix - 60

      # A ring that has run the whole window: started before it, by its clock.
      clock = :atomics.new(1, signed: true)
      :atomics.put(clock, 1, unix - 901)
      :ok = Live.stop(ctx.scope.network_id)
      traffic_live!(ctx.scope.network_id, clock: fn -> :atomics.get(clock, 1) end)
      :atomics.put(clock, 1, unix)

      {:ok, %{covered: 1}} =
        Traffic.record(ctx.mac, batch([], [{second, second}]), coverage: coverage)

      assert {:ok, summary} =
               Traffic.summary(
                 network_of(ctx.scope),
                 %{"machine" => ctx.mac.id, "window" => "15m"},
                 now: DateTime.from_unix!(unix),
                 coverage: coverage
               )

      assert summary.bin_seconds == 15

      point = fn unix ->
        iso = unix |> DateTime.from_unix!() |> DateTime.to_iso8601()
        summary.series |> Enum.find(&(&1.at == iso)) |> Map.take([:in_bytes, :out_bytes])
      end

      bin = div(second, 15) * 15
      assert point.(bin) == %{in_bytes: 0, out_bytes: 0}
      assert point.(bin - 15) == %{in_bytes: nil, out_bytes: nil}
    end

    test "fifteen minutes reads minute rows while the ring is younger than the window", ctx do
      # The setup's ring started just now — after a deploy, say — and holds
      # nothing; the minute rows written before it still do.
      assert {:ok, summary} =
               Traffic.summary(network_of(ctx.scope), %{
                 "machine" => ctx.mac.id,
                 "window" => "15m"
               })

      assert summary.bin_seconds == 60
      assert summary.totals == %{in_bytes: 100, out_bytes: 1_000}
    end

    test "refusals are named", ctx do
      org = network_of(ctx.scope)

      assert Traffic.summary(org, %{}) == {:error, :machine_required}
      assert Traffic.summary(org, %{"machine" => nil}) == {:error, :machine_required}
      assert Traffic.summary(org, %{"machine" => 42}) == {:error, :unknown_node}

      assert Traffic.summary(org, %{"machine" => ctx.mac.id, "peer" => 42}) ==
               {:error, :unknown_node}

      assert Traffic.summary(org, %{"machine" => "nobody"}) == {:error, :unknown_node}
      assert Traffic.summary(org, %{"machine" => ctx.box.id}) == {:error, :unknown_node}

      assert Traffic.summary(org, %{"machine" => ctx.mac.id, "window" => "2h"}) ==
               {:error, :invalid_window}

      assert Traffic.summary(org, %{"machine" => ctx.mac.id, "top" => 0}) ==
               {:error, :invalid_top}
    end
  end
end
