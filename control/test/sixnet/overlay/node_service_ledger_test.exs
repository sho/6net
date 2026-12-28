defmodule Sixnet.Overlay.NodeServiceLedgerTest do
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.Ledger.ParityCase
  import Sixnet.OverlayFixtures

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent

  register_parity!(:overlay_node_services)

  setup do
    stub_head!()

    scope = workos_user_org_scope_fixture()
    %{scope: scope}
  end

  defp agent_run(scope) do
    Sixnet.OverlayFixtures.case_runtime_fixture(scope)
  end

  # A node that holds a grant in the scope's organization — which is what makes
  # a service on it declarable at all.
  defp granted_node(scope, name, head_node_id, owner) do
    {:ok, node} =
      Overlay.enroll_node(
        scope,
        Map.merge(%{name: name, head_node_id: head_node_id}, owner)
      )

    {:ok, _grant} = Overlay.grant_address(scope, node, network_of(scope))

    node
  end

  defp machine_node(scope, name \\ "server", head_node_id \\ "hn-m") do
    machine = machine_fixture(%{organization: network_of(scope)})
    granted_node(scope, name, head_node_id, %{machine_id: machine.id})
  end

  defp case_node(scope, name \\ "sandbox", head_node_id \\ "hn-c") do
    granted_node(scope, name, head_node_id, %{case_runtime_id: agent_run(scope).id})
  end

  defp user_node(scope, name \\ "laptop", head_node_id \\ "hn-u") do
    granted_node(scope, name, head_node_id, %{user_id: scope.id})
  end

  defp declare(scope, node, attrs) do
    Overlay.declare_service(
      scope,
      node,
      Map.merge(%{organization_id: scope.network_id, port: 5432}, attrs)
    )
  end

  test "a service is declared on the node that holds the grant", %{scope: scope} do
    node = machine_node(scope)

    assert {:ok, service} =
             declare(scope, node, %{kind: :db, destination: "10.0.0.4:5432"})

    assert service.node_id == node.id
    assert service.organization_id == scope.network_id
    assert service.kind == :db
    assert service.port == 5432
    assert service.destination == "10.0.0.4:5432"
    assert service.status == :declared

    assert_dense_seq(NodeServiceEvent.ledger_spec(), service.id)
  end

  test "a declaration in an organization the node holds no grant in is refused", %{scope: scope} do
    node = machine_node(scope)
    elsewhere = organization_fixture()

    # The composite FK. A service exists in an organization only where its node
    # holds a grant there; without it a service could name a tenant the node
    # has no address in, which is a row the renderer cannot turn into a filter.
    assert {:error, %Ecto.Changeset{} = changeset} =
             declare(scope, node, %{
               organization_id: elsewhere.id,
               kind: :db,
               destination: "10.0.0.4:5432"
             })

    assert "the node holds no grant in this organization" in errors_on(changeset).node_id
    refute Repo.exists?(from service in NodeService, where: service.node_id == ^node.id)
  end

  test "the composite foreign key is the database's, not the changeset's", %{scope: scope} do
    node = machine_node(scope)
    elsewhere = organization_fixture()

    # The changeset above turns the refusal into a two-tuple; this is the
    # refusal itself, probed the way a second writer would hit it.
    assert_raise Ecto.ConstraintError, ~r/node_services_node_grants_fkey/, fn ->
      Repo.insert!(%NodeService{
        node_id: node.id,
        organization_id: elsewhere.id,
        kind: :db,
        port: 5432,
        status: :declared
      })
    end
  end

  test "one port on one node in one organization carries one service", %{scope: scope} do
    node = machine_node(scope)

    {:ok, _service} = declare(scope, node, %{kind: :db, destination: "10.0.0.4:5432"})

    assert {:error, %Ecto.Changeset{} = changeset} =
             declare(scope, node, %{kind: :egress, destination: nil})

    assert "has already been taken" in errors_on(changeset).node_id
  end

  test "the kinds are the nine, and no writer takes another", %{scope: scope} do
    assert NodeService.kinds() ==
             [:db, :preview, :egress, :api, :gateway, :ssh, :desk, :vmrunner, :site_runtime]

    node = machine_node(scope)

    # The writer's owner rule refuses a kind that is not one of them.
    assert {:error, :kind_not_allowed_for_owner} =
             declare(scope, node, %{kind: "ftp", destination: nil})

    assert {:error, :kind_not_allowed_for_owner} =
             declare(scope, node, %{kind: :ftp, destination: nil})

    # The column is what a rebuild goes through, and it keeps a word it has no
    # row for as that word: a service a later release wrote is rebuilt here,
    # not lost (`Sixnet.Overlay.Kinds`). An atom that is no kind is refused.
    attrs = %{node_id: node.id, organization_id: scope.network_id, port: 21, status: "declared"}

    assert %Ecto.Changeset{valid?: true, changes: %{kind: "ftp"}} =
             NodeService.changeset(%NodeService{}, Map.put(attrs, :kind, "ftp"))

    assert %Ecto.Changeset{valid?: true, changes: %{kind: :db}} =
             NodeService.changeset(%NodeService{}, Map.put(attrs, :kind, "db"))

    changeset = NodeService.changeset(%NodeService{}, Map.put(attrs, :kind, :ftp))
    assert "is invalid" in errors_on(changeset).kind
  end

  test "a port is a port", %{scope: scope} do
    node = machine_node(scope)

    for port <- [0, 65_536] do
      changeset =
        NodeService.changeset(%NodeService{}, %{
          node_id: node.id,
          organization_id: scope.network_id,
          kind: "db",
          port: port,
          status: "declared"
        })

      refute changeset.valid?
      assert Map.has_key?(errors_on(changeset), :port)
    end
  end

  test "the port range is the database's, not the changeset's", %{scope: scope} do
    node = machine_node(scope)

    # An out-of-range port is not a listener the node could ever have opened,
    # and the renderer would put it into a filter verbatim.
    assert_raise Ecto.ConstraintError, ~r/node_services_port_range/, fn ->
      Repo.insert!(%NodeService{
        node_id: node.id,
        organization_id: scope.network_id,
        kind: :db,
        port: 70_000,
        status: :declared
      })
    end
  end

  test "a case node declares previews and its own api, and nothing else", %{scope: scope} do
    node = case_node(scope)

    assert {:ok, preview} =
             declare(scope, node, %{kind: :preview, port: 3000, destination: "127.0.0.1:3000"})

    assert preview.kind == :preview

    assert {:ok, api} = declare(scope, node, %{kind: :api, port: 24081, destination: nil})
    assert api.kind == :api

    # `db` and `egress` are server-node kinds. The node runs INSIDE the sandbox
    # the agent controls, so this refusal is on the mothership where the agent
    # cannot reach it (design §10).
    assert declare(scope, node, %{kind: :db, port: 5432, destination: "10.0.0.4:5432"}) ==
             {:error, :kind_not_allowed_for_owner}

    assert declare(scope, node, %{kind: :egress, port: 1080, destination: nil}) ==
             {:error, :kind_not_allowed_for_owner}
  end

  test "a machine node declares databases, egress and its own api", %{scope: scope} do
    node = machine_node(scope)

    assert {:ok, _db} =
             declare(scope, node, %{kind: :db, port: 5432, destination: "10.0.0.4:5432"})

    assert {:ok, _egress} = declare(scope, node, %{kind: :egress, port: 1080, destination: nil})
    assert {:ok, _api} = declare(scope, node, %{kind: :api, port: 24081, destination: nil})

    # A preview belongs to a case runtime: it is a port the sandbox did not
    # itself open, shared for one build.
    assert declare(scope, node, %{kind: :preview, port: 3000, destination: "127.0.0.1:3000"}) ==
             {:error, :kind_not_allowed_for_owner}
  end

  test "a gateway belongs to the platform's own machine and nobody else's", %{scope: scope} do
    # The same shape the real gateway has, on a machine the customer owns. The
    # kind is what makes a listener the mothership, and the kind is refused at
    # declaration rather than quietly ignored later by the deriver.
    node = machine_node(scope)

    assert declare(scope, node, %{kind: :gateway, port: 443, destination: nil}) ==
             {:error, :gateway_not_platform_owned}

    refute Repo.exists?(from service in NodeService, where: service.node_id == ^node.id)
  end

  test "a laptop and a sandbox cannot declare a gateway at all", %{scope: scope} do
    for node <- [user_node(scope), case_node(scope)] do
      assert declare(scope, node, %{kind: :gateway, port: 443, destination: nil}) ==
               {:error, :kind_not_allowed_for_owner}
    end
  end

  test "ssh is a person's machine's or a server's, and a sandbox never declares it", %{
    scope: scope
  } do
    # A server's ssh is the Desk binding's to open
    # (`Services.declare_machine_service/3`); the door admits the kind for a
    # machine node and refuses it for a sandbox, which runs inside what the
    # agent controls.
    assert {:ok, ssh} =
             declare(scope, machine_node(scope), %{kind: :ssh, port: 22, destination: nil})

    assert ssh.kind == :ssh

    assert declare(scope, case_node(scope), %{kind: :ssh, port: 22, destination: nil}) ==
             {:error, :kind_not_allowed_for_owner}
  end

  test "a revoked node declares nothing", %{scope: scope} do
    node = machine_node(scope)

    {:ok, revoked} = Overlay.revoke_node(scope, node, network_of(scope), "the server was seized")
    assert revoked.status == :revoked

    assert declare(scope, node, %{kind: :db, destination: "10.0.0.4:5432"}) ==
             {:error, :node_not_active}
  end

  test "a user's node declares its own api and ssh, and nothing else", %{scope: scope} do
    node = user_node(scope)

    assert {:ok, _api} = declare(scope, node, %{kind: :api, port: 24081, destination: nil})
    assert {:ok, ssh} = declare(scope, node, %{kind: :ssh, port: 22, destination: nil})
    assert ssh.kind == :ssh

    assert declare(scope, node, %{kind: :db, port: 5432, destination: "10.0.0.4:5432"}) ==
             {:error, :kind_not_allowed_for_owner}

    assert declare(scope, node, %{kind: :preview, port: 3000, destination: "127.0.0.1:3000"}) ==
             {:error, :kind_not_allowed_for_owner}
  end

  test "a service is approved, then removed, and the row follows its stream", %{scope: scope} do
    node = machine_node(scope)

    {:ok, service} = declare(scope, node, %{kind: :db, destination: "10.0.0.4:5432"})

    assert {:ok, approved} = Overlay.approve_service(scope, service, "reviewed by the owner")
    assert approved.status == :approved

    assert {:ok, removed} = Overlay.remove_service(scope, approved, "the node stopped listening")
    assert removed.status == :removed
    assert removed.port == 5432
  end

  test "the projection matches the replayed stream", %{scope: scope} do
    node = machine_node(scope)

    {:ok, service} = declare(scope, node, %{kind: :db, destination: "10.0.0.4:5432"})
    {:ok, _service} = Overlay.approve_service(scope, service, "reviewed by the owner")

    replayed =
      Ledger.replay(NodeServiceEvent.ledger_spec(), service.id, organization_id: scope.network_id)

    row = Repo.get!(NodeService, service.id)

    assert_parity(replayed, row, [
      :status,
      :node_id,
      :organization_id,
      :kind,
      :port,
      :destination
    ])

    # `nil == nil` is not parity. Every field above carries a value the stream
    # had to put there.
    assert row.status == :approved
    assert row.kind == :db
    assert row.destination == "10.0.0.4:5432"
  end

  test "node_service_events' FK to node_services is deferred, and still enforced",
       %{scope: scope} do
    node = machine_node(scope)
    {:ok, service} = declare(scope, node, %{kind: :db, destination: "10.0.0.4:5432"})

    # Deferred means an event for a service that does not exist is accepted by
    # the INSERT — that is what lets `declared` precede the row its own
    # projection writes. `SET CONSTRAINTS ALL IMMEDIATE` is the commit's check,
    # brought forward to where a test can see it.
    Repo.insert!(%NodeServiceEvent{
      node_service_id: UUIDv7.generate(),
      organization_id: scope.network_id,
      seq: 1,
      org_seq: 1000,
      kind: "declared",
      payload: %{},
      occurred_at: DateTime.utc_now()
    })

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation} = detail}} =
             Repo.query("SET CONSTRAINTS ALL IMMEDIATE")

    assert detail.constraint == "node_service_events_node_service_id_fkey"

    # The real service's own stream is untouched by the probe above.
    assert_dense_seq(NodeServiceEvent.ledger_spec(), service.id)
  end

  test "node_service_events refuse UPDATE and DELETE", %{scope: scope} do
    node = machine_node(scope)
    {:ok, service} = declare(scope, node, %{kind: :db, destination: "10.0.0.4:5432"})

    [event | _rest] = Ledger.stream(NodeServiceEvent.ledger_spec(), service.id)

    assert_append_only(NodeServiceEvent, event.id)
  end
end
