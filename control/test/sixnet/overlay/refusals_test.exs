defmodule Sixnet.Overlay.RefusalsTest do
  @moduledoc """
  What a node may say about a refusal: only edges of one organization it is
  an end of, addresses read as numbers, and each explained by the same
  filters the nodes enforce.
  """

  use Sixnet.DataCase, async: true

  import ExUnit.CaptureLog
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.ReachRefusal
  alias Sixnet.Overlay.Refusals

  setup do
    stub_head!()
    scope = overlay_scope_fixture()
    {mac, mac_grant} = user_node_fixture(scope, name: "mac")
    {ryzen, ryzen_grant} = user_node_fixture(scope, name: "ryzen")

    %{scope: scope, mac: mac, mac_grant: mac_grant, ryzen: ryzen, ryzen_grant: ryzen_grant}
  end

  defp edge(source, destination, overrides \\ %{}) do
    now = DateTime.utc_now()

    Map.merge(
      %{
        side: :destination,
        source_address: source,
        destination_address: destination,
        protocol: :tcp,
        port: 8080,
        count: 14,
        first_seen_at: DateTime.add(now, -120, :second),
        last_seen_at: now
      },
      overrides
    )
  end

  defp batch(edges, overflow \\ 0), do: %{edges: edges, overflow: overflow}
  defp rows, do: Repo.all(ReachRefusal)

  test "a stamp at second precision, as the wire sends it, is recorded", ctx do
    mac = grant_address_string(ctx.mac_grant)
    ryzen = grant_address_string(ctx.ryzen_grant)

    stamps = %{first_seen_at: ~U[2026-10-11 08:00:00Z], last_seen_at: ~U[2026-10-11 08:01:00Z]}

    assert {:ok, %{recorded: 1}} =
             Overlay.record_refusals(ctx.ryzen, batch([edge(mac, ryzen, stamps)]))

    assert [%ReachRefusal{last_seen_at: ~U[2026-10-11 08:01:00.000000Z]}] = rows()
  end

  test "the destination reports a SYN its filter dropped", ctx do
    mac = grant_address_string(ctx.mac_grant)
    ryzen = grant_address_string(ctx.ryzen_grant)

    assert {:ok, %{recorded: 1, dropped: 0}} =
             Overlay.record_refusals(ctx.ryzen, batch([edge(mac, ryzen)]))

    assert [row] = rows()
    assert row.organization_id == ctx.scope.network_id
    assert row.reporter_node_id == ctx.ryzen.id
    assert row.source_node_id == ctx.mac.id
    assert row.destination_node_id == ctx.ryzen.id
    assert {row.side, row.protocol, row.port, row.count} == {:destination, :tcp, 8080, 14}
    assert row.reason == :no_grant
  end

  test "every spelling of an address is the same machine", ctx do
    ryzen = grant_address_string(ctx.ryzen_grant)
    {:ok, tuple} = ryzen |> String.to_charlist() |> :inet.parse_ipv6strict_address()

    expanded =
      tuple
      |> Tuple.to_list()
      |> Enum.map_join(":", &(&1 |> Integer.to_string(16) |> String.pad_leading(4, "0")))

    # `expanded` is zero-padded upper case; its lower case is a third spelling.
    for spelling <- [ryzen, expanded, String.downcase(expanded)] do
      assert {:ok, %{recorded: 1}} =
               Refusals.record(
                 ctx.ryzen,
                 batch([edge(grant_address_string(ctx.mac_grant), spelling)])
               )
    end

    assert rows() |> Enum.map(& &1.destination_node_id) |> Enum.uniq() == [ctx.ryzen.id]
  end

  test "an address that is no active 6net grant is dropped", ctx do
    ryzen = grant_address_string(ctx.ryzen_grant)

    for source <- [
          "10.0.0.1",
          "fd7a:115c:a1e0::1",
          "fd06:6e7:0:2::ffff",
          "nonsense",
          "fe80::1%utun4"
        ] do
      assert {:ok, %{recorded: 0, dropped: 1}} =
               Refusals.record(ctx.ryzen, batch([edge(source, ryzen)]))
    end

    assert rows() == []
  end

  test "a node may only report edges it is the named end of", ctx do
    {other, other_grant} = user_node_fixture(ctx.scope, name: "other")
    mac = grant_address_string(ctx.mac_grant)
    ryzen = grant_address_string(ctx.ryzen_grant)

    # `other` claims ryzen dropped the Mac's SYN.
    assert {:ok, %{recorded: 0, dropped: 1}} =
             Refusals.record(other, batch([edge(mac, ryzen)]))

    # `other` claims it had no path from the Mac.
    assert {:ok, %{recorded: 0, dropped: 1}} =
             Refusals.record(other, batch([edge(mac, ryzen, %{side: :source})]))

    # The Mac, as the source, may.
    assert {:ok, %{recorded: 1}} =
             Refusals.record(
               ctx.mac,
               batch([edge(mac, grant_address_string(other_grant), %{side: :source})])
             )
  end

  test "an edge across two organizations is dropped, and nothing reaches the other tenant", ctx do
    elsewhere = bound_to(ctx.scope, organization_fixture())
    {_stranger, stranger_grant} = user_node_fixture(elsewhere, name: "stranger")

    assert {:ok, %{recorded: 0, dropped: 1}} =
             Refusals.record(
               ctx.ryzen,
               batch([
                 edge(grant_address_string(stranger_grant), grant_address_string(ctx.ryzen_grant))
               ])
             )

    assert rows() == []
  end

  test "the reason is the renderer's: no grant, then port not declared, then allowed now", ctx do
    mac = grant_address_string(ctx.mac_grant)
    ryzen = grant_address_string(ctx.ryzen_grant)

    {:ok, ssh} =
      Overlay.declare_own_service(ctx.scope, ryzen, %{kind: :ssh, port: 22})

    assert ssh.approved?

    {:ok, _} = Refusals.record(ctx.ryzen, batch([edge(mac, ryzen, %{port: 8080})]))
    {:ok, _} = Refusals.record(ctx.ryzen, batch([edge(mac, ryzen, %{port: 22})]))

    assert rows() |> Enum.sort_by(& &1.port) |> Enum.map(&{&1.port, &1.reason}) ==
             [{22, :stale_filter}, {8080, :port_not_declared}]
  end

  test "an edge with an end whose claim has lapsed is dropped, and the rest of its batch recorded",
       ctx do
    mac = grant_address_string(ctx.mac_grant)
    ryzen = grant_address_string(ctx.ryzen_grant)
    {studio, studio_grant} = user_node_fixture(ctx.scope, name: "studio")
    studio_address = grant_address_string(studio_grant)

    tenant = NodeClaims.tenant_of(ctx.scope.network_id)
    past = DateTime.add(DateTime.utc_now(), -60, :second)

    assert {:ok, _claim} =
             Overlay.set_claim_expiry(ctx.scope, ctx.mac, tenant, past, shorten: true)

    # The lapsed device as the source, reported by the other end.
    assert {:ok, %{recorded: 1, dropped: 1}} =
             Refusals.record(ctx.ryzen, batch([edge(mac, ryzen), edge(studio_address, ryzen)]))

    # And as the destination, reported by the source that had no path.
    assert {:ok, %{recorded: 0, dropped: 1}} =
             Refusals.record(ctx.ryzen, batch([edge(ryzen, mac, %{side: :source})]))

    assert [%ReachRefusal{source_node_id: source, reason: :no_grant}] = rows()
    assert source == studio.id
  end

  test "an edge the check refuses for a reason nobody has listed here is dropped, with a warning" do
    log =
      capture_log([level: :warning], fn ->
        assert {:drop, why} = Refusals.explained({:denied, %{reason: :network_moved, port: 22}})
        assert why =~ ":network_moved"
      end)

    assert log =~ "[warning]"
    assert log =~ ":network_moved"

    # The reasons it does know are recorded or dropped without one.
    assert capture_log([level: :warning], fn ->
             assert {:ok, :no_grant} = Refusals.explained({:denied, %{reason: :no_grant}})
             assert {:drop, _why} = Refusals.explained({:denied, %{reason: :claim_expired}})
             assert {:ok, :stale_filter} = Refusals.explained({:allowed, %{}})
           end) == ""
  end

  test "more than 256 edges is refused whole", ctx do
    mac = grant_address_string(ctx.mac_grant)
    ryzen = grant_address_string(ctx.ryzen_grant)
    edges = for port <- 1..257, do: edge(mac, ryzen, %{port: port})

    assert {:error, :too_many_edges} = Refusals.record(ctx.ryzen, batch(edges))
    assert rows() == []
  end
end
