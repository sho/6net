defmodule Sixnet.Overlay.UserGrantsTest do
  @moduledoc """
  A person's nodes hold a grant in every organization the person belongs to
  that has a placed gateway, and in no other — and reconciliation places the
  platform's gateway first wherever one is missing. A membership write enqueues
  this reconciliation, and login and every link run it again as the second net;
  it has to be idempotent and it has to be the same answer however many times it
  runs.
  """

  use Sixnet.DataCase, async: true

  import ExUnit.CaptureLog
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Network
  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo

  setup do
    stub_head!()
    %{scope: overlay_scope_fixture()}
  end

  defp ids(organizations), do: Enum.map(organizations, & &1.id)

  defp grant_of(node_id, org_id),
    do: Repo.get_by(NodeGrant, node_id: node_id, organization_id: org_id)

  # A membership in an organization that has a gateway: `bound_to/2` joins,
  # `gateway_fixture/1` places the gateway there.
  defp join_gated(scope) do
    joined = organization_fixture()
    gateway_fixture(bound_to(scope, joined))
    joined
  end

  test "last eligible membership removal revokes the personal node before returning", %{
    scope: scope
  } do
    {node, _grant} = user_node_fixture(scope)
    platform_scope(scope)

    assert {:ok, _} = Sixnet.Overlay.end_membership(person_of(scope), network_of(scope))
    assert Repo.get!(Node, node.id).status == :revoked
    assert %NodeGrant{status: :inactive} = grant_of(node.id, scope.network_id)
  end

  test "removal ends access immediately but a gateway-less membership keeps personal identity", %{
    scope: scope
  } do
    {node, _grant} = user_node_fixture(scope)
    other = organization_fixture()
    organization_membership_fixture(other, person_of(scope), %{role: :member})

    assert {:ok, _} = Sixnet.Overlay.end_membership(person_of(scope), network_of(scope))
    assert Repo.get!(Node, node.id).status == :active
    assert %NodeGrant{status: :inactive} = grant_of(node.id, scope.network_id)
  end

  describe "organizations_for/1" do
    test "includes an organization with a gateway", %{scope: scope} do
      _gateway = gateway_fixture(scope)

      assert scope.network_id in ids(UserGrants.organizations_for(person_of(scope)))
    end

    test "excludes an organization without a gateway", %{scope: scope} do
      refute scope.network_id in ids(UserGrants.organizations_for(person_of(scope)))
    end

    test "excludes the platform organization even for a member of it", %{scope: scope} do
      platform = platform_scope(scope)
      _gateway = gateway_fixture(platform)

      assert ids(UserGrants.organizations_for(person_of(scope))) == []
    end

    test "lists organizations in prefix order, not name order", %{scope: scope} do
      # Bound first, so its prefix is the lower; named last.
      zeta = organization_fixture(%{name: "Zeta #{System.unique_integer([:positive])}"})
      gateway_fixture(bound_to(scope, zeta))
      alpha = organization_fixture(%{name: "Alpha #{System.unique_integer([:positive])}"})
      gateway_fixture(bound_to(scope, alpha))

      assert ids(UserGrants.organizations_for(person_of(scope))) == [zeta.id, alpha.id]
    end
  end

  describe "reconcile/1" do
    # The person's home organization is gated, so its grant is a live one.
    setup %{scope: scope} do
      gateway_fixture(scope)
      :ok
    end

    test "a membership gained is a grant ensured, and the platform's never is", %{scope: scope} do
      {node, _grant} = user_node_fixture(scope)
      joined = join_gated(scope)
      # A real platform membership, and a gateway there: everything that would
      # make it a tenant but the exclusion itself.
      gateway_fixture(platform_scope(scope))

      assert {:ok, %{ensured: [%NodeGrant{organization_id: org_id}], ended: []}} =
               UserGrants.reconcile(scope.id)

      assert org_id == joined.id
      assert %NodeGrant{status: :active} = grant_of(node.id, joined.id)
      refute grant_of(node.id, Network.platform_id())
    end

    test "a membership in an organization with no gateway is granted once one is placed", %{
      scope: scope
    } do
      {node, _grant} = user_node_fixture(scope)
      joined = organization_fixture()
      joined_scope = bound_to(scope, joined)

      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
      refute grant_of(node.id, joined.id)

      gateway_fixture(joined_scope)

      assert {:ok, %{ensured: [%NodeGrant{organization_id: org_id}], ended: []}} =
               UserGrants.reconcile(scope.id)

      assert org_id == joined.id
    end

    test "a live membership in an organization with no gateway keeps its active grant", %{
      scope: scope
    } do
      {node, _grant} = user_node_fixture(scope)
      gateless = organization_fixture()
      gateless_scope = bound_to(scope, gateless)
      {:ok, granted} = Grants.ensure(gateless_scope, node, gateless)

      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
      assert %NodeGrant{status: :active} = Repo.reload!(granted)
    end

    test "a grant that ended with nothing to say why is left alone", %{scope: scope} do
      {node, _grant} = user_node_fixture(scope)
      joined = join_gated(scope)
      {:ok, %{ensured: [grant]}} = UserGrants.reconcile(scope.id)
      Repo.update_all(from(g in NodeGrant, where: g.id == ^grant.id), set: [status: :inactive])

      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
      assert %NodeGrant{status: :inactive} = grant_of(node.id, joined.id)
    end

    test "a grant an admin deactivated is not brought back", %{scope: scope} do
      {node, _grant} = user_node_fixture(scope)
      joined = organization_fixture()
      joined_scope = bound_to(scope, joined)
      gateway_fixture(joined_scope)
      {:ok, %{ensured: [there]}} = UserGrants.reconcile(scope.id)

      {:ok, _ended} = Overlay.deactivate_address(joined_scope, there, "taken off the network")

      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
      assert grant_of(node.id, joined.id).status == :inactive
    end

    test "a membership ended is a grant ended, and its return is the same grant", %{scope: scope} do
      {node, home} = user_node_fixture(scope)
      left = join_gated(scope)
      {:ok, %{ensured: [there]}} = UserGrants.reconcile(scope.id)

      {:ok, _} = Sixnet.Overlay.end_membership(person_of(scope), left)

      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
      assert grant_of(node.id, left.id).id == there.id
      assert grant_of(node.id, left.id).status == :inactive
      assert grant_of(node.id, scope.network_id).id == home.id

      # The unique index on memberships is partial (`deleted_at IS NULL`), so a
      # fresh membership row is how a person rejoins.
      organization_membership_fixture(left, person_of(scope), %{role: :member})

      assert {:ok, %{ensured: [%NodeGrant{id: back_id, status: :active}], ended: []}} =
               UserGrants.reconcile(scope.id)

      assert back_id == there.id
      assert grant_of(node.id, left.id).dns_label == there.dns_label
    end

    test "every membership gained is a grant ensured by one run", %{scope: scope} do
      {node, _grant} = user_node_fixture(scope)
      joined = for _ <- 1..3, do: join_gated(scope).id

      assert {:ok, %{ensured: ensured, ended: []}} = UserGrants.reconcile(scope.id)

      assert Enum.sort(for grant <- ensured, do: grant.organization_id) == Enum.sort(joined)
      for org_id <- joined, do: assert(%NodeGrant{status: :active} = grant_of(node.id, org_id))
    end

    test "any refusal but :obsolete ends the run, with nothing written", %{scope: scope} do
      nodes = for _ <- 1..2, do: elem(user_node_fixture(scope), 0)
      joined = for _ <- 1..3, do: join_gated(scope).id

      # The organization a run comes to second has no address left: a node has
      # its place in the first by then, and the third is still to come.
      [_first, full, _third] = Enum.sort(joined)
      Repo.insert!(%Grants.Slot{organization_id: full, host_index: Prefix.max_host_index()})

      assert UserGrants.reconcile(scope.id) == {:error, :host_space_exhausted}
      for node <- nodes, org_id <- joined, do: refute(grant_of(node.id, org_id))
    end

    test "a second run changes nothing", %{scope: scope} do
      {_node, _grant} = user_node_fixture(scope)
      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
    end

    test "a person with no node is nothing to do", %{scope: scope} do
      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
    end

    test "a revoked node is left alone", %{scope: scope} do
      {node, _grant} = user_node_fixture(scope)
      {:ok, _} = Overlay.revoke_node(scope, node, network_of(scope), "decommissioned")
      joined = join_gated(scope)

      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
      refute grant_of(node.id, joined.id)
    end
  end

  describe "reconcile/1 places the platform's gateway" do
    # The person's home organization is gated, so the only one missing a
    # gateway is the one each test joins.
    setup %{scope: scope} do
      gateway_fixture(scope)
      :ok
    end

    # A plain membership: no admin's scope and no prefix allocated on the way
    # in, which is what a person invited into an organization has.
    defp join_gateless(scope) do
      joined = organization_fixture()
      organization_membership_fixture(joined, person_of(scope), %{role: :member})
      joined
    end

    test "an organization with no gateway is given the platform's, then the grant", %{
      scope: scope
    } do
      %{node: %{id: gateway_id}} = gateway_fixture(platform_scope(scope))
      {node, _grant} = user_node_fixture(scope)
      joined = join_gateless(scope)
      assert is_nil(joined.overlay_prefix)

      assert {:ok, %{ensured: [%NodeGrant{organization_id: org_id}], ended: []}} =
               UserGrants.reconcile(scope.id)

      assert org_id == joined.id

      assert %NodeService{node_id: ^gateway_id, kind: :gateway, status: :approved} =
               Grants.gateway_service(joined.id)

      assert %NodeGrant{status: :active} = grant_of(gateway_id, joined.id)
      assert %NodeGrant{status: :active} = grant_of(node.id, joined.id)
      assert Repo.reload!(joined).overlay_prefix
    end

    # An organization comes onto 6net with its first machine: a signup's
    # membership is no reason to spend a /64 and stand a gateway up.
    test "a member with no node places nothing", %{scope: scope} do
      gateway_fixture(platform_scope(scope))
      joined = join_gateless(scope)

      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
      assert is_nil(Grants.gateway_service(joined.id))
      assert is_nil(Repo.reload!(joined).overlay_prefix)
    end

    # Two members of one organization reconciling at once both find no
    # gateway, and the slower one's placement is refused by the indexes the
    # faster one's satisfied. Racing two runs is not practical here, so this
    # drives the slower run's step directly with a gateway already standing:
    # whatever the refusal, a gateway found on the re-read is not a warning.
    test "a placement that loses to a concurrent run's is quiet", %{scope: scope} do
      %{node: gateway} = gateway_fixture(platform_scope(scope))
      other = organization_fixture()
      %{service: standing} = gateway_fixture(bound_to(scope, other))
      platform = Platform.organization()
      actor = Actor.system(:overlay_membership, network_id: platform.id)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = UserGrants.place_gateway_in(actor, gateway, other)
        end)

      refute log =~ "could not place the platform gateway #{gateway.id}"
      assert Grants.gateway_service(other.id).id == standing.id
    end

    test "a second run places nothing and grants nothing", %{scope: scope} do
      gateway_fixture(platform_scope(scope))
      {_node, _grant} = user_node_fixture(scope)
      _joined = join_gateless(scope)
      {:ok, %{ensured: [_there]}} = UserGrants.reconcile(scope.id)

      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
    end

    test "with no platform gateway, nothing is placed and nothing granted", %{scope: scope} do
      {node, _grant} = user_node_fixture(scope)
      joined = join_gateless(scope)

      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(scope.id)
      assert is_nil(Grants.gateway_service(joined.id))
      refute grant_of(node.id, joined.id)
      assert is_nil(Repo.reload!(joined).overlay_prefix)
    end

    test "a gateway standing on another node is left standing", %{scope: scope} do
      %{node: platform_gateway} = gateway_fixture(platform_scope(scope))
      {node, _grant} = user_node_fixture(scope)
      joined = organization_fixture()
      %{service: standing} = gateway_fixture(bound_to(scope, joined))

      assert {:ok, %{ensured: [%NodeGrant{organization_id: org_id}], ended: []}} =
               UserGrants.reconcile(scope.id)

      assert org_id == joined.id
      assert Grants.gateway_service(joined.id).id == standing.id
      refute grant_of(platform_gateway.id, joined.id)
      assert %NodeGrant{status: :active} = grant_of(node.id, joined.id)
    end

    # The gateway node once held a grant here that an admin ended. `Platform`
    # will not reuse it, so placement is refused on every run: that
    # organization stays as it is, and nothing about it holds up the person's
    # grants anywhere else.
    test "an organization whose placement is refused is left alone, and the others are granted",
         %{scope: scope} do
      %{node: platform_gateway} = gateway_fixture(platform_scope(scope))
      {node, _grant} = user_node_fixture(scope)
      refused = organization_fixture()
      admin = bound_to(scope, refused)
      {:ok, ended} = Overlay.grant_address(admin, platform_gateway, refused)
      {:ok, _ended} = Overlay.deactivate_address(admin, ended, "ended by an admin")
      granted = join_gateless(scope)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %{ensured: [%NodeGrant{organization_id: org_id}], ended: []}} =
                   UserGrants.reconcile(scope.id)

          assert org_id == granted.id
        end)

      assert log =~ "could not place the platform gateway"
      assert log =~ refused.id
      assert is_nil(Grants.gateway_service(refused.id))
      refute grant_of(node.id, refused.id)
      assert %NodeGrant{status: :active} = grant_of(node.id, granted.id)
    end
  end

  # Plan §2, the #7 invariant. A caller of `reconcile_locked/2` may hold the
  # organizations row (`insert_membership/1`'s `FOR SHARE`, the close's `FOR NO
  # KEY UPDATE`) and the person's `UserGrants` lock. If its `ensure_each`
  # reached `Prefix.assign/2`, it would wait on `overlay:prefix` while a
  # `Grants.grant/3` holding `overlay:prefix` waited on that row. Every
  # assignment spends a slot, so a slot count that does not move is the proof
  # that no prefix was assigned.
  describe "reconcile_locked/2 writes no prefix" do
    setup %{scope: scope} do
      gateway_fixture(scope)
      :ok
    end

    defp slots, do: Repo.aggregate(Sixnet.Overlay.Prefix.Slot, :count)

    defp reconcile_locked(user) do
      Sixnet.AfterCommit.transact(fn ->
        with :ok <- UserGrants.lock(user.id),
             {:ok, locked} <- UserGrants.lock_organizations(user.id) do
          UserGrants.reconcile_locked(user, locked)
        end
      end)
    end

    test "for a member of an organization with no prefix, even with a platform gateway to place",
         %{scope: scope} do
      # What `reconcile/1` would place a gateway (and a prefix) for, before its
      # lock. `reconcile_locked/2` must not.
      gateway_fixture(platform_scope(scope))
      {node, _grant} = user_node_fixture(scope)
      gateless = organization_fixture()
      organization_membership_fixture(gateless, person_of(scope), %{role: :member})
      assert is_nil(gateless.overlay_prefix)

      before = slots()
      assert {:ok, %{ensured: [], ended: []}} = reconcile_locked(Repo.reload!(person_of(scope)))

      assert slots() == before
      assert is_nil(Repo.reload!(gateless).overlay_prefix)
      refute grant_of(node.id, gateless.id)
    end

    test "when it does ensure a grant, the organization already had its prefix", %{scope: scope} do
      {node, _grant} = user_node_fixture(scope)
      joined = join_gated(scope)
      prefix = Repo.reload!(joined).overlay_prefix
      assert prefix

      before = slots()

      assert {:ok, %{ensured: [%NodeGrant{organization_id: org_id}], ended: []}} =
               reconcile_locked(Repo.reload!(person_of(scope)))

      assert org_id == joined.id
      assert slots() == before
      assert Repo.reload!(joined).overlay_prefix == prefix
      assert %NodeGrant{status: :active} = grant_of(node.id, joined.id)
    end
  end

  describe "reconcile_locked/2 works only in what its caller locked" do
    setup %{scope: scope} do
      {node, _grant} = user_node_fixture(scope)
      %{node: node, joined: join_gated(scope)}
    end

    defp reconcile_within(user, locked) do
      Sixnet.AfterCommit.transact(fn ->
        :ok = UserGrants.lock(user.id)
        UserGrants.reconcile_locked(user, MapSet.new(locked))
      end)
    end

    test "to place a node", %{scope: scope, node: node, joined: joined} do
      person = Repo.reload!(person_of(scope))

      capture_log(fn ->
        assert {:error, {:revocation_orgs_changed, id}} =
                 reconcile_within(person, [scope.network_id])

        assert id == node.id
      end)

      refute grant_of(node.id, joined.id)
      assert {:ok, %{ensured: [_]}} = reconcile_within(person, [scope.network_id, joined.id])
    end

    test "and to end one with the last membership", %{scope: scope, node: node} do
      person = Repo.reload!(person_of(scope))
      for org <- Sixnet.Subjects.networks_of(person), do: end_membership(org, person)

      capture_log(fn ->
        assert {:error, {:revocation_orgs_changed, _id}} = reconcile_within(person, [])
      end)

      assert Repo.get!(Node, node.id).status == :active
      assert {:ok, _outcome} = reconcile_within(person, [scope.network_id])
      assert Repo.get!(Node, node.id).status == :revoked
    end
  end

  # Plan §2 step 4: the close locks every member's organization set at once,
  # and the set must hold each person's `lock_organizations/2` set, so that a
  # close and a per-person writer lock the same organizations.
  describe "organization_ids_for_users/1" do
    # A node can only be enrolled for a member, so each node's organization is
    # joined, the node made, and the membership ended: what is left of the
    # organization in the person's set is the node's.
    defp end_membership(org, user) do
      Repo.update_all(
        from(m in Sixnet.Subjects.Membership,
          where: m.organization_id == ^org.id and m.user_id == ^user.id
        ),
        set: [ended_at: DateTime.utc_now()]
      )
    end

    # Closes the organization by hand, its member's row ended `restamped_by`
    # seconds after the close.
    defp close_by_hand(org, user, restamped_by) do
      closed_at = DateTime.utc_now()

      Repo.update_all(from(o in Network, where: o.id == ^org.id),
        set: [closed_at: closed_at]
      )

      Repo.update_all(
        from(m in Sixnet.Subjects.Membership,
          where: m.organization_id == ^org.id and m.user_id == ^user.id
        ),
        set: [ended_at: DateTime.add(closed_at, restamped_by, :second)]
      )
    end

    defp joined_overlay_scope(user) do
      scope = overlay_scope_fixture()
      organization_membership_fixture(network_of(scope), user, %{role: :member})
      scope
    end

    test "every member's live memberships, and their active nodes' grants and enrollments",
         %{scope: scope} do
      other = workos_user_fixture()
      shared = organization_fixture()
      organization_membership_fixture(shared, other, %{role: :member})
      organization_membership_fixture(shared, person_of(scope), %{role: :member})

      left = organization_fixture()
      organization_membership_fixture(left, other, %{role: :member})
      end_membership(left, other)

      granted = joined_overlay_scope(other)
      granted_node_fixture(granted, %{user_id: other.id})
      end_membership(network_of(granted), other)

      enrolled = joined_overlay_scope(other)
      registered_enrollment_fixture(enrolled, user_id: other.id)
      end_membership(network_of(enrolled), other)

      # A close ended this one, so it still holds the person's place; the
      # second's row a deprovision re-stamped after the close, so it does not.
      closed = organization_fixture()
      organization_membership_fixture(closed, other, %{role: :member})
      close_by_hand(closed, other, 0)

      restamped = organization_fixture()
      organization_membership_fixture(restamped, other, %{role: :member})
      close_by_hand(restamped, other, 1)

      revoked = joined_overlay_scope(other)
      {gone, _grant} = granted_node_fixture(revoked, %{user_id: other.id})
      {:ok, _} = Overlay.revoke_node(revoked, gone, network_of(revoked), "lost laptop")
      end_membership(network_of(revoked), other)

      expected =
        Enum.sort([
          scope.network_id,
          shared.id,
          granted.network_id,
          enrolled.network_id,
          closed.id
        ])

      assert Enum.sort(UserGrants.organization_ids_for_users([scope.id, other.id])) ==
               expected

      per_person =
        for user <- [person_of(scope), other], reduce: MapSet.new() do
          acc -> MapSet.union(acc, MapSet.new(lock_set(user)))
        end

      assert MapSet.new(expected) == per_person
      assert UserGrants.organization_ids_for_users([]) == []
    end
  end

  # What `UserGrants.lock_organizations/2` locks for one person.
  defp lock_set(user) do
    member_orgs = Repo.all(Sixnet.Subjects.live_organization_ids([user.id]))

    node_orgs =
      Enum.flat_map(
        Sixnet.Overlay.Nodes.active_for_user(user.id),
        &Sixnet.Overlay.Nodes.revocation_org_ids(&1.id)
      )

    closed_with =
      Repo.all(Sixnet.Subjects.closed_with_organization_ids([user.id]))

    member_orgs ++ closed_with ++ node_orgs
  end
end
