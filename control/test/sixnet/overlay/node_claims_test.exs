defmodule Sixnet.Overlay.NodeClaimsTest do
  @moduledoc """
  Whose a node is, for each tenant: what the stream says, the row it makes,
  and how it is read. `SixnetWeb.Api.SharedDeviceTest` drives the same over
  HTTP.
  """

  # Not async, for the reason `Sixnet.Overlay.NodeLedgerTest` is not.
  use Sixnet.DataCase, async: false

  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.DerpAdmission
  alias Sixnet.Overlay.DerpRevocation
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeReducer
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Subjects

  describe "the fold" do
    @start ~U[2026-12-20 10:00:00.000000Z]

    defp fold(events) do
      events
      |> Enum.with_index()
      |> Enum.map(fn {{kind, payload}, n} ->
        %{kind: kind, payload: payload, occurred_at: at(n)}
      end)
      |> NodeReducer.reduce()
    end

    defp at(n), do: DateTime.add(@start, n, :minute)
    defp enrolled, do: {"enrolled", %{"name" => "n", "user_id" => "ada"}}

    defp claimed(id, extra \\ %{}),
      do:
        {"claimed",
         Map.merge(%{"claim_id" => id, "tenant_id" => "t-#{id}", "name" => "n-#{id}"}, extra)}

    defp ended(id), do: {"claim_ended", %{"claim_id" => id, "reason" => "test"}}
    defp claims(state), do: Enum.map(state.claims, &{&1.id, &1.name, &1.ended_at})

    test "keeps each tenant's claim, and ends only the one named" do
      state = fold([enrolled(), claimed("a"), claimed("b"), ended("a")])
      assert claims(state) == [{"a", "n-a", at(3)}, {"b", "n-b", nil}]
      assert Enum.map(state.claims, & &1.claimed_at) == [at(1), at(2)]
      assert state.status == :active
      assert state.user_id == "ada"
    end

    test "an end repeated, or of a claim it does not know, says nothing new" do
      state = fold([enrolled(), claimed("a"), ended("a"), ended("a"), ended("?")])
      assert claims(state) == [{"a", "n-a", at(2)}]
    end

    test "revoking the node ends what is left, at the revocation" do
      state = fold([enrolled(), claimed("a"), claimed("b"), ended("a"), {"revoked", %{}}])
      assert claims(state) == [{"a", "n-a", at(3)}, {"b", "n-b", at(4)}]
    end

    test "a claim written after the revocation is one that ended with it" do
      state = fold([enrolled(), {"revoked", %{}}, claimed("a"), claimed("b")])
      assert claims(state) == [{"a", "n-a", at(1)}, {"b", "n-b", at(1)}]
      assert state.status == :revoked
    end

    test "a new name is the enroller's and not another tenant's" do
      renamed = {"renamed", %{"name" => "new"}}
      state = fold([enrolled(), claimed("a"), claimed("b"), renamed])
      assert claims(state) == [{"a", "new", nil}, {"b", "n-b", nil}]

      state = fold([enrolled(), claimed("a"), claimed("b"), ended("a"), renamed])
      assert claims(state) == [{"a", "n-a", at(3)}, {"b", "n-b", nil}]
    end

    test "the tokens of the claim that ended end with it, and no others" do
      token = &{"token_issued", %{"jti" => &1, "enrollment_id" => &2}}

      state =
        fold([
          enrolled(),
          claimed("a", %{"enrollment_id" => "e-a"}),
          claimed("b", %{"enrollment_id" => "e-b"}),
          token.("one", "e-a"),
          token.("two", "e-b"),
          token.("neither", nil),
          ended("a")
        ])

      assert Enum.map(state.runtime_tokens, &{&1.jti, &1.revoked_at}) ==
               [{"one", at(6)}, {"two", nil}, {"neither", nil}]
    end
  end

  describe "the fold of a claim's expiry" do
    defp expiring(id, at), do: claimed(id, %{"expires_at" => DateTime.to_iso8601(at)})

    defp expiry_set(id, at),
      do: {"claim_expiry_set", %{"claim_id" => id, "expires_at" => at && DateTime.to_iso8601(at)}}

    defp lapsed(id), do: {"claim_lapsed", %{"claim_id" => id}}
    defp expiries(state), do: Enum.map(state.claims, &{&1.id, &1.expires_at, &1.lapsed_at})

    test "a claim has none unless it was given one, and keeps the one it was given" do
      state = fold([enrolled(), claimed("a"), expiring("b", at(600))])
      assert expiries(state) == [{"a", nil, nil}, {"b", at(600), nil}]
    end

    test "a stream written before there were any folds as it did" do
      events = [enrolled(), claimed("a"), claimed("b"), ended("a")]
      state = fold(events)
      assert expiries(state) == [{"a", nil, nil}, {"b", nil, nil}]
      assert claims(state) == [{"a", "n-a", at(3)}, {"b", "n-b", nil}]
    end

    test "is set on the claim named and no other" do
      state = fold([enrolled(), claimed("a"), claimed("b"), expiry_set("b", at(600))])
      assert expiries(state) == [{"a", nil, nil}, {"b", at(600), nil}]
    end

    test "a lapse is recorded at its own instant, once, and only on a claim with an expiry" do
      state =
        fold([
          enrolled(),
          expiring("a", at(2)),
          claimed("b"),
          lapsed("a"),
          lapsed("a"),
          lapsed("b")
        ])

      assert expiries(state) == [{"a", at(2), at(3)}, {"b", nil, nil}]
    end

    test "a later expiry, or none, clears the lapse; one already passed leaves it" do
      lapsed = [enrolled(), expiring("a", at(2)), lapsed("a")]

      assert expiries(fold(lapsed ++ [expiry_set("a", at(600))])) == [{"a", at(600), nil}]
      assert expiries(fold(lapsed ++ [expiry_set("a", nil)])) == [{"a", nil, nil}]
      assert expiries(fold(lapsed ++ [expiry_set("a", at(1))])) == [{"a", at(1), at(2)}]

      # Set to a time already passed, with no lapse recorded yet: the sweep's.
      state = fold([enrolled(), expiring("a", at(600)), expiry_set("a", at(1))])
      assert expiries(state) == [{"a", at(1), nil}]
    end

    test "nothing is said of a claim that ended, or of a node that was revoked" do
      state =
        fold([
          enrolled(),
          expiring("a", at(600)),
          ended("a"),
          expiry_set("a", at(900)),
          lapsed("a"),
          expiry_set("?", at(900))
        ])

      assert expiries(state) == [{"a", at(600), nil}]

      state =
        fold([
          enrolled(),
          expiring("a", at(600)),
          {"revoked", %{}},
          expiry_set("a", nil),
          lapsed("a")
        ])

      assert expiries(state) == [{"a", at(600), nil}]
      assert claims(state) == [{"a", "n-a", at(2)}]
    end

    test "an expiry is the same instant however it was written" do
      plus =
        {"claim_expiry_set", %{"claim_id" => "a", "expires_at" => "2027-06-01T12:00:00+02:00"}}

      state = fold([enrolled(), claimed("a"), plus])
      assert expiries(state) == [{"a", ~U[2027-06-01 10:00:00.000000Z], nil}]
    end
  end

  describe "the rows" do
    setup do
      %{node: gateway} = platform!()
      [one, two] = [tenant!(), tenant!()]
      node = node!(one.network, %{user_id: one.person})
      %{one: one, two: two, node: Repo.get!(Node, node), gateway: gateway}
    end

    defp tenant! do
      credential = credential!()
      network = network!(credential)

      %{
        id: NodeClaims.tenant_of(network),
        credential: credential,
        network: network,
        person: member!(credential, network),
        actor: Actor.system(:test, network_id: network)
      }
    end

    defp claim(tenant, node, person \\ nil),
      do: Nodes.claim(tenant.actor, node, %{user_id: person || tenant.person, name: "theirs"})

    defp rows(node) do
      NodeClaim
      |> Repo.all()
      |> Enum.filter(&(&1.node_id == node.id))
      |> Enum.sort_by(& &1.claimed_at, DateTime)
      |> Enum.map(&Map.drop(&1, [:__meta__, :inserted_at, :updated_at]))
    end

    test "are made by enrolling and claiming, and put back by a rebuild", ctx do
      assert [%{tenant_id: tenant, user_id: person, ended_at: nil}] = rows(ctx.node)
      assert {tenant, person} == {ctx.one.id, ctx.one.person}

      {:ok, _node} = claim(ctx.two, ctx.node)
      {:ok, _node} = Nodes.release(ctx.one.actor, ctx.node, ctx.one.id, "sold")
      before = rows(ctx.node)
      assert [%{ended_at: %DateTime{}}, %{ended_at: nil}] = before

      for damage <- [
            fn -> Repo.update_all(NodeClaim, set: [name: "invented", ended_at: @start]) end,
            fn -> Repo.delete_all(NodeClaim) end
          ] do
        damage.()
        refute rows(ctx.node) == before
        assert {:ok, _} = Ledger.rebuild(NodeEvent.ledger_spec(), ctx.node.id)
        assert rows(ctx.node) == before
      end
    end

    test "allow a tenant one live claim on a node, in the code and the database", ctx do
      other = member!(ctx.one.credential, ctx.one.network)
      assert {:error, :already_claimed} = claim(ctx.one, ctx.node)
      assert {:error, :already_claimed} = claim(ctx.one, ctx.node, other)

      [row] = rows(ctx.node)

      insert = fn attrs ->
        %NodeClaim{}
        |> NodeClaim.changeset(row |> Map.from_struct() |> Map.merge(attrs))
        |> Repo.insert()
      end

      assert {:error, changeset} = insert.(%{id: UUIDv7.generate()})
      assert %{tenant_id: [_taken]} = errors_on(changeset)

      # The platform's are null, which a plain unique index would not compare.
      platform = Repo.get_by!(NodeClaim, node_id: ctx.gateway.id)
      assert is_nil(platform.tenant_id)

      assert {:error, _changeset} =
               %NodeClaim{}
               |> NodeClaim.changeset(%{Map.from_struct(platform) | id: UUIDv7.generate()})
               |> Repo.insert()
    end

    test "name exactly one owner", ctx do
      assert_raise Postgrex.Error, ~r/node_claims_exactly_one_owner/, fn ->
        Repo.query!("UPDATE node_claims SET user_id = NULL WHERE node_id = $1", [
          Ecto.UUID.dump!(ctx.node.id)
        ])
      end
    end

    test "are not made for a revoked node or somebody outside the network", ctx do
      assert {:error, :subject_not_in_organization} = claim(ctx.two, ctx.node, ctx.one.person)
      {:ok, _revoked} = Nodes.revoke(ctx.one.actor, ctx.node, "test")
      assert {:error, :node_not_active} = claim(ctx.two, ctx.node)
    end

    test "are read by tenant, and tell one nothing of the other", ctx do
      assert %{name: "unclaimed", status: :revoked, user_id: nil} =
               NodeClaims.seen_in(ctx.node, ctx.two.network)

      {:ok, node} = claim(ctx.two, ctx.node)

      assert %{name: "theirs", status: :active, user_id: person} =
               NodeClaims.seen_in(node, ctx.two.network)

      assert person == ctx.two.person
      assert NodeClaims.seen_in(node, ctx.one.network).user_id == ctx.one.person
      assert NodeClaims.oldest(node.id).tenant_id == ctx.one.id
      assert NodeClaims.enroller(node.id) == {:ok, ctx.one.id}

      {:ok, seen} = Nodes.release(ctx.one.actor, node, ctx.one.id, "sold")
      assert seen.status == :revoked
      assert NodeClaims.seen_in(node, ctx.one.network).status == :revoked
      assert NodeClaims.seen_in(node, ctx.two.network).status == :active
      assert NodeClaims.oldest(node.id).tenant_id == ctx.two.id
      assert NodeClaims.enroller(node.id) == {:ok, ctx.one.id}
      assert Nodes.active_for_user(ctx.one.person) == []
      assert [%{user_id: ^person}] = Nodes.active_for_user(ctx.two.person)
    end

    # A tenant reads a node only by its own live claim, and a second claim is
    # refused on the platform's nodes, a runtime's and a computer's ("what may
    # not be attached"). So this is the one node with a claim of no tenant
    # that a tenant comes to read: a person's device that joined a network
    # with no tenant, and that a tenant then claims. It is another's as well
    # to that tenant, which is what it is.
    test "count a claim with no tenant as another's, on the one node a tenant can then read",
         ctx do
      stub_head!()
      scope = overlay_scope_fixture()
      %{node: node} = registered_enrollment_fixture(scope)
      assert is_nil(NodeClaims.tenant_of(scope.network_id))
      assert [%NodeClaim{tenant_id: nil, user_id: user}] = NodeClaims.live(node.id)
      assert is_binary(user)
      refute NodeClaims.another?(node.id, nil)

      assert {:ok, _claimed} = claim(ctx.two, node)
      assert Enum.sort(NodeClaims.claimants(node.id)) == Enum.sort([nil, ctx.two.id])
      assert NodeClaims.another?(node.id, ctx.two.id)
      assert node.id in NodeClaims.shared()

      # And not the platform's gateway, which every tenant's network lists.
      refute NodeClaims.another?(ctx.gateway.id, nil)
      assert {:error, :node_not_shareable} = claim(ctx.two, ctx.gateway)
    end

    test "leave the platform's gateway the platform's in every network", ctx do
      for network <- [ctx.one.network, ctx.two.network] do
        seen = NodeClaims.seen_in(ctx.gateway, network)
        assert {seen.status, seen.machine_id} == {:active, ctx.gateway.machine_id}
      end

      refute NodeClaims.ever?(ctx.gateway.id, ctx.one.id)

      assert {:error, :node_not_claimed} =
               Nodes.release(ctx.one.actor, ctx.gateway, ctx.one.id, "mine")

      assert Repo.get!(Node, ctx.gateway.id).status == :active
    end

    test "a relay counts the device against the tenant that has had it longest", ctx do
      bytes = :crypto.strong_rand_bytes(32)

      {:ok, node} =
        Nodes.enroll(ctx.one.actor, %{
          name: "laptop",
          user_id: ctx.one.person,
          head_node_id: "hn-#{System.unique_integer([:positive])}",
          node_key: "nodekey:" <> Base.encode16(bytes, case: :lower)
        })

      place = fn tenant ->
        network = Repo.get!(Network, tenant.network)
        {:ok, _grant} = Overlay.grant_address(tenant.actor, node, network)
      end

      leased_to = fn ->
        assert {:lease, lease} = DerpAdmission.authorize(bytes, 900, DateTime.utc_now())
        {lease.owner_kind, lease.organization}
      end

      place.(ctx.one)
      assert leased_to.() == {"user", "user:" <> ctx.one.person}
      {:ok, _} = claim(ctx.two, node)
      place.(ctx.two)
      assert leased_to.() == {"user", "user:" <> ctx.one.person}

      # The key goes on being admitted, for whoever is left.
      {:ok, _} = Nodes.release(ctx.one.actor, node, ctx.one.id, "sold")
      assert leased_to.() == {"user", "user:" <> ctx.two.person}
      refute Repo.exists?(from(r in DerpRevocation, where: r.node_id == ^node.id))
    end
  end

  describe "what may not be attached" do
    setup do
      %{node: gateway} = platform!()
      stub_head!()
      scope = overlay_scope_fixture()
      %{node: node} = registered_enrollment_fixture(scope)
      %{scope: scope, node: node, gateway: gateway}
    end

    test "a runtime's enrolment", ctx do
      runtime = case_runtime_fixture(ctx.scope)
      %{enrollment: enrollment, nonce: nonce} = issued(ctx.scope, %{case_runtime_id: runtime.id})
      assert refused(ctx.node, enrollment, nonce)
    end

    test "a runtime's node", ctx do
      {node, _grant} = case_node_fixture(ctx.scope)
      %{enrollment: enrollment, nonce: nonce} = issued(ctx.scope, %{user_id: ctx.scope.id})
      assert refused(node, enrollment, nonce)
    end

    test "the platform's enrolment, whatever it is for", ctx do
      platform = Actor.system(:test, network_id: Network.platform_id())
      staff = person_of(ctx.scope).id
      {:ok, _membership} = Subjects.add_member(platform.network_id, staff)

      for owner <- [%{machine_id: ctx.gateway.machine_id}, %{user_id: staff}] do
        %{enrollment: enrollment, nonce: nonce} = issued(platform, owner)
        assert refused(ctx.node, enrollment, nonce)
      end

      assert [%{user_id: user_id}] = NodeClaims.live(ctx.node.id)
      assert user_id == ctx.scope.id
    end

    test "the platform's gateway", ctx do
      %{enrollment: enrollment, nonce: nonce} = issued(ctx.scope, %{user_id: ctx.scope.id})
      assert refused(ctx.gateway, enrollment, nonce)
    end

    # Marked by the trade that minted it, or only by the machine it is for.
    test "a computer's enrolment", ctx do
      {computer, machine} = computers_machine!(ctx.scope)

      for owner <- [
            %{machine_id: machine, computer_id: computer},
            %{machine_id: machine}
          ] do
        %{enrollment: enrollment, nonce: nonce} = issued(ctx.scope, owner)
        assert refused(ctx.node, enrollment, nonce)
      end
    end

    test "a computer's node", ctx do
      {_computer, machine} = computers_machine!(ctx.scope)
      {node, _grant} = granted_node_fixture(ctx.scope, %{machine_id: machine})
      %{enrollment: enrollment, nonce: nonce} = issued(ctx.scope, %{user_id: ctx.scope.id})
      assert refused(node, enrollment, nonce)
    end

    # Asked of the writer itself, which decides under the node's lock.
    test "and the claim is what refuses the node", ctx do
      {runtime, _grant} = case_node_fixture(ctx.scope)
      {_computer, machine} = computers_machine!(ctx.scope)
      {computers, _grant} = granted_node_fixture(ctx.scope, %{machine_id: machine})

      for node <- [ctx.gateway, runtime, computers] do
        assert {:error, :node_not_shareable} =
                 Nodes.claim(ctx.scope, node, %{user_id: ctx.scope.id, name: "theirs"})
      end
    end

    defp computers_machine!(scope) do
      [computer, machine] = [UUIDv7.generate(), UUIDv7.generate()]
      subject = %{label: "box", organization_id: scope.network_id}
      {:ok, _} = Subjects.put(Map.merge(subject, %{id: computer, kind: "computer"}))

      {:ok, _} =
        Subjects.put(Map.merge(subject, %{id: machine, kind: "machine", computer_id: computer}))

      {computer, machine}
    end

    defp issued(scope, owner) do
      nonce = "nonce-#{System.unique_integer([:positive])}"
      owner = Map.put(owner, :nonce_hash, Credentials.hash(nonce))
      {:ok, enrollment} = Overlay.mint_enrollment(scope, owner)
      until = DateTime.add(DateTime.utc_now(), 600)
      key = "pak-#{System.unique_integer([:positive])}"
      {:ok, enrollment} = Overlay.issue_enrollment(scope, enrollment, key, until)
      %{enrollment: enrollment, nonce: nonce}
    end

    defp refused(node, enrollment, nonce) do
      request = %{enrollment_id: enrollment.id, nonce: nonce}

      log =
        capture_log(fn ->
          assert {:error, :refused} = Overlay.attach_node(Repo.get!(Node, node.id), request)
        end)

      refute log =~ "wrong nonce"
      assert Repo.reload!(enrollment).state == :issued
    end
  end

  describe "the network a claim is told of in" do
    setup do
      platform!()
      owner = credential!()
      %{owner: owner, home: network!(owner), other: network!(owner)}
    end

    # The claim of a node that joined with this enrolment.
    defp joined(network, attrs) do
      actor = Actor.system(:test, network_id: network)

      attrs =
        Map.merge(attrs, %{name: "one", head_node_id: "hn-#{System.unique_integer([:positive])}"})

      {:ok, node} = Overlay.enroll_node(actor, attrs)
      assert [%NodeClaim{} = claim] = NodeClaims.live(node.id)
      claim
    end

    defp enrolment(network, owner) do
      actor = Actor.system(:test, network_id: network)
      enrollment_fixture(actor, Map.put(owner, :state, :issued)).id
    end

    for {kind, key} <- [{"machine", :machine_id}, {"runtime", :case_runtime_id}] do
      test "is a #{kind}'s own, wherever its enrolment is", %{home: home} = ctx do
        for enrolled_in <- [home, ctx.other] do
          id = UUIDv7.generate()
          made = %{kind: unquote(kind), label: "one"}
          call!(ctx.owner, :put, "/networks/#{enrolled_in}/subjects/#{id}", 200, made)
          owner = %{unquote(key) => id}
          enrollment = enrolment(enrolled_in, owner)

          Subjects.Subject
          |> Repo.get!(id)
          |> Ecto.Changeset.change(organization_id: home)
          |> Repo.update!()

          claim = joined(home, Map.put(owner, :enrollment_id, enrollment))
          assert claim.enrollment_id == enrollment
          assert NodeClaims.home(claim) == home
        end
      end
    end

    test "is a person's enrolment's, and none without one", %{home: home} = ctx do
      person = member!(ctx.owner, home)
      call!(ctx.owner, :put, "/networks/#{ctx.other}/members/#{person}", 200)
      enrollment = enrolment(home, %{user_id: person})
      claim = joined(home, %{user_id: person, enrollment_id: enrollment})
      assert NodeClaims.home(claim) == home

      assert is_nil(NodeClaims.home(joined(home, %{user_id: person})))
    end
  end

  test "a network's tenant is none for the platform" do
    platform!()
    assert is_nil(NodeClaims.tenant_of(Network.platform_id()))
  end
end
