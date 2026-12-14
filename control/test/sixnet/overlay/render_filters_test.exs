defmodule Sixnet.Overlay.RenderFiltersTest do
  @moduledoc """
  The "same function" claim, executable: `Render.world_for/6` embeds exactly
  what `Render.filters_for/1` builds. A future World that grows a filter from
  anywhere else fails here — which is what lets `net_check` and the isolation
  matrix trust the renderer's own builder instead of a second opinion.

  `filters_for/1` already exists (render.ex:393) and `world_for/6` already
  consumes it (render.ex:269), so this is a guard on that invariant, not the
  extraction the plan first envisioned (which cited a `Render.world/1` that
  never shipped).
  """

  use Sixnet.DataCase, async: false

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.Render
  alias Sixnet.Repo

  import Ecto.Query

  test "world_for's filters are exactly Render.filters_for/1's output" do
    scope = overlay_scope_fixture()
    gateway = gateway_fixture(scope)
    {case_node, _grant} = case_node_fixture(scope)

    org = network_of(scope)
    now = DateTime.utc_now()

    grants = org_rows(NodeGrant, org.id) |> Repo.preload(:organization)
    services = org_rows(NodeService, org.id) |> Repo.preload(:organization)
    reach_grants = org_rows(ReachGrant, org.id)
    org_egress = Sixnet.Overlay.EgressSelection.get(org.id)

    services_by_id = Map.new(services, &{&1.id, &1})

    touched =
      Enum.filter(reach_grants, fn reach ->
        reach.grantee_node_id == case_node.id or
          Map.fetch!(services_by_id, reach.service_id).node_id == case_node.id
      end)

    opts = %{
      revision: 1,
      base_domain: "overlay.test",
      platform_hostname: "gateway.overlay.test",
      public_records: [],
      gateway_addresses: %{org.id => grant_address_string(gateway.grant)},
      now: now,
      computer: false,
      derp_map: %{}
    }

    world = Render.world_for(case_node, grants, services, reach_grants, org_egress, opts)

    expected =
      Render.filters_for(%{
        reach_grants: touched,
        grants: grants,
        services: services,
        now: now
      })

    assert world["filters"] == expected
    assert world["filters"] != []
  end

  defp org_rows(schema, org_id) do
    schema
    |> where([row], row.organization_id == ^org_id)
    |> Repo.all()
  end
end
