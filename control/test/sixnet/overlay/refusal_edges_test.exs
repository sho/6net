defmodule Sixnet.Overlay.RefusalEdgesTest do
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Actor
  alias Sixnet.Overlay

  setup do
    stub_head!()
    grace = overlay_scope_fixture()
    {mac, mac_grant} = user_node_fixture(grace, name: "mac")
    {ryzen, ryzen_grant} = user_node_fixture(grace, name: "ryzen")

    member = user_fixture()
    organization_membership_fixture(network_of(grace), member, %{role: :member})
    ada = scope_for_user(member, network_of(grace), :inertia)
    {ada_box, ada_grant} = granted_node_fixture(grace, %{user_id: member.id}, name: "ada-box")

    %{
      grace: grace,
      ada: ada,
      mac: mac,
      mac_grant: mac_grant,
      ryzen: ryzen,
      ryzen_grant: ryzen_grant,
      ada_box: ada_box,
      ada_grant: ada_grant
    }
  end

  test "one edge, its attempts summed and its latest reason", ctx do
    earlier = DateTime.add(DateTime.utc_now(), -300, :second)
    reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant, count: 4, at: earlier)
    latest = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant, count: 10)

    assert {:ok, [edge]} = Overlay.refused_edges(ctx.grace)
    assert edge.id == latest.id
    assert edge.organization_slug == network_of(ctx.grace).slug
    assert edge.count == 14
    assert edge.key == "#{ctx.mac.id}/#{ctx.ryzen.id}/tcp/8080"
    assert {edge.source, edge.destination} == {ctx.mac_grant.dns_label, ctx.ryzen_grant.dns_label}
    assert edge.reason == "no_grant"
    assert edge.can_allow
  end

  test "a member sees the edges they own an end of, and may allow only into their own", ctx do
    reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant)
    reach_refusal_fixture(ctx.ada_box, ctx.mac_grant, ctx.ada_grant, port: 3000)
    reach_refusal_fixture(ctx.ryzen, ctx.ada_grant, ctx.ryzen_grant, port: 5432)

    assert {:ok, edges} = Overlay.refused_edges(ctx.ada)

    assert edges |> Enum.map(&{&1.port, &1.can_allow}) |> Enum.sort() == [
             {3000, true},
             {5432, false}
           ]

    assert {:ok, all} = Overlay.refused_edges(ctx.grace)
    assert length(all) == 3
  end

  test "a mute is the muter's alone, idempotent, and undone by unmute", ctx do
    refusal = reach_refusal_fixture(ctx.ryzen, ctx.ada_grant, ctx.ryzen_grant)

    assert :ok = Overlay.mute_refusal(ctx.ada, refusal.id)
    assert :ok = Overlay.mute_refusal(ctx.ada, refusal.id)
    assert {:ok, []} = Overlay.refused_edges(ctx.ada)
    assert {:ok, [_still]} = Overlay.refused_edges(ctx.grace)

    # A newer attempt on a muted edge stays muted.
    reach_refusal_fixture(ctx.ryzen, ctx.ada_grant, ctx.ryzen_grant)
    assert {:ok, []} = Overlay.refused_edges(ctx.ada)

    assert :ok = Overlay.unmute_refusal(ctx.ada, refusal.id)
    assert :ok = Overlay.unmute_refusal(ctx.ada, refusal.id)
    assert {:ok, [_back]} = Overlay.refused_edges(ctx.ada)
  end

  test "nobody may mute an edge they cannot see", ctx do
    refusal = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant)
    assert {:error, :not_found} = Overlay.mute_refusal(ctx.ada, refusal.id)
    assert {:error, :not_found} = Overlay.mute_refusal(ctx.ada, Ecto.UUID.generate())
    assert {:error, :not_found} = Overlay.mute_refusal(ctx.ada, "not-a-uuid")
    assert {:error, :not_found} = Overlay.unmute_refusal(ctx.ada, refusal.id)
  end

  test "a gone machine is not news to someone who could not see the edge", ctx do
    refusal = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant)
    {:ok, _} = Overlay.revoke_node(ctx.grace, ctx.ryzen, network_of(ctx.grace), "gone")

    assert {:error, :not_found} = Overlay.mute_refusal(ctx.ada, refusal.id)
    assert {:error, :machine_gone} = Overlay.mute_refusal(ctx.grace, refusal.id)
  end

  test "an edge whose machine was revoked leaves the list", ctx do
    reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant)
    {:ok, _} = Overlay.revoke_node(ctx.grace, ctx.ryzen, network_of(ctx.grace), "gone")

    assert {:ok, []} = Overlay.refused_edges(ctx.grace)
  end

  test "a refusal whose machine was revoked answers machine_gone", ctx do
    refusal = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant)
    {:ok, _} = Overlay.revoke_node(ctx.grace, ctx.mac, network_of(ctx.grace), "gone")

    assert {:error, :machine_gone} = Overlay.mute_refusal(ctx.grace, refusal.id)
  end

  test "another organization's edges are never listed", ctx do
    elsewhere = bound_to(ctx.grace, organization_fixture())
    {far, far_grant} = user_node_fixture(elsewhere, name: "far")
    {_near, near_grant} = user_node_fixture(elsewhere, name: "near")
    reach_refusal_fixture(far, near_grant, far_grant)

    assert {:ok, []} = Overlay.refused_edges(ctx.grace)
  end

  test "an API key has no person and no edges", %{grace: %Actor{} = grace} do
    assert {:error, :person_required} = Overlay.refused_edges(%Actor{grace | kind: "api_key"})
  end
end
