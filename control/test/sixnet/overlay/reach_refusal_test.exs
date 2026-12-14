defmodule Sixnet.Overlay.ReachRefusalTest do
  @moduledoc """
  A refused 6net attempt is a row nobody edits and everybody may expire:
  UPDATE is refused by the shared trigger, DELETE is the retention sweep's.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.ReachRefusal

  setup do
    stub_head!()
    scope = overlay_scope_fixture()
    {mac, mac_grant} = user_node_fixture(scope, name: "mac")
    {ryzen, ryzen_grant} = user_node_fixture(scope, name: "ryzen")
    %{scope: scope, mac: mac, mac_grant: mac_grant, ryzen: ryzen, ryzen_grant: ryzen_grant}
  end

  defp attrs(ctx, overrides \\ %{}) do
    now = DateTime.utc_now()

    Map.merge(
      %{
        organization_id: ctx.scope.network_id,
        reporter_node_id: ctx.ryzen.id,
        side: :destination,
        source_node_id: ctx.mac.id,
        destination_node_id: ctx.ryzen.id,
        source_address: inet(ctx.mac_grant),
        destination_address: inet(ctx.ryzen_grant),
        protocol: :tcp,
        port: 8080,
        count: 3,
        first_seen_at: DateTime.add(now, -60, :second),
        last_seen_at: now,
        reason: :no_grant
      },
      overrides
    )
  end

  defp inet(grant) do
    {:ok, tuple} =
      grant |> grant_address_string() |> String.to_charlist() |> :inet.parse_ipv6strict_address()

    %Postgrex.INET{address: tuple, netmask: 128}
  end

  test "a refusal is recorded whole", ctx do
    assert {:ok, %ReachRefusal{} = row} = Repo.insert(ReachRefusal.recorded(attrs(ctx)))
    assert row.side == :destination
    assert row.reason == :no_grant
    assert row.port == 8080
  end

  test "the database refuses a shape the schema would not write", ctx do
    for bad <- [%{count: 0}, %{port: 0}, %{port: 65_536}] do
      assert {:error, %Ecto.Changeset{}} = Repo.insert(ReachRefusal.recorded(attrs(ctx, bad)))
    end

    later = DateTime.utc_now()
    earlier = DateTime.add(later, -1, :second)

    assert {:error, %Ecto.Changeset{}} =
             Repo.insert(
               ReachRefusal.recorded(attrs(ctx, %{first_seen_at: later, last_seen_at: earlier}))
             )
  end

  # The ledger architecture test checks only the trigger's name; this is the pin
  # that the trigger refuses UPDATE and lets the retention sweep's DELETE through.
  test "an UPDATE is refused and a DELETE is not", ctx do
    {:ok, row} = Repo.insert(ReachRefusal.recorded(attrs(ctx)))

    assert_raise Postgrex.Error, ~r/append-only/i, fn ->
      Repo.query!("UPDATE reach_refusals SET count = 9 WHERE id = $1", [Ecto.UUID.dump!(row.id)])
    end

    assert %{num_rows: 1} =
             Repo.query!("DELETE FROM reach_refusals WHERE id = $1", [Ecto.UUID.dump!(row.id)])
  end
end
