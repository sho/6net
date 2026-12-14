defmodule Sixnet.Overlay.PresenceTest do
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Events

  setup do
    scope = workos_user_org_scope_fixture()

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    %{scope: scope, node: node}
  end

  test "a heartbeat writes one row and later heartbeats overwrite it", %{node: node} do
    {:ok, _presence} =
      Overlay.record_presence(node, %{
        version: "0.1.0",
        capver: 1,
        endpoint: "203.0.113.7:41641",
        relayed: false,
        addresses: ["fd06:6e7:0:1::a"]
      })

    {:ok, presence} =
      Overlay.record_presence(node, %{
        version: "0.1.0",
        capver: 1,
        endpoint: "203.0.113.7:51820",
        relayed: true,
        addresses: ["fd06:6e7:0:1::a"]
      })

    assert Repo.aggregate(NodePresence, :count) == 1
    assert presence.endpoint == "203.0.113.7:51820"
    assert presence.relayed == true
    refute is_nil(presence.last_seen_at)
  end

  test "network reports are typed, replaced in full and cleared by a legacy heartbeat", %{
    node: node
  } do
    attrs = %{
      "network_report_version" => 1,
      "home_derp" => "lhr",
      "network_reported_at" => "2000-01-01T00:00:00Z",
      "peer_paths" => [
        %{"address" => "fd06:6e7:0:2::4", "path" => "direct", "via" => "192.168.1.50:41641"}
      ],
      "local_addresses" => [
        %{"interface" => "en0", "address" => "192.168.1.42", "subnet" => "192.168.1.0/24"}
      ]
    }

    assert {:ok, first} = Overlay.record_presence(node, attrs)
    assert [%{path: :direct, via: "192.168.1.50:41641"}] = first.peer_paths
    assert first.network_reported_at == first.last_seen_at
    assert [%{interface: "en0"}] = first.local_addresses

    assert {:ok, second} =
             Overlay.record_presence(node, %{
               network_report_version: 1,
               peer_paths: [%{address: "fd06:6e7:0:2::4", path: "idle"}]
             })

    assert [%{path: :idle, via: nil}] = second.peer_paths
    assert second.local_addresses == []
    assert {:ok, legacy} = Overlay.record_presence(node, %{version: "old"})
    assert legacy.peer_paths == []
    assert legacy.local_addresses == []
    assert legacy.network_report_version == nil
    assert legacy.home_derp == nil
    assert legacy.network_reported_at == nil

    assert {:error, _} =
             Overlay.record_presence(node, %{
               network_report_version: 1,
               peer_paths: [%{address: "not-ip", path: "direct"}]
             })

    assert {:error, _} =
             Overlay.record_presence(node, %{
               network_report_version: 1,
               local_addresses: [%{interface: "en0", address: "192.168.1.42", subnet: "garbage"}]
             })
  end

  test "only private local addresses are kept; public and link-local ones are refused", %{
    node: node
  } do
    report = fn address, subnet ->
      Overlay.record_presence(node, %{
        network_report_version: 1,
        local_addresses: [%{interface: "en0", address: address, subnet: subnet}]
      })
    end

    for {address, subnet} <- [
          {"10.4.0.9", "10.4.0.0/16"},
          {"172.17.0.1", "172.17.0.0/16"},
          {"fd12:3456::42", "fd12:3456::/64"}
        ] do
      assert {:ok, %{local_addresses: [%{address: ^address}]}} = report.(address, subnet)
    end

    for {address, subnet} <- [
          {"2001:db8:1234::42", "2001:db8:1234::/64"},
          {"203.0.113.7", "203.0.113.0/24"},
          {"fe80::1234", "fe80::/64"},
          {"192.168.1.42", "0.0.0.0/0"}
        ] do
      assert {:error, %Ecto.Changeset{}} = report.(address, subnet)
    end
  end

  test "presence records the capver so a node below floor is visible", %{node: node} do
    {:ok, presence} = Overlay.record_presence(node, %{version: "0.0.9", capver: 0, addresses: []})

    assert presence.capver == 0
  end

  test "a heartbeat records the listeners the node says it is running", %{node: node} do
    {:ok, presence} =
      Overlay.record_presence(node, %{
        version: "0.1.0",
        capver: 1,
        addresses: [],
        services: [%{"kind" => "preview", "port" => 3000}]
      })

    assert presence.services == [%{"kind" => "preview", "port" => 3000}]

    # A report, not a declaration: what the node says it is listening on is
    # replaced wholesale by the next heartbeat, exactly like its endpoint.
    {:ok, presence} =
      Overlay.record_presence(node, %{version: "0.1.0", capver: 1, addresses: [], services: []})

    assert presence.services == []
  end

  test "a heartbeat does not disturb what the gateway probed", %{node: node} do
    {:ok, presence} = Overlay.record_presence(node, %{version: "0.1.0", capver: 1, addresses: []})

    # S4's probe is the only writer of these two: the mothership's own
    # measurement, not the node's claim about itself. Set here the way it will
    # set them, to prove a heartbeat's upsert leaves them alone.
    probed_at = ~U[2026-08-28 10:00:00.000000Z]

    {1, _} =
      Repo.update_all(NodePresence,
        set: [last_probe_at: probed_at, last_probe_ok: true]
      )

    {:ok, _presence} =
      Overlay.record_presence(node, %{
        version: "0.1.0",
        capver: 1,
        endpoint: "203.0.113.7:41641",
        addresses: []
      })

    reloaded = Repo.get!(NodePresence, presence.id)

    assert reloaded.last_probe_at == probed_at
    assert reloaded.last_probe_ok == true
    assert reloaded.endpoint == "203.0.113.7:41641"
  end

  test "presence is not a ledger: there is no node_presence_events table" do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT tablename FROM pg_tables WHERE tablename = 'node_presence_events'",
        []
      )

    assert rows == []
  end

  test "presence is not append-only: the row exists to be overwritten", %{node: node} do
    {:ok, presence} = Overlay.record_presence(node, %{version: "0.1.0", capver: 1, addresses: []})

    # No `gentility_append_only` trigger, deliberately. A measurement recorded
    # in an append-only stream is unreplayable and unbounded (design §3).
    assert {1, _} = Repo.update_all(NodePresence, set: [version: "0.1.1"])
    assert Repo.get!(NodePresence, presence.id).version == "0.1.1"

    assert {1, _} = Repo.delete_all(NodePresence)
  end

  test "a heartbeat arrives with string keys, as decoded JSON", %{node: node} do
    # What the node sends is a JSON body; nothing between the wire and here
    # atomises it, and a string-keyed map that silently wrote no columns is the
    # bug this pins.
    {:ok, presence} =
      Overlay.record_presence(node, %{
        "version" => "0.1.0",
        "capver" => 1,
        "endpoint" => "203.0.113.7:41641",
        "relayed" => false,
        "addresses" => ["fd06:6e7:0:1::a"],
        "services" => [%{"kind" => "preview", "port" => 3000}]
      })

    assert presence.node_id == node.id
    assert presence.version == "0.1.0"
    assert presence.capver == 1
    assert presence.endpoint == "203.0.113.7:41641"
    assert presence.relayed == false
    assert presence.addresses == ["fd06:6e7:0:1::a"]
    assert presence.services == [%{"kind" => "preview", "port" => 3000}]
    refute is_nil(presence.last_seen_at)
  end

  test "the node cannot name whose presence this is, or when it was seen", %{
    scope: scope,
    node: node
  } do
    {:ok, other} =
      Overlay.enroll_node(scope, %{
        name: "n2",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    long_ago = ~U[2020-01-01 00:00:00.000000Z]

    {:ok, presence} =
      Overlay.record_presence(node, %{
        "node_id" => other.id,
        "last_seen_at" => long_ago,
        "version" => "0.1.0",
        "addresses" => []
      })

    # Both are the server's: the row belongs to the node that presented the
    # credential, and a clock the thing being measured controls is not a
    # measurement.
    assert presence.node_id == node.id
    assert DateTime.compare(presence.last_seen_at, long_ago) == :gt
  end

  describe "the Network page's hint" do
    setup do
      stub_head!()
      scope = overlay_scope_fixture()
      {node, _grant} = user_node_fixture(scope, name: "laptop")
      :ok = Sixnet.Events.subscribe(scope.network_id)

      %{node: node}
    end

    test "a heartbeat that changes something announces node_presence; an unchanged one does not",
         %{node: node} do
      beat = %{
        version: "0.1.0",
        capver: 1,
        endpoint: "203.0.113.7:41641",
        relayed: false,
        addresses: ["fd06:6e7:0:1::a"]
      }

      {:ok, _presence} = Overlay.record_presence(node, beat)
      assert_receive {:resource_changed, %Sixnet.Events{table: "node_presence", id: id}}
      assert id == node.id

      {:ok, _presence} = Overlay.record_presence(node, beat)
      refute_receive {:resource_changed, %Sixnet.Events{table: "node_presence"}}, 200

      {:ok, _presence} = Overlay.record_presence(node, %{beat | endpoint: "203.0.113.7:51820"})
      assert_receive {:resource_changed, %Sixnet.Events{table: "node_presence"}}
    end

    test "a node back from silence announces node_presence, though nothing else changed",
         %{node: node} do
      beat = %{version: "0.1.0", endpoint: "203.0.113.7:41641"}

      {:ok, _presence} = Overlay.record_presence(node, beat)
      assert_receive {:resource_changed, %Sixnet.Events{table: "node_presence"}}

      # Its last beat was longer ago than the page's 120 s staleness.
      silent_since = DateTime.add(DateTime.utc_now(), -121, :second)

      {1, _rows} =
        Repo.update_all(
          from(presence in NodePresence, where: presence.node_id == ^node.id),
          set: [last_seen_at: silent_since]
        )

      {:ok, _presence} = Overlay.record_presence(node, beat)
      assert_receive {:resource_changed, %Sixnet.Events{table: "node_presence", id: id}}
      assert id == node.id
    end

    test "a path that changes is a change", %{node: node} do
      beat = fn path ->
        %{
          network_report_version: 1,
          peer_paths: [%{address: "fd06:6e7:0:2::4", path: path}]
        }
      end

      {:ok, _presence} = Overlay.record_presence(node, beat.("idle"))
      assert_receive {:resource_changed, %Sixnet.Events{table: "node_presence"}}

      {:ok, _presence} = Overlay.record_presence(node, beat.("idle"))
      refute_receive {:resource_changed, %Sixnet.Events{table: "node_presence"}}, 200

      {:ok, _presence} = Overlay.record_presence(node, beat.("direct"))
      assert_receive {:resource_changed, %Sixnet.Events{table: "node_presence"}}
    end
  end

  # `nodes.head_node_id` is UNIQUE installation-wide. A literal shared by two
  # async test files is two sandboxed transactions queueing on one index entry
  # — a deadlock nobody can read off the failure — so every id here is minted.
  defp head_node_id, do: "hn-#{System.unique_integer([:positive])}"
end
