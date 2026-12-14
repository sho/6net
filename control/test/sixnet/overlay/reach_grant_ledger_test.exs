defmodule Sixnet.Overlay.ReachGrantLedgerTest do
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.Ledger.ParityCase
  import Sixnet.OverlayFixtures, only: [bound_to: 2]

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReachGrants

  register_parity!(:overlay_reach_grants)

  # A fixed instant rather than `utc_now() + an hour`: `active_for_org/2`
  # consults the clock, and a test whose fixtures age past their own expiry
  # between compile and run is a flake waiting for a slow machine.
  @expires_at ~U[2036-08-28 10:00:00.000000Z]

  setup do
    scope = workos_user_org_scope_fixture()

    machine = machine_fixture(%{organization: network_of(scope)})
    server = granted_node(scope, "server", %{machine_id: machine.id})
    laptop = granted_node(scope, "laptop", %{user_id: scope.id})

    {:ok, service} =
      Overlay.declare_service(scope, server, %{
        organization_id: scope.network_id,
        kind: :db,
        port: 5432,
        destination: "10.0.0.4:5432"
      })

    %{scope: scope, server: server, laptop: laptop, service: service}
  end

  # `nodes.head_node_id` is UNIQUE installation-wide, so it is minted rather
  # than written down: a literal shared by two async test files is two
  # sandboxed transactions queueing on one index entry.
  defp granted_node(scope, name, owner) do
    head_node_id = "hn-#{System.unique_integer([:positive])}"

    {:ok, node} =
      Overlay.enroll_node(scope, Map.merge(%{name: name, head_node_id: head_node_id}, owner))

    {:ok, _grant} = Overlay.grant_address(scope, node, network_of(scope))

    node
  end

  defp grant(scope, laptop, service, attrs \\ %{}) do
    Overlay.grant_reach(
      scope,
      Map.merge(
        %{
          grantee_node_id: laptop.id,
          service_id: service.id,
          basis: :db_grant,
          basis_ref: service.id,
          expires_at: @expires_at
        },
        attrs
      )
    )
  end

  # A service in an organization the fixtures' nodes hold no grant in — the far
  # end of a path that names two tenants.
  # Another tenant entirely, and the scope that may act in it: a path's
  # organization is the service's, so a test about a foreign service needs both
  # the service and somebody who could legitimately have opened a path to it.
  defp foreign_service do
    scope = workos_user_org_scope_fixture()
    machine = machine_fixture(%{organization: network_of(scope)})
    server = granted_node(scope, "far-server", %{machine_id: machine.id})

    {:ok, service} =
      Overlay.declare_service(scope, server, %{
        organization_id: scope.network_id,
        kind: :db,
        port: 5432,
        destination: "10.0.0.9:5432"
      })

    {scope, service}
  end

  test "a path is granted with the decision that made it", ctx do
    assert {:ok, reach} = grant(ctx.scope, ctx.laptop, ctx.service, %{basis_ref: ctx.service.id})

    assert reach.grantee_node_id == ctx.laptop.id
    assert reach.service_id == ctx.service.id
    assert reach.organization_id == ctx.scope.network_id
    assert reach.status == :active
    assert reach.basis == :db_grant
    assert reach.basis_ref == ctx.service.id
    assert reach.expires_at == @expires_at

    assert_dense_seq(ReachGrantEvent.ledger_spec(), reach.id)
  end

  test "the organization is the service's, and the caller does not get to say", ctx do
    {:ok, reach} = grant(ctx.scope, ctx.laptop, ctx.service)

    assert reach.organization_id == ctx.scope.network_id
  end

  test "one grantee reaches one service through one grant", ctx do
    {:ok, _reach} = grant(ctx.scope, ctx.laptop, ctx.service)

    assert {:error, %Ecto.Changeset{} = changeset} = grant(ctx.scope, ctx.laptop, ctx.service)

    assert "has already been taken" in errors_on(changeset).grantee_node_id
  end

  test "the unique index is the database's, not the changeset's", ctx do
    {:ok, _reach} = grant(ctx.scope, ctx.laptop, ctx.service)

    assert_raise Ecto.ConstraintError, ~r/reach_grants_grantee_node_id_service_id_index/, fn ->
      Repo.insert!(%ReachGrant{
        grantee_node_id: ctx.laptop.id,
        service_id: ctx.service.id,
        organization_id: ctx.scope.network_id,
        status: :active,
        basis: :explicit,
        expires_at: @expires_at
      })
    end
  end

  test "the basis vocabulary is closed", ctx do
    assert ReachGrant.bases() == [
             :platform_default,
             :org_egress_selection,
             :db_grant,
             :preview_share,
             :explicit,
             :same_owner,
             :machine_operator
           ]

    changeset =
      ReachGrant.changeset(%ReachGrant{}, %{
        grantee_node_id: ctx.laptop.id,
        service_id: ctx.service.id,
        organization_id: ctx.scope.network_id,
        status: "active",
        basis: "because_i_said_so",
        expires_at: @expires_at
      })

    assert "is invalid" in errors_on(changeset).basis
  end

  test "every grant but a platform default has an expiry", ctx do
    assert {:error, %Ecto.Changeset{} = changeset} =
             grant(ctx.scope, ctx.laptop, ctx.service, %{basis: :explicit, expires_at: nil})

    assert "can't be blank" in errors_on(changeset).expires_at

    # A platform default lives exactly as long as the node's grant does, and
    # the node's grant is what deletes it.
    assert {:ok, reach} = ReachGrants.grant_default(ctx.scope, ctx.laptop.id, ctx.service)

    assert reach.expires_at == nil
  end

  test "a caller cannot name an unbounded basis; only the derivations open one", ctx do
    # A path with no expiry is the platform's to open, from the fact that
    # earns it. Naming the basis through the door would open one that never
    # dies, and nothing is appended.
    for basis <- ReachGrant.unbounded_bases(), basis <- [basis, to_string(basis)] do
      assert grant(ctx.scope, ctx.laptop, ctx.service, %{
               basis: basis,
               basis_ref: ctx.scope.id,
               expires_at: nil
             }) == {:error, :basis_not_grantable}

      assert ReachGrants.grant(ctx.scope, %{
               grantee_node_id: ctx.laptop.id,
               service_id: ctx.service.id,
               basis: basis,
               basis_ref: ctx.scope.id
             }) == {:error, :basis_not_grantable}
    end

    assert Repo.get_by(ReachGrant, grantee_node_id: ctx.laptop.id, service_id: ctx.service.id) ==
             nil
  end

  test "a path between one person's machines is bounded by its grants, not a clock", ctx do
    # `same_owner` lives as long as both grants and the service do, each of
    # which withdraws it in its own transaction; it names the owner instead.
    attrs = %{
      grantee_node_id: ctx.laptop.id,
      service_id: ctx.service.id,
      organization_id: ctx.scope.network_id,
      status: :active,
      basis: :same_owner,
      basis_ref: ctx.scope.id,
      expires_at: nil
    }

    assert ReachGrant.changeset(%ReachGrant{}, attrs).valid?

    changeset = ReachGrant.changeset(%ReachGrant{}, %{attrs | basis_ref: nil})
    assert "can't be blank" in errors_on(changeset).basis_ref

    changeset = ReachGrant.changeset(%ReachGrant{}, %{attrs | basis: :explicit})
    assert "can't be blank" in errors_on(changeset).expires_at

    assert ReachGrant.unbounded_bases() == [:platform_default, :same_owner, :machine_operator]
  end

  test "the expiry rule is the database's, not the changeset's", ctx do
    # The changeset above turns the refusal into a two-tuple; this is the
    # refusal itself, probed the way a rebuild or a second writer would hit it.
    assert %ReachGrant{expires_at: nil} =
             Repo.insert!(%ReachGrant{
               grantee_node_id: ctx.laptop.id,
               service_id: ctx.service.id,
               organization_id: ctx.scope.network_id,
               status: :active,
               basis: :same_owner,
               basis_ref: ctx.scope.id,
               expires_at: nil
             })

    assert_raise Ecto.ConstraintError, ~r/reach_grants_expiry_unless_unbounded/, fn ->
      Repo.insert!(%ReachGrant{
        grantee_node_id: ctx.laptop.id,
        service_id: ctx.service.id,
        organization_id: ctx.scope.network_id,
        status: :active,
        basis: :explicit,
        expires_at: nil
      })
    end
  end

  describe "grant_same_owner/4" do
    # One person's two machines: the laptop and a desktop, the desktop serving
    # ssh. Ownership is the caller's question (`Sixnet.Overlay.OwnerReach`);
    # this writer opens what it is told to.
    setup ctx do
      desktop = granted_node(ctx.scope, "desktop", %{user_id: ctx.scope.id})

      {:ok, ssh} =
        Overlay.declare_service(ctx.scope, desktop, %{
          organization_id: ctx.scope.network_id,
          kind: :ssh,
          port: 22
        })

      %{ssh: ssh, opts: [owner_id: ctx.scope.id]}
    end

    test "opens a path with the owner and no expiry", ctx do
      assert {:ok, reach} =
               ReachGrants.grant_same_owner(ctx.scope, ctx.laptop.id, ctx.ssh, ctx.opts)

      assert reach.status == :active
      assert reach.basis == :same_owner
      assert reach.basis_ref == ctx.scope.id
      assert reach.expires_at == nil
      assert reach.organization_id == ctx.scope.network_id
    end

    test "a second call is the path that is already open, and appends nothing", ctx do
      {:ok, reach} = ReachGrants.grant_same_owner(ctx.scope, ctx.laptop.id, ctx.ssh, ctx.opts)

      assert {:ok, :exists} =
               ReachGrants.grant_same_owner(ctx.scope, ctx.laptop.id, ctx.ssh, ctx.opts)

      assert length(Ledger.stream(ReachGrantEvent.ledger_spec(), reach.id)) == 1
    end

    test "a path revoked earlier is reopened on its own stream", ctx do
      {:ok, reach} = ReachGrants.grant_same_owner(ctx.scope, ctx.laptop.id, ctx.ssh, ctx.opts)
      {:ok, _revoked} = ReachGrants.revoke(ctx.scope, reach, "withdrawn")

      assert {:ok, reopened} =
               ReachGrants.grant_same_owner(ctx.scope, ctx.laptop.id, ctx.ssh, ctx.opts)

      assert reopened.id == reach.id
      assert reopened.status == :active
      assert reopened.basis == :same_owner
      assert_dense_seq(ReachGrantEvent.ledger_spec(), reach.id)
    end

    test "the owner is the caller's to name", ctx do
      assert_raise KeyError, fn ->
        ReachGrants.grant_same_owner(ctx.scope, ctx.laptop.id, ctx.ssh, [])
      end
    end
  end

  test "a decision with a row to point at has to point at it", ctx do
    for basis <- [:db_grant, :preview_share, :org_egress_selection] do
      assert {:error, %Ecto.Changeset{} = changeset} =
               grant(ctx.scope, ctx.laptop, ctx.service, %{basis: basis, basis_ref: nil})

      assert "can't be blank" in errors_on(changeset).basis_ref
    end

    # The platform's own default names no decision, so it may not carry a
    # pointer to one. The door refuses the basis outright, so this is the
    # changeset's own rule.
    changeset =
      ReachGrant.changeset(%ReachGrant{}, %{
        grantee_node_id: ctx.laptop.id,
        service_id: ctx.service.id,
        organization_id: ctx.scope.network_id,
        status: :active,
        basis: :platform_default,
        basis_ref: ctx.service.id,
        expires_at: nil
      })

    assert "must be blank" in errors_on(changeset).basis_ref

    # `explicit` is a human saying so, with nothing to point at.
    assert {:ok, reach} =
             grant(ctx.scope, ctx.laptop, ctx.service, %{basis: :explicit, basis_ref: nil})

    assert reach.basis_ref == nil
  end

  test "an expiry is UTC, and the writer is where that is settled", ctx do
    elsewhere = DateTime.shift_zone!(@expires_at, "Europe/London")

    # Not a two-tuple: a caller handing the writer a wall clock from somewhere
    # else has a bug, and the payload is written as an ISO-8601 string that the
    # reducer parses back as UTC. Matching only `Etc/UTC` is what keeps the
    # stream's timestamps comparable with the row's.
    assert_raise FunctionClauseError, fn ->
      grant(ctx.scope, ctx.laptop, ctx.service, %{expires_at: elsewhere})
    end
  end

  test "a path needs a grantee with an address in the path's organization", ctx do
    {far_scope, far} = foreign_service()

    # The path's organization is the service's. A grantee holding no grant
    # there has no address to render as `src`, so there is no path to render —
    # asked by a scope that may act in that organization, so it is the grantee
    # being refused and not the caller.
    assert grant(far_scope, ctx.laptop, far) == {:error, :grantee_not_in_organization}
  end

  test "a scope may not open a path in a tenant it is not bound to", ctx do
    {_far_scope, far} = foreign_service()

    # The tenant a path lands in is the SERVICE's, so a caller naming a service
    # from another organization would write into a stream its own organization
    # never folds. `Overlay.grant_reach/2` reads the service and authorises
    # against *its* organization, so the door answers first and answers as
    # every other cross-tenant reach here is answered.
    assert grant(ctx.scope, ctx.laptop, far) == {:error, :tenant_mismatch}

    # And the writer says it again on its own, because it is also reachable
    # from the cascades: a writer that trusts its caller's tenancy has none.
    assert ReachGrants.grant(ctx.scope, %{
             grantee_node_id: ctx.laptop.id,
             service_id: far.id,
             basis: :db_grant,
             basis_ref: far.id,
             expires_at: @expires_at
           }) == {:error, :service_not_in_organization}
  end

  test "the cross-tenant refusal is a changeset when it reaches the column", ctx do
    {_far_scope, far} = foreign_service()

    # The writer's pre-check above is the legible message; this is the same
    # refusal reached through the changeset, which is the path a rebuild takes.
    assert {:error, %Ecto.Changeset{} = changeset} =
             %ReachGrant{}
             |> ReachGrant.changeset(%{
               grantee_node_id: ctx.laptop.id,
               service_id: far.id,
               organization_id: far.organization_id,
               status: :active,
               basis: :explicit,
               expires_at: @expires_at
             })
             |> Repo.insert()

    assert "the grantee holds no grant in this organization" in errors_on(changeset).grantee_node_id
  end

  test "the composite foreign key is the database's, not the changeset's", ctx do
    {_far_scope, far} = foreign_service()

    assert_raise Ecto.ConstraintError, ~r/reach_grants_grantee_node_grants_fkey/, fn ->
      Repo.insert!(%ReachGrant{
        grantee_node_id: ctx.laptop.id,
        service_id: far.id,
        organization_id: far.organization_id,
        status: :active,
        basis: :explicit,
        expires_at: @expires_at
      })
    end
  end

  test "the cross-tenant refusal reaches the SERVICE end too", ctx do
    # The laptop holds an address in two organizations; `ctx.service` is
    # declared in one of them. A row naming the other passes the grantee's
    # composite key — the laptop really does hold a grant there — and is caught
    # by the service's, which is the whole point of the second key: this row's
    # `organization_id` is a COPY of the service's, and a copy that has drifted
    # is a path S2's renderer would draw in the wrong /64.
    elsewhere = bound_to(ctx.scope, organization_fixture())
    {:ok, _grant} = Overlay.grant_address(elsewhere, ctx.laptop, network_of(elsewhere))

    assert {:error, %Ecto.Changeset{} = changeset} =
             %ReachGrant{}
             |> ReachGrant.changeset(%{
               grantee_node_id: ctx.laptop.id,
               service_id: ctx.service.id,
               organization_id: elsewhere.network_id,
               status: :active,
               basis: :explicit,
               expires_at: @expires_at
             })
             |> Repo.insert()

    assert "the service does not live in this organization" in errors_on(changeset).service_id

    assert_raise Ecto.ConstraintError, ~r/reach_grants_service_org_fkey/, fn ->
      Repo.insert!(%ReachGrant{
        grantee_node_id: ctx.laptop.id,
        service_id: ctx.service.id,
        organization_id: elsewhere.network_id,
        status: :active,
        basis: :explicit,
        expires_at: @expires_at
      })
    end
  end

  test "a removed service takes no new paths", ctx do
    # `declared` is enough: S2's renderer is what holds a path back until the
    # service is approved, and a path may be opened while approval is pending.
    assert ctx.service.status == :declared
    assert {:ok, _reach} = grant(ctx.scope, ctx.laptop, ctx.service)

    {:ok, removed} = Overlay.remove_service(ctx.scope, ctx.service, "the node stopped listening")

    other = granted_node(ctx.scope, "other", %{user_id: ctx.scope.id})

    assert grant(ctx.scope, other, removed) == {:error, :service_removed}
  end

  test "revocation is synchronous: the revoking transaction sees the grant already dead", ctx do
    {:ok, reach} = grant(ctx.scope, ctx.laptop, ctx.service)

    # Design §8 invariant 4: upstream revocation withdraws the grant IN THE
    # SAME TRANSACTION. This is the seam every later slice writes against — a
    # db grant, an egress selection or a preview share revoking its own reach
    # grant before it commits, so no window exists in which the renderer could
    # read a path its reason has already gone.
    Repo.transact(fn ->
      {:ok, _reach} = ReachGrants.revoke(ctx.scope, reach, "upstream withdrawn")
      assert Repo.get!(ReachGrant, reach.id).status == :revoked
      {:ok, :checked}
    end)
  end

  test "a lapse and a withdrawal are different answers", ctx do
    {:ok, revoked} = grant(ctx.scope, ctx.laptop, ctx.service)
    {:ok, revoked} = ReachGrants.revoke(ctx.scope, revoked, "the db grant was withdrawn")

    other = granted_node(ctx.scope, "other", %{user_id: ctx.scope.id})
    {:ok, expired} = grant(ctx.scope, other, ctx.service)
    {:ok, expired} = ReachGrants.expire(ctx.scope, expired, "past its hour")

    assert revoked.status == :revoked
    assert expired.status == :expired
  end

  test "the renderer is handed live paths only", ctx do
    {:ok, live} = grant(ctx.scope, ctx.laptop, ctx.service)

    revoked_node = granted_node(ctx.scope, "gone", %{user_id: ctx.scope.id})
    {:ok, gone} = grant(ctx.scope, revoked_node, ctx.service)
    {:ok, _gone} = ReachGrants.revoke(ctx.scope, gone, "withdrawn")

    assert Enum.map(ReachGrants.active_for_org(ctx.scope.network_id), & &1.id) == [live.id]

    # A grant nothing has swept yet is still `:active` on the row, and it is
    # still not a path: the clock is the second guard, and the sweeper that
    # appends `expired` is a later slice's.
    past = DateTime.add(@expires_at, 2, :hour)

    assert ReachGrants.active_for_org(ctx.scope.network_id, past) == []
  end

  test "an organization only sees its own paths", ctx do
    {:ok, _reach} = grant(ctx.scope, ctx.laptop, ctx.service)

    assert ReachGrants.active_for_org(organization_fixture().id) == []
  end

  test "the projection matches the replayed stream", ctx do
    {:ok, reach} = grant(ctx.scope, ctx.laptop, ctx.service, %{basis_ref: ctx.service.id})
    {:ok, _reach} = ReachGrants.revoke(ctx.scope, reach, "upstream withdrawn")

    replayed =
      Ledger.replay(ReachGrantEvent.ledger_spec(), reach.id,
        organization_id: ctx.scope.network_id
      )

    row = Repo.get!(ReachGrant, reach.id)

    assert_parity(replayed, row, [
      :status,
      :grantee_node_id,
      :service_id,
      :organization_id,
      :basis,
      :basis_ref,
      :expires_at
    ])

    # `nil == nil` is not parity. Every field above carries a value the stream
    # had to put there.
    assert row.status == :revoked
    assert row.basis == :db_grant
    assert row.basis_ref == ctx.service.id
    assert row.expires_at == @expires_at
  end

  test "reach_grant_events' FK to reach_grants is deferred, and still enforced", ctx do
    {:ok, reach} = grant(ctx.scope, ctx.laptop, ctx.service)

    # Deferred means an event for a grant that does not exist is accepted by
    # the INSERT — that is what lets `granted` precede the row its own
    # projection writes. `SET CONSTRAINTS ALL IMMEDIATE` is the commit's check,
    # brought forward to where a test can see it.
    Repo.insert!(%ReachGrantEvent{
      reach_grant_id: UUIDv7.generate(),
      organization_id: ctx.scope.network_id,
      seq: 1,
      org_seq: 1000,
      kind: "granted",
      payload: %{},
      occurred_at: DateTime.utc_now()
    })

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation} = detail}} =
             Repo.query("SET CONSTRAINTS ALL IMMEDIATE")

    assert detail.constraint == "reach_grant_events_reach_grant_id_fkey"

    # The real grant's own stream is untouched by the probe above.
    assert_dense_seq(ReachGrantEvent.ledger_spec(), reach.id)
  end

  test "reach_grant_events refuse UPDATE and DELETE", ctx do
    {:ok, reach} = grant(ctx.scope, ctx.laptop, ctx.service)

    [event | _rest] = Ledger.stream(ReachGrantEvent.ledger_spec(), reach.id)

    assert_append_only(ReachGrantEvent, event.id)
  end
end
