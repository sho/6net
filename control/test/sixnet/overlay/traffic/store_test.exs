defmodule Sixnet.Overlay.Traffic.StoreTest do
  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Traffic.Bucket
  alias Sixnet.Overlay.Traffic.CoverageBucket
  alias Sixnet.Overlay.Traffic.Store

  setup do
    stub_head!()
    scope = overlay_scope_fixture()
    {mac, _mac_grant} = user_node_fixture(scope, name: "mac")
    {ryzen, ryzen_grant} = user_node_fixture(scope, name: "ryzen")

    %{
      scope: scope,
      org_id: scope.network_id,
      mac: mac,
      ryzen: ryzen,
      ryzen_address: grant_address_string(ryzen_grant)
    }
  end

  defp entry(ctx, overrides) do
    Map.merge(
      %{
        organization_id: ctx.org_id,
        bucket_start: ~U[2026-10-31 10:15:00.000000Z],
        bucket_seconds: 60,
        reporter_node_id: ctx.mac.id,
        peer_node_id: ctx.ryzen.id,
        peer_address: ctx.ryzen_address,
        rx_bytes: 100,
        tx_bytes: 1_000,
        seconds_seen: 10,
        last_handshake_at: nil
      },
      overrides
    )
  end

  defp other_org do
    scope = overlay_scope_fixture()
    {reporter, _grant} = user_node_fixture(scope, name: "other-reporter")
    {peer, peer_grant} = user_node_fixture(scope, name: "other-peer")

    %{
      org_id: scope.network_id,
      mac: reporter,
      ryzen: peer,
      ryzen_address: grant_address_string(peer_grant)
    }
  end

  test "a second write to the same bucket adds rather than replaces", ctx do
    assert Store.add([entry(ctx, %{})]) == 1

    late = %{
      rx_bytes: 5,
      tx_bytes: 50,
      seconds_seen: 2,
      last_handshake_at: ~U[2026-10-31 10:15:30.000000Z]
    }

    assert Store.add([entry(ctx, late)]) == 1

    assert [%Bucket{} = row] = Repo.all(Bucket)
    assert {row.rx_bytes, row.tx_bytes, row.seconds_seen} == {105, 1_050, 12}
    assert row.last_handshake_at == ~U[2026-10-31 10:15:30.000000Z]
  end

  # Past one 1000-row chunk, the last row breaks the bucket_seconds check:
  # the first chunk must not stay written for a retry to add again.
  defp past_a_chunk(build) do
    for offset <- 0..1_000 do
      build.(%{
        bucket_start: DateTime.add(~U[2026-10-01 00:00:00.000000Z], offset, :minute),
        bucket_seconds: if(offset == 1_000, do: 7, else: 60)
      })
    end
  end

  test "a write whose later chunk fails writes nothing", ctx do
    assert_raise Postgrex.Error, ~r/overlay_traffic_bucket_seconds/, fn ->
      Store.add(past_a_chunk(&entry(ctx, &1)))
    end

    assert Repo.all(Bucket) == []
  end

  test "a coverage write whose later chunk fails writes nothing", ctx do
    assert_raise Postgrex.Error, ~r/overlay_traffic_coverage_bucket_seconds/, fn ->
      Store.add_coverage(past_a_chunk(&covered(ctx, &1)))
    end

    assert Repo.all(CoverageBucket) == []
  end

  test "a later write that resolved the peer fills peer_node_id in", ctx do
    Store.add([entry(ctx, %{peer_node_id: nil})])
    Store.add([entry(ctx, %{rx_bytes: 0, tx_bytes: 0, seconds_seen: 0})])

    assert [%Bucket{peer_node_id: peer_node_id}] = Repo.all(Bucket)
    assert peer_node_id == ctx.ryzen.id
  end

  test "rows reads one resolution of one organization, since inclusive, until exclusive",
       ctx do
    Store.add([
      entry(ctx, %{bucket_start: ~U[2026-10-31 10:14:00.000000Z]}),
      entry(ctx, %{bucket_start: ~U[2026-10-31 10:15:00.000000Z]}),
      entry(ctx, %{bucket_start: ~U[2026-10-31 10:16:00.000000Z]}),
      entry(ctx, %{bucket_start: ~U[2026-10-31 10:00:00.000000Z], bucket_seconds: 3600})
    ])

    rows =
      Store.rows(
        ctx.org_id,
        [ctx.mac.id],
        60,
        ~U[2026-10-31 10:15:00.000000Z],
        ~U[2026-10-31 10:16:00.000000Z]
      )

    assert [%{bucket_start: ~U[2026-10-31 10:15:00.000000Z], tx_bytes: 1_000}] = rows
  end

  test "rows reads only rows naming one of the nodes, and only this organization's", ctx do
    {box, _box_grant} = user_node_fixture(ctx.scope, name: "box")
    other = other_org()

    Store.add([
      # mac as reporter, and as peer.
      entry(ctx, %{tx_bytes: 1}),
      entry(ctx, %{reporter_node_id: ctx.ryzen.id, peer_node_id: ctx.mac.id, tx_bytes: 2}),
      # Neither end is mac.
      entry(ctx, %{reporter_node_id: box.id, tx_bytes: 3}),
      # mac's bytes filed under another organization.
      entry(ctx, %{organization_id: other.org_id, tx_bytes: 4})
    ])

    rows =
      Store.rows(
        ctx.org_id,
        [ctx.mac.id],
        60,
        ~U[2026-10-31 10:15:00.000000Z],
        ~U[2026-10-31 10:16:00.000000Z]
      )

    assert rows |> Enum.map(& &1.tx_bytes) |> Enum.sort() == [1, 2]
  end

  test "the hour frontier is the end of the newest hour row", ctx do
    assert Store.hour_frontier(ctx.org_id, []) == nil

    Store.add([
      entry(ctx, %{bucket_start: ~U[2026-10-31 09:00:00.000000Z], bucket_seconds: 3600})
    ])

    assert Store.hour_frontier(ctx.org_id, []) == ~U[2026-10-31 10:00:00.000000Z]
  end

  test "at/1 is a unix second at the precision the columns hold" do
    assert Store.at(1_793_433_600) == ~U[2026-10-31 08:00:00.000000Z]
  end

  defp covered(ctx, overrides) do
    Map.merge(
      %{
        reporter_node_id: ctx.mac.id,
        bucket_start: ~U[2026-10-31 10:15:00.000000Z],
        bucket_seconds: 60,
        seconds_seen: 20
      },
      overrides
    )
  end

  describe "coverage" do
    test "a second write to the same bucket adds the seconds it newly saw", ctx do
      assert Store.add_coverage([covered(ctx, %{})]) == 1
      assert Store.add_coverage([covered(ctx, %{seconds_seen: 15})]) == 1

      assert [%{seconds_seen: 35, reporter_node_id: reporter}] =
               Store.coverage(
                 [ctx.mac.id],
                 60,
                 ~U[2026-10-31 10:00:00.000000Z],
                 ~U[2026-10-31 11:00:00.000000Z]
               )

      assert reporter == ctx.mac.id
    end

    test "coverage is read only for the reporters asked for", ctx do
      Store.add_coverage([covered(ctx, %{}), covered(ctx, %{reporter_node_id: ctx.ryzen.id})])

      assert [%{reporter_node_id: reporter}] =
               Store.coverage(
                 [ctx.ryzen.id],
                 60,
                 ~U[2026-10-31 10:00:00.000000Z],
                 ~U[2026-10-31 11:00:00.000000Z]
               )

      assert reporter == ctx.ryzen.id
    end

    test "the hour frontier counts the organization's traffic hours and its reporters' coverage hours",
         ctx do
      Store.add_coverage([
        covered(ctx, %{bucket_start: ~U[2026-10-31 09:00:00.000000Z], bucket_seconds: 3600})
      ])

      assert Store.hour_frontier(ctx.org_id, []) == nil
      assert Store.hour_frontier(ctx.org_id, [ctx.mac.id]) == ~U[2026-10-31 10:00:00.000000Z]
    end
  end

  describe "rollup/1 (A3)" do
    defp hours, do: Repo.all(from(bucket in Bucket, where: bucket.bucket_seconds == 3600))

    test "an hour is rolled only once now is past its end plus five minutes", ctx do
      Store.add([
        entry(ctx, %{bucket_start: ~U[2026-10-31 10:15:00.000000Z]}),
        entry(ctx, %{
          bucket_start: ~U[2026-10-31 10:59:00.000000Z],
          rx_bytes: 1,
          tx_bytes: 5,
          seconds_seen: 1,
          last_handshake_at: ~U[2026-10-31 10:59:10.000000Z]
        })
      ])

      assert {:ok, %{rolled: 0}} = Store.rollup(~U[2026-10-31 11:04:59Z])
      assert hours() == []

      assert {:ok, %{rolled: 1}} = Store.rollup(~U[2026-10-31 11:05:01Z])
      assert [hour] = hours()
      assert hour.bucket_start == ~U[2026-10-31 10:00:00.000000Z]
      assert {hour.rx_bytes, hour.tx_bytes, hour.seconds_seen} == {101, 1_005, 11}
      assert hour.peer_node_id == ctx.ryzen.id
      assert hour.last_handshake_at == ~U[2026-10-31 10:59:10.000000Z]
    end

    test "an hour at the per-second ceiling, 2^36 bytes, rolls up under bigint", ctx do
      minute = 60 * 2 ** 36

      Store.add(
        for offset <- 0..59 do
          entry(ctx, %{
            bucket_start: DateTime.add(~U[2026-10-31 10:00:00.000000Z], offset, :minute),
            rx_bytes: minute,
            tx_bytes: minute,
            seconds_seen: 60
          })
        end
      )

      assert {:ok, %{rolled: 1}} = Store.rollup(~U[2026-10-31 12:00:00Z])
      assert [hour] = hours()

      assert {hour.rx_bytes, hour.tx_bytes, hour.seconds_seen} ==
               {60 * minute, 60 * minute, 3_600}
    end

    test "a rolled hour is never rolled twice", ctx do
      Store.add([entry(ctx, %{})])

      assert {:ok, %{rolled: 1}} = Store.rollup(~U[2026-10-31 12:00:00Z])
      assert {:ok, %{rolled: 0}} = Store.rollup(~U[2026-10-31 13:00:00Z])
      assert [%Bucket{tx_bytes: 1_000}] = hours()
    end

    test "coverage rolls with the same grace, once", ctx do
      Store.add_coverage([
        covered(ctx, %{bucket_start: ~U[2026-10-31 10:15:00.000000Z], seconds_seen: 60}),
        covered(ctx, %{bucket_start: ~U[2026-10-31 10:16:00.000000Z], seconds_seen: 45})
      ])

      assert {:ok, %{covered: 0}} = Store.rollup(~U[2026-10-31 11:04:59Z])
      assert {:ok, %{covered: 1}} = Store.rollup(~U[2026-10-31 11:05:01Z])
      assert {:ok, %{covered: 0}} = Store.rollup(~U[2026-10-31 12:05:01Z])

      assert [%{seconds_seen: 105, bucket_start: ~U[2026-10-31 10:00:00.000000Z]}] =
               Store.coverage(
                 [ctx.mac.id],
                 3600,
                 ~U[2026-10-31 00:00:00.000000Z],
                 ~U[2026-11-01 00:00:00.000000Z]
               )
    end

    test "an organization whose hour is rolled does not stop another's same hour", ctx do
      Store.add([entry(ctx, %{})])
      assert {:ok, %{rolled: 1}} = Store.rollup(~U[2026-10-31 12:00:00Z])

      other = other_org()
      Store.add([entry(other, %{})])

      assert {:ok, %{rolled: 1}} = Store.rollup(~U[2026-10-31 12:00:00Z])

      assert hours() |> Enum.map(&{&1.organization_id, &1.tx_bytes}) |> Enum.sort() ==
               Enum.sort([{ctx.org_id, 1_000}, {other.org_id, 1_000}])
    end

    test "a minute row arriving after its hour was rolled stays a minute row", ctx do
      Store.add([entry(ctx, %{})])
      assert {:ok, %{rolled: 1}} = Store.rollup(~U[2026-10-31 12:00:00Z])

      Store.add([entry(ctx, %{bucket_start: ~U[2026-10-31 10:30:00.000000Z]})])

      assert {:ok, %{rolled: 0}} = Store.rollup(~U[2026-10-31 12:00:00Z])
      assert [%Bucket{tx_bytes: 1_000}] = hours()

      assert [%{bucket_start: ~U[2026-10-31 10:30:00.000000Z]}] =
               Store.rows(
                 ctx.org_id,
                 [ctx.mac.id],
                 60,
                 ~U[2026-10-31 10:30:00.000000Z],
                 ~U[2026-10-31 10:31:00.000000Z]
               )
    end

    test "a reporter whose hour is rolled does not stop another reporter's same hour", ctx do
      Store.add_coverage([covered(ctx, %{})])
      assert {:ok, %{covered: 1}} = Store.rollup(~U[2026-10-31 12:00:00Z])

      Store.add_coverage([
        covered(ctx, %{seconds_seen: 5}),
        covered(ctx, %{reporter_node_id: ctx.ryzen.id, seconds_seen: 30})
      ])

      assert {:ok, %{covered: 1}} = Store.rollup(~U[2026-10-31 12:00:00Z])

      hours =
        Store.coverage(
          [ctx.mac.id, ctx.ryzen.id],
          3600,
          ~U[2026-10-31 00:00:00.000000Z],
          ~U[2026-11-01 00:00:00.000000Z]
        )

      assert hours |> Enum.map(&{&1.reporter_node_id, &1.seconds_seen}) |> Enum.sort() ==
               Enum.sort([{ctx.mac.id, 20}, {ctx.ryzen.id, 30}])
    end

    test "the oldest hour in reach is rolled whole, not from the seven-day cutoff", ctx do
      Store.add([
        entry(ctx, %{bucket_start: ~U[2026-10-24 10:15:00.000000Z]}),
        entry(ctx, %{bucket_start: ~U[2026-10-24 10:45:00.000000Z]})
      ])

      assert {:ok, %{rolled: 1}} = Store.rollup(~U[2026-10-31 10:30:00Z])
      assert [%Bucket{bucket_start: ~U[2026-10-24 10:00:00.000000Z], tx_bytes: 2_000}] = hours()
    end

    test "the hour's peer node is the latest minute's that resolved one", ctx do
      Store.add([
        entry(ctx, %{bucket_start: ~U[2026-10-31 10:15:00.000000Z], peer_node_id: ctx.mac.id}),
        entry(ctx, %{bucket_start: ~U[2026-10-31 10:30:00.000000Z]}),
        entry(ctx, %{bucket_start: ~U[2026-10-31 10:45:00.000000Z], peer_node_id: nil})
      ])

      assert {:ok, %{rolled: 1}} = Store.rollup(~U[2026-10-31 12:00:00Z])
      assert [%Bucket{peer_node_id: peer_node_id}] = hours()
      assert peer_node_id == ctx.ryzen.id
    end
  end

  describe "pruning" do
    test "minute rows older than seven days go; hour rows stay", ctx do
      Store.add([
        entry(ctx, %{bucket_start: ~U[2026-10-23 10:00:00.000000Z]}),
        entry(ctx, %{bucket_start: ~U[2026-10-25 10:00:00.000000Z]}),
        entry(ctx, %{bucket_start: ~U[2026-10-23 10:00:00.000000Z], bucket_seconds: 3600})
      ])

      Store.add_coverage([
        covered(ctx, %{bucket_start: ~U[2026-10-23 10:00:00.000000Z]}),
        covered(ctx, %{bucket_start: ~U[2026-10-25 10:00:00.000000Z]})
      ])

      assert {:ok, %{deleted: 2}} = Store.prune_minutes(~U[2026-10-31 10:00:00Z])

      assert Repo.all(Bucket) |> Enum.map(&{&1.bucket_seconds, &1.bucket_start}) |> Enum.sort() ==
               [
                 {60, ~U[2026-10-25 10:00:00.000000Z]},
                 {3600, ~U[2026-10-23 10:00:00.000000Z]}
               ]

      assert [%CoverageBucket{bucket_start: ~U[2026-10-25 10:00:00.000000Z]}] =
               Repo.all(CoverageBucket)
    end

    test "hour rows older than thirteen months go", ctx do
      Store.add([
        entry(ctx, %{bucket_start: ~U[2025-09-29 10:00:00.000000Z], bucket_seconds: 3600}),
        entry(ctx, %{bucket_start: ~U[2025-10-01 10:00:00.000000Z], bucket_seconds: 3600})
      ])

      Store.add_coverage([
        covered(ctx, %{bucket_start: ~U[2025-09-29 10:00:00.000000Z], bucket_seconds: 3600})
      ])

      # Thirteen months before 2026-10-31 is 2025-09-30 (`DateTime.shift/2` clamps).
      assert {:ok, %{deleted: 2}} = Store.prune_hours(~U[2026-10-31 10:00:00Z])
      assert [%Bucket{bucket_start: ~U[2025-10-01 10:00:00.000000Z]}] = Repo.all(Bucket)
      assert Repo.all(CoverageBucket) == []
    end
  end
end
