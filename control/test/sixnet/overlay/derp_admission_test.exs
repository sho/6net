defmodule Sixnet.Overlay.DerpAdmissionTest do
  # Configures the runner list in the application env, so not async.
  use Sixnet.DataCase, async: false

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay
  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.DerpAdmission
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.Nodes

  setup do
    stub_head!()
    previous = Application.get_env(:sixnet, ComputerRunners)
    on_exit(fn -> Application.put_env(:sixnet, ComputerRunners, previous) end)
    Application.put_env(:sixnet, ComputerRunners, runners: "", retired: "")

    %{scope: overlay_scope_fixture()}
  end

  defp key_bytes, do: :crypto.strong_rand_bytes(32)
  defp text(bytes), do: "nodekey:" <> Base.encode16(bytes, case: :lower)

  defp enrolled(scope, owner) do
    bytes = key_bytes()

    {:ok, node} =
      Overlay.enroll_node(
        scope,
        Map.merge(
          %{
            name: "n-#{System.unique_integer([:positive])}",
            head_node_id: "hn-#{System.unique_integer([:positive])}",
            node_key: text(bytes)
          },
          owner
        )
      )

    {node, bytes}
  end

  defp now, do: DateTime.utc_now()

  describe "a lease (P2)" do
    test "carries the node, its owner, and the key interval's active_from as revision",
         %{scope: scope} do
      machine = machine_fixture(%{organization: network_of(scope)})
      {node, bytes} = enrolled(scope, %{machine_id: machine.id})
      at = now()

      assert {:lease, lease} = DerpAdmission.authorize(bytes, 900, at)

      interval = Repo.get_by!(NodeKey, node_key: text(bytes))

      assert lease == %{
               node_key: bytes,
               node_id: node.id,
               organization: scope.network_id,
               owner_kind: "machine",
               deployment: Application.fetch_env!(:sixnet, :deploy_destination),
               region_id: 900,
               policy_revision: DateTime.to_unix(interval.active_from, :microsecond),
               quota_revision: 1,
               issued_at: at,
               expires_at: DateTime.add(at, 600_000, :millisecond),
               node_connection_limit: 8,
               organization_connection_limit: 1_024,
               node_bytes_per_second: 0,
               node_byte_burst: 0,
               organization_bytes_per_second: 0,
               organization_byte_burst: 0
             }
    end

    # The region is the asking relay's, and nothing else about the lease
    # depends on it: not the map nodes are given, which names 900 alone.
    test "is for whichever region the asking relay serves", %{scope: scope} do
      {_node, bytes} = enrolled(scope, %{user_id: scope.id})
      at = now()

      assert {:lease, %{region_id: 900} = first} = DerpAdmission.authorize(bytes, 900, at)
      assert {:lease, %{region_id: 901} = second} = DerpAdmission.authorize(bytes, 901, at)
      assert Map.delete(first, :region_id) == Map.delete(second, :region_id)
    end

    # A lease carries the region in 32 bits and a node addresses it in 16, so
    # one outside that is never signed.
    test "is never signed for a region a node cannot address", %{scope: scope} do
      {_node, bytes} = enrolled(scope, %{user_id: scope.id})

      for region <- [0, 65_536, 66_436, 4_294_968_197] do
        assert_raise FunctionClauseError, fn -> DerpAdmission.authorize(bytes, region, now()) end
      end

      assert {:lease, %{region_id: 65_535}} = DerpAdmission.authorize(bytes, 65_535, now())
    end
  end

  describe "a key nobody holds (P3)" do
    test "is unknown, never a revocation" do
      assert DerpAdmission.authorize(key_bytes(), 900, now()) == {:error, :unknown_node}
    end
  end

  describe "a closed key" do
    test "gets its revocation, at or above every lease revision for it (P4)", %{scope: scope} do
      {node, old} = enrolled(scope, %{user_id: scope.id})
      {:lease, lease} = DerpAdmission.authorize(old, 900, now())
      new = key_bytes()

      {:ok, _node} = Nodes.rotate_key(scope, node, text(old), text(new))

      assert {:revocation, revocation} = DerpAdmission.authorize(old, 900, now())
      assert revocation.reason == "key_rotated"
      assert revocation.policy_revision >= lease.policy_revision
      assert {:lease, %{node_id: node_id}} = DerpAdmission.authorize(new, 900, now())
      assert node_id == node.id
    end

    test "every key of a revoked node gets a revocation (P5)", %{scope: scope} do
      {node, first} = enrolled(scope, %{user_id: scope.id})
      second = key_bytes()
      {:ok, node} = Nodes.rotate_key(scope, node, text(first), text(second))

      {:ok, _node} = Nodes.revoke(scope, node, "test")

      assert {:revocation, %{reason: "key_rotated"}} = DerpAdmission.authorize(first, 900, now())

      assert {:revocation, %{reason: "node_revoked"}} =
               DerpAdmission.authorize(second, 900, now())
    end
  end

  describe "owner kinds (P7, R1)" do
    test "the gateway's node, by its listener in the platform organization, is platform",
         %{scope: scope} do
      platform_scope = platform_scope(scope)
      machine = machine_fixture(%{organization: system_org_fixture()})
      {node, bytes} = enrolled(platform_scope, %{machine_id: machine.id})
      {:ok, _placed} = Overlay.place_gateway(platform_scope, node, network_of(platform_scope))

      assert {:lease, %{owner_kind: "platform", organization: organization}} =
               DerpAdmission.authorize(bytes, 900, now())

      assert organization == Network.platform_id()
    end

    test "a configured runner's host node is platform", %{scope: scope} do
      machine = machine_fixture(%{organization: system_org_fixture()})
      {node, bytes} = enrolled(platform_scope(scope), %{machine_id: machine.id})

      Application.put_env(:sixnet, ComputerRunners,
        runners: Jason.encode!([%{id: "ryzen", node_id: node.id}]),
        retired: ""
      )

      assert {:lease, %{owner_kind: "platform"}} = DerpAdmission.authorize(bytes, 900, now())
    end

    test "any other machine of the platform organization is machine", %{scope: scope} do
      machine = machine_fixture(%{organization: system_org_fixture()})
      {_node, bytes} = enrolled(platform_scope(scope), %{machine_id: machine.id})

      assert {:lease, %{owner_kind: "machine", organization: organization}} =
               DerpAdmission.authorize(bytes, 900, now())

      assert organization == Network.platform_id()
    end

    test "a person's node is user, in no one organization", %{scope: scope} do
      {_node, bytes} = enrolled(scope, %{user_id: scope.id})

      assert {:lease, %{owner_kind: "user", organization: organization}} =
               DerpAdmission.authorize(bytes, 900, now())

      assert organization == "user:" <> scope.id
    end

    test "a case runtime's node is runtime, in its run's organization", %{scope: scope} do
      run = case_runtime_fixture(scope)
      {_node, bytes} = enrolled(scope, %{case_runtime_id: run.id})

      assert {:lease, %{owner_kind: "runtime", organization: organization}} =
               DerpAdmission.authorize(bytes, 900, now())

      assert organization == scope.network_id
    end
  end

  describe "a fresh registration (P13)" do
    test "is admitted the moment head's register callback commits, before its grant",
         %{scope: scope} do
      bytes = key_bytes()
      enrollment = enrollment_fixture(scope, state: :issued)

      {:ok, node} =
        Overlay.enroll_node(scope, %{
          name: "n-#{System.unique_integer([:positive])}",
          head_node_id: "hn-#{System.unique_integer([:positive])}",
          user_id: scope.id,
          node_key: text(bytes)
        })

      {:ok, _registered} =
        Overlay.register_enrollment(scope, enrollment, %{
          node_id: node.id,
          node_key: text(bytes),
          machine_key: "mkey:#{System.unique_integer([:positive])}",
          head_node_id: node.head_node_id
        })

      assert Repo.all(from(grant in NodeGrant, where: grant.node_id == ^node.id)) == []
      assert {:lease, %{node_id: node_id}} = DerpAdmission.authorize(bytes, 900, now())
      assert node_id == node.id
    end
  end
end
