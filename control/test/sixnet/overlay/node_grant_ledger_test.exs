defmodule Sixnet.Overlay.NodeGrantLedgerTest do
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.Ledger.ParityCase
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Network
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Prefix

  register_parity!(:overlay_node_grants)

  setup do
    scope = workos_user_org_scope_fixture()
    %{scope: scope}
  end

  # `nodes.head_node_id` is UNIQUE across the whole installation, and the
  # sandbox is one database shared by every async test — so a literal
  # `"hn-1"` is shared state between tests, and the second one to insert it
  # waits on the first one's uncommitted row. That wait is half of a deadlock:
  # the other half is `overlay:prefix`, one installation-wide advisory lock
  # that a sandboxed test holds until it ends. Suffixing makes the collision
  # impossible rather than unlikely; the caller's label survives so a failure
  # still names which node it was.
  defp node(scope, name, head_node_id) do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: name,
        user_id: scope.id,
        head_node_id: "#{head_node_id}-#{System.unique_integer([:positive])}"
      })

    node
  end

  test "host indices are allocated sequentially from 1 within an organization", %{scope: scope} do
    {:ok, first} = Overlay.grant_address(scope, node(scope, "n1", "hn-1"), network_of(scope))
    {:ok, second} = Overlay.grant_address(scope, node(scope, "n2", "hn-2"), network_of(scope))

    assert first.host_index == 1
    assert second.host_index == 2
    assert first.status == :active
    assert first.organization_id == scope.network_id
    assert_dense_seq(NodeGrantEvent.ledger_spec(), first.id)
  end

  test "a deactivated grant keeps its slot and the next allocation walks past it", %{scope: scope} do
    {:ok, first} = Overlay.grant_address(scope, node(scope, "n1", "hn-1"), network_of(scope))
    {:ok, _second} = Overlay.grant_address(scope, node(scope, "n2", "hn-2"), network_of(scope))

    {:ok, first} = Overlay.deactivate_address(scope, first, "left the org")

    assert first.status == :inactive
    assert first.host_index == 1

    # Slot 1 is spent forever, even though nothing holds it: an address must
    # never name two nodes in any log or packet filter (design §2).
    {:ok, third} = Overlay.grant_address(scope, node(scope, "n3", "hn-3"), network_of(scope))

    assert third.host_index == 3
  end

  test "a slot outlives the node that took it", %{scope: scope} do
    {:ok, _first} = Overlay.grant_address(scope, node(scope, "n1", "hn-1"), network_of(scope))
    second_node = node(scope, "n2", "hn-2")
    {:ok, _second} = Overlay.grant_address(scope, second_node, network_of(scope))

    # A node really is deleted — `Sixnet.Dev.JourneySandbox` and the E2E
    # cleanup do it — and `node_grants` cascades away with it. The high-water
    # mark is read from `node_grant_slots` precisely so that a departed node
    # cannot hand its address to the next arrival.
    Repo.delete!(Repo.get!(Node, second_node.id))

    assert [slot] = Repo.all(from slot in Slot, where: slot.host_index == 2)
    assert slot.node_id == nil
    assert slot.organization_id == scope.network_id

    {:ok, third} = Overlay.grant_address(scope, node(scope, "n3", "hn-3"), network_of(scope))

    assert third.host_index == 3
  end

  test "the 32-bit host space runs out rather than wrapping", %{scope: scope} do
    # The last slot in the org's `/64`, spent by nobody. The next grant has
    # nowhere to go, and says so instead of colliding with it.
    Repo.insert!(%Slot{
      organization_id: scope.network_id,
      host_index: Prefix.max_host_index(),
      inserted_at: DateTime.utc_now()
    })

    assert Overlay.grant_address(scope, node(scope, "n1", "hn-1"), network_of(scope)) ==
             {:error, :host_space_exhausted}
  end

  test "a grant allocates the organization's prefix before it takes the ledger's lock",
       %{scope: scope} do
    Repo.update_all(
      from(organization in Network, where: organization.id == ^scope.network_id),
      set: [overlay_prefix: nil]
    )

    organization = Repo.get!(Network, scope.network_id)
    node = node(scope, "n1", "hn-1")

    captured =
      capture_locks(fn -> {:ok, _grant} = Overlay.grant_address(scope, node, organization) end)

    assert Repo.get!(Network, organization.id).overlay_prefix

    # `overlay:prefix` is ONE lock for the whole installation; the grant
    # ledger's is one per organization. Taking the global one inside the per-org
    # one is a lock order, and a second caller ordering them the other way round
    # is a deadlock. It is taken first, outside, always.
    prefix_lock = Enum.find_index(captured, &(&1 == "overlay:prefix"))
    ledger_lock = Enum.find_index(captured, &String.starts_with?(&1, "node_grant_events"))

    assert prefix_lock, "the prefix lock was never taken: #{inspect(captured)}"
    assert ledger_lock, "the grant ledger's lock was never taken: #{inspect(captured)}"

    assert prefix_lock < ledger_lock,
           "the global prefix lock was taken inside the grant ledger's own lock: " <>
             inspect(captured)
  end

  test "address/1 reads, and refuses an organization with no prefix", %{scope: scope} do
    {:ok, grant} = Overlay.grant_address(scope, node(scope, "n1", "hn-1"), network_of(scope))

    Repo.update_all(
      from(organization in Network, where: organization.id == ^scope.network_id),
      set: [overlay_prefix: nil]
    )

    # Rendering an address allocates nothing: a read that writes is a read that
    # needs a lock, and this one is on S3's ingress path.
    assert Grants.address(grant) == {:error, :organization_has_no_prefix}
    assert Repo.get!(Network, scope.network_id).overlay_prefix == nil
  end

  test "each organization allocates its own host indices from 1", %{scope: scope} do
    elsewhere = bound_to(scope, organization_fixture())

    {:ok, here} = Overlay.grant_address(scope, node(scope, "n1", "hn-1"), network_of(scope))

    {:ok, there} =
      Overlay.grant_address(elsewhere, node(scope, "n2", "hn-2"), network_of(elsewhere))

    assert here.host_index == 1
    assert there.host_index == 1
  end

  test "the address is the organization's /64 plus the host index", %{scope: scope} do
    {:ok, prefix} = Overlay.prefix(network_of(scope))
    {:ok, grant} = Overlay.grant_address(scope, node(scope, "n1", "hn-1"), network_of(scope))

    assert {:ok, address} = Grants.address(grant)
    assert address == Prefix.address(prefix, grant.host_index)
    assert %Postgrex.INET{netmask: 128} = address

    # The host index is a 32-bit slot in the interface id's low two hextets
    # and nothing else moves: the organization's half of the address is the
    # prefix, untouched.
    %Postgrex.INET{address: {a, b, c, d, e, f, g, h}} = address
    %Postgrex.INET{address: {pa, pb, pc, pd, 0, 0, 0, 0}} = prefix

    assert {a, b, c, d} == {pa, pb, pc, pd}
    assert {e, f} == {0, 0}
    assert g * 0x10000 + h == grant.host_index
  end

  test "one node holds at most one grant in one organization", %{scope: scope} do
    node = node(scope, "n1", "hn-1")

    {:ok, _grant} = Overlay.grant_address(scope, node, network_of(scope))

    assert {:error, %Ecto.Changeset{} = changeset} =
             Overlay.grant_address(scope, node, network_of(scope))

    assert "has already been taken" in errors_on(changeset).node_id
  end

  test "a dns label with a trailing newline is refused" do
    attrs = %{
      node_id: UUIDv7.generate(),
      organization_id: UUIDv7.generate(),
      host_index: 1,
      status: :active
    }

    assert NodeGrant.changeset(%NodeGrant{}, Map.put(attrs, :dns_label, "harbor")).valid?

    changeset = NodeGrant.changeset(%NodeGrant{}, Map.put(attrs, :dns_label, "harbor\n"))
    assert "has invalid format" in errors_on(changeset).dns_label
  end

  test "two nodes cannot hold the same dns label in one organization", %{scope: scope} do
    {:ok, grant} = Overlay.grant_address(scope, node(scope, "laptop", "hn-1"), network_of(scope))

    assert grant.dns_label == "laptop"

    other = node(scope, "laptop", "hn-2")

    # Minted labels never collide — the second `laptop` is `laptop-2` — so the
    # index is probed directly, the way a second writer would hit it.
    assert_raise Ecto.ConstraintError, ~r/node_grants_organization_id_dns_label_index/, fn ->
      Repo.insert!(%NodeGrant{
        node_id: other.id,
        organization_id: scope.network_id,
        host_index: 99,
        dns_label: "laptop",
        status: :active
      })
    end
  end

  test "a second node of the same name gets a label of its own", %{scope: scope} do
    {:ok, first} = Overlay.grant_address(scope, node(scope, "laptop", "hn-1"), network_of(scope))

    {:ok, second} =
      Overlay.grant_address(scope, node(scope, "laptop", "hn-2"), network_of(scope))

    assert first.dns_label == "laptop"
    assert second.dns_label == "laptop-2"
  end

  test "the projection matches the replayed stream", %{scope: scope} do
    {:ok, grant} = Overlay.grant_address(scope, node(scope, "laptop", "hn-1"), network_of(scope))
    {:ok, _grant} = Overlay.deactivate_address(scope, grant, "left the org")

    replayed = Ledger.replay(NodeGrantEvent.ledger_spec(), grant.id)
    row = Repo.get!(NodeGrant, grant.id)

    assert_parity(replayed, row, [:status, :node_id, :organization_id, :host_index, :dns_label])

    # `nil == nil` is not parity. Every field above carries a value the stream
    # had to put there.
    assert row.status == :inactive
    assert row.host_index == 1
    assert row.dns_label == "laptop"
  end

  test "a reactivated grant's projection matches the replayed stream", %{scope: scope} do
    laptop = node(scope, "laptop", "hn-1")
    {:ok, grant} = Grants.ensure(scope, laptop, network_of(scope))
    {:ok, _grant} = Grants.deactivate(scope, grant, "membership ended")
    {:ok, _grant} = Grants.ensure(scope, laptop, network_of(scope))

    replayed = Ledger.replay(NodeGrantEvent.ledger_spec(), grant.id)
    row = Repo.get!(NodeGrant, grant.id)

    assert_parity(replayed, row, [:status, :node_id, :organization_id, :host_index, :dns_label])

    assert row.status == :active
    assert row.host_index == grant.host_index
    assert row.dns_label == "laptop"
    assert_dense_seq(NodeGrantEvent.ledger_spec(), grant.id)
  end

  test "node_grant_events' FK to node_grants is deferred, and the database still enforces it",
       %{scope: scope} do
    {:ok, grant} = Overlay.grant_address(scope, node(scope, "n1", "hn-1"), network_of(scope))

    # Deferred means an event for a grant that does not exist is accepted by
    # the INSERT — that is what lets `granted` precede the row its own
    # projection writes. `SET CONSTRAINTS ALL IMMEDIATE` is the commit's check,
    # brought forward to where a test can see it.
    Repo.insert!(%NodeGrantEvent{
      node_grant_id: UUIDv7.generate(),
      organization_id: scope.network_id,
      seq: 1,
      org_seq: 1000,
      kind: "granted",
      payload: %{},
      occurred_at: DateTime.utc_now()
    })

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation} = detail}} =
             Repo.query("SET CONSTRAINTS ALL IMMEDIATE")

    assert detail.constraint == "node_grant_events_node_grant_id_fkey"

    # The real grant's own stream is untouched by the probe above.
    assert_dense_seq(NodeGrantEvent.ledger_spec(), grant.id)
  end

  test "the node ledger finds its subjects through the grants", %{scope: scope} do
    elsewhere = bound_to(scope, organization_fixture())
    other = network_of(elsewhere)

    here = node(scope, "n1", "hn-1")
    also_here = node(scope, "n2", "hn-2")
    there = node(scope, "n3", "hn-3")

    {:ok, _grant} = Overlay.grant_address(scope, here, network_of(scope))
    {:ok, _grant} = Overlay.grant_address(scope, also_here, network_of(scope))
    {:ok, _grant} = Overlay.grant_address(elsewhere, there, other)

    assert Enum.sort(NodeEvent.subjects(Repo, scope.network_id)) ==
             Enum.sort([here.id, also_here.id])

    assert NodeEvent.subjects(Repo, other.id) == [there.id]
  end

  test "node_grant_events refuse UPDATE and DELETE", %{scope: scope} do
    {:ok, grant} = Overlay.grant_address(scope, node(scope, "n1", "hn-1"), network_of(scope))

    [event | _rest] = Ledger.stream(NodeGrantEvent.ledger_spec(), grant.id)

    assert_append_only(NodeGrantEvent, event.id)
  end

  # The advisory lock keys `fun` takes, in the order it takes them. The key is
  # the query's only parameter, so the order of these is the lock order.
  defp capture_locks(fun) do
    test_pid = self()
    handler_id = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler_id,
      [:sixnet, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid and String.contains?(metadata.query, "advisory_xact_lock") do
          send(test_pid, {:lock_key, List.first(metadata.params)})
        end
      end,
      nil
    )

    fun.()
    :telemetry.detach(handler_id)

    drain_locks([])
  end

  defp drain_locks(acc) do
    receive do
      {:lock_key, key} -> drain_locks([key | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
