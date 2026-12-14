defmodule Sixnet.Overlay.IsolationTest do
  @moduledoc """
  The negative-test ratchet (design §8 invariant 6): sibling cases and unrelated
  nodes cannot connect, proved from the renderer's own filters and nothing else.

  Every from/to pair is a row in `@matrix`, its expectation written down, so a
  loosened path fails a named test rather than slipping past a reader. The
  answers come from `Sixnet.Overlay.Render.filters_for/1` — the same builder
  the World is made from — never from a hand-written filter list and never from
  `net_check`'s own logic: the tool is a caller, the renderer is the truth.
  """

  use Sixnet.DataCase, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  # {from, to, port, :allowed | :denied, basis_or_nil}. Every allowed row names
  # the basis that opened it, and the covered bases (platform_default,
  # org_egress_selection, same_owner and machine_operator) each appear here —
  # the ratchet in `basis_coverage` depends on it.
  @matrix [
    # Siblings share an org and an org's gateway, and reach nothing of each
    # other's: two case runtimes in the same case are not a network.
    {:case_a, :case_b, 8443, :denied, nil},
    {:case_b, :case_a, 8443, :denied, nil},

    # The egress path, and its declared-port discipline. case_a earned a path to
    # the org's relay from its runtime start; case_b, with no such grant, did
    # not — the "before" of the grant, standing beside case_a's "after".
    {:case_a, :home, 8443, :allowed, :org_egress_selection},
    {:case_a, :home, 22, :denied, nil},
    {:case_b, :home, 8443, :denied, nil},

    # Cross-org isolation: beta's laptop reaches nothing in acme — not a case,
    # not the relay, and not acme's gateway, because beta's gateway grant is
    # beta's alone.
    {:laptop, :case_a, 443, :denied, nil},
    {:laptop, :home, 8443, :denied, nil},
    {:laptop, :gateway, 443, :denied, nil},

    # Platform defaults: every node reaches the gateway, on the port it declares
    # and no other.
    {:case_a, :gateway, 443, :allowed, :platform_default},
    {:case_b, :gateway, 443, :allowed, :platform_default},
    {:home, :gateway, 443, :allowed, :platform_default},
    {:case_a, :gateway, 80, :denied, nil},

    # And the gateway reaches back, but only onto approved services: a node's own
    # api listener, and the relay it runs.
    {:gateway, :case_a, 9000, :allowed, :platform_default},
    {:gateway, :home, 8443, :allowed, :platform_default},

    # One person's two machines: the mac reaches the ryzen's ssh and nothing
    # else on it, the ryzen reaches nothing on the mac, which declares nothing,
    # and the gateway — which reaches every other approved service — is not
    # given the ssh.
    {:mac, :ryzen, 22, :allowed, :same_owner},
    {:mac, :ryzen, 8080, :denied, nil},
    {:ryzen, :mac, 22, :denied, nil},
    {:gateway, :ryzen, 22, :denied, nil},
    {:case_a, :ryzen, 22, :denied, nil},

    # An organisation machine bound as a Desk host: its designated operator's
    # machines reach its ssh and nothing else on it; the box reaches nothing
    # back, and neither the gateway nor a sandbox is given the ssh.
    {:mac, :box, 22, :allowed, :machine_operator},
    {:ryzen, :box, 22, :allowed, :machine_operator},
    {:mac, :box, 8443, :denied, nil},
    {:box, :mac, 22, :denied, nil},
    {:gateway, :box, 22, :denied, nil},
    {:case_a, :box, 22, :denied, nil}
  ]

  # basis => the matrix rows that exercise it, or a signed reason it has none
  # yet. The equality with `ReachGrant`'s declared bases (below) makes this a
  # ratchet: a new basis lands only once someone adds a matrix row or writes
  # down why there is none, and a deleted basis fails until its stale entry goes.
  @basis_coverage %{
    platform_default: :covered,
    org_egress_selection: :covered,
    db_grant:
      {:not_in_phase_1, "S5 ships egress only; DbTarget migration is out of scope (master §5)"},
    preview_share: {:not_in_phase_1, "previews are Phase 3 (design §20)"},
    explicit: {:not_in_phase_1, "no explicit-grant surface exists in Phase 1"},
    same_owner: :covered,
    machine_operator: :covered
  }

  setup do
    %{world: build_world()}
  end

  for {from_key, to_key, port, expected, basis} <- @matrix do
    test "#{from_key} → #{to_key} on #{port} is #{expected}", %{world: world} do
      src = Map.fetch!(world, unquote(from_key))
      dst = Map.fetch!(world, unquote(to_key))
      port = unquote(port)

      case unquote(expected) do
        :allowed ->
          assert allowed?(src, dst, port),
                 "expected #{unquote(from_key)} → #{unquote(to_key)}:#{port} to be allowed"

          assert basis_of(src, dst, port) == unquote(basis),
                 "expected basis #{unquote(basis)} for #{unquote(from_key)} → #{unquote(to_key)}"

        :denied ->
          refute allowed?(src, dst, port),
                 "expected #{unquote(from_key)} → #{unquote(to_key)}:#{port} to be denied"
      end
    end
  end

  test "a case node cannot reach the org relay until its runtime-start grant, then can" do
    acme = overlay_scope_fixture()
    {home, _grant} = machine_node_fixture(acme)

    {:ok, egress} =
      Overlay.declare_service(acme, home, %{
        organization_id: acme.network_id,
        kind: :egress,
        port: 8443
      })

    {:ok, egress} = Overlay.approve_service(acme, egress, "the relay we run")

    runtime = case_runtime_fixture(acme)
    {case_node, _grant} = granted_node_fixture(acme, %{case_runtime_id: runtime.id})

    {:ok, _org_egress} = Overlay.select_egress_service(acme, network_of(acme), egress.id)
    {:ok, _org_egress} = Overlay.set_egress_allowlist(acme, network_of(acme), ["*.github.com"])

    src = grant_for(case_node.id, network_of(acme))
    dst = grant_for(home.id, network_of(acme))

    refute allowed?(src, dst, 8443)

    {:ok, _paths} =
      Grants.derive_for_runtime_start(acme, runtime,
        expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      )

    assert allowed?(src, dst, 8443)
    assert basis_of(src, dst, 8443) == :org_egress_selection
  end

  test "every reach-grant basis has a matrix row or a signed reason" do
    declared = Ecto.Enum.values(ReachGrant, :basis)

    assert MapSet.new(declared) == MapSet.new(Map.keys(@basis_coverage)), """
    ReachGrant's declared bases and @basis_coverage have drifted apart.
      declared but uncovered (add a matrix row, or a signed reason): \
    #{inspect(MapSet.to_list(MapSet.difference(MapSet.new(declared), MapSet.new(Map.keys(@basis_coverage)))))}
      covered but no longer declared (delete the stale entry): \
    #{inspect(MapSet.to_list(MapSet.difference(MapSet.new(Map.keys(@basis_coverage)), MapSet.new(declared))))}
    """

    for {basis, :covered} <- @basis_coverage do
      assert Enum.any?(@matrix, &match?({_from, _to, _port, :allowed, ^basis}, &1)),
             "basis #{basis} is marked :covered but no @matrix row allows a path with it"
    end
  end

  # The whole fixture world, built once through the context's own doors: two
  # sibling case runtimes and a machine relay in acme with the platform gateway
  # over them, plus a lone node in beta. The org_egress_selection grant is
  # present (case_a's runtime has started), which is the state the matrix reads.
  defp build_world do
    acme = overlay_scope_fixture()
    gw = gateway_fixture(acme)

    {home, _home_grant} = machine_node_fixture(acme)

    {:ok, home_egress} =
      Overlay.declare_service(acme, home, %{
        organization_id: acme.network_id,
        kind: :egress,
        port: 8443
      })

    {:ok, home_egress} = Overlay.approve_service(acme, home_egress, "the relay we run")

    runtime_a = case_runtime_fixture(acme)
    {case_a, _case_a_grant} = granted_node_fixture(acme, %{case_runtime_id: runtime_a.id})

    {:ok, api} =
      Overlay.declare_service(acme, case_a, %{
        organization_id: acme.network_id,
        kind: :api,
        port: 9000
      })

    {:ok, _api} = Overlay.approve_service(acme, api, "the case's own listener")

    {case_b, _case_b_grant} = case_node_fixture(acme)

    {:ok, _org_egress} = Overlay.select_egress_service(acme, network_of(acme), home_egress.id)
    {:ok, _org_egress} = Overlay.set_egress_allowlist(acme, network_of(acme), ["*.github.com"])

    {:ok, _paths} =
      Grants.derive_for_runtime_start(acme, runtime_a,
        expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      )

    {mac, _mac_grant} = user_node_fixture(acme)
    {ryzen, _ryzen_grant} = user_node_fixture(acme)

    {:ok, ssh} =
      Overlay.declare_service(acme, ryzen, %{
        organization_id: acme.network_id,
        kind: :ssh,
        port: 22
      })

    {:ok, ssh} = Overlay.approve_service(acme, ssh, "their own machines may reach it")

    # `{:ok, :exists}` once approval derives it; the path is the point either way.
    {:ok, _path} =
      ReachGrants.grant_same_owner(acme, mac.id, ssh, owner_id: acme.id)

    # A server the person operates. The Desk binding declares the ssh, and
    # the client, which knows who operates what, grants the two paths.
    {box, _box_grant} = machine_node_fixture(acme)
    box_machine = Repo.get!(Sixnet.Subjects.Subject, box.machine_id)
    {:ok, box_ssh} = Services.declare_machine_service(box_machine, :ssh, 22)
    operates = UUIDv7.generate()

    for operator <- [mac, ryzen] do
      {:ok, _path} =
        ReachGrants.grant_machine_operator(acme, operator.id, box_ssh, relation_id: operates)
    end

    beta = overlay_scope_fixture()
    {laptop, _laptop_grant} = user_node_fixture(beta)

    %{
      box: grant_for(box.id, network_of(acme)),
      case_a: grant_for(case_a.id, network_of(acme)),
      case_b: grant_for(case_b.id, network_of(acme)),
      home: grant_for(home.id, network_of(acme)),
      gateway: grant_for(gw.node.id, network_of(acme)),
      mac: grant_for(mac.id, network_of(acme)),
      ryzen: grant_for(ryzen.id, network_of(acme)),
      laptop: grant_for(laptop.id, network_of(beta))
    }
  end

  # True when the renderer draws a filter from src to dst carrying the port —
  # asked of `filters_for/1`, over the destination's organization (the org the
  # path lives in), exactly as the head would enforce it.
  defp allowed?(src_grant, dst_grant, port) do
    src = "#{Render.address(src_grant)}/128"
    dst = "#{Render.address(dst_grant)}/128"

    dst_grant.organization
    |> filters()
    |> Enum.any?(&(&1["src"] == src and &1["dst"] == dst and port in &1["ports"]))
  end

  defp filters(organization) do
    reach =
      ReachGrant
      |> where([reach], reach.organization_id == ^organization.id)
      |> Repo.all()

    grants =
      NodeGrant
      |> where([grant], grant.organization_id == ^organization.id)
      |> preload(:organization)
      |> Repo.all()

    services =
      NodeService
      |> where([service], service.organization_id == ^organization.id)
      |> preload(:organization)
      |> Repo.all()

    Render.filters_for(%{
      reach_grants: reach,
      grants: grants,
      services: services,
      now: DateTime.utc_now()
    })
  end

  # The basis of the live reach grant that opened src → dst on this port, read
  # off the ledger's projection — so the matrix's basis column is the row's own,
  # not a label the test invented.
  defp basis_of(src_grant, dst_grant, port) do
    ReachGrant
    |> where([reach], reach.organization_id == ^dst_grant.organization_id)
    |> where([reach], reach.grantee_node_id == ^src_grant.node_id)
    |> preload(:service)
    |> Repo.all()
    |> Enum.find(fn reach ->
      reach.service.node_id == dst_grant.node_id and reach.service.port == port and live?(reach)
    end)
    |> case do
      %ReachGrant{basis: basis} -> basis
      nil -> nil
    end
  end

  defp live?(%ReachGrant{status: :active, expires_at: nil}), do: true

  defp live?(%ReachGrant{status: :active, expires_at: %DateTime{} = expires_at}),
    do: DateTime.compare(expires_at, DateTime.utc_now()) == :gt

  defp live?(%ReachGrant{}), do: false

  defp grant_for(node_id, organization) do
    NodeGrant
    |> where([grant], grant.node_id == ^node_id and grant.organization_id == ^organization.id)
    |> preload(:organization)
    |> Repo.one!()
  end
end
