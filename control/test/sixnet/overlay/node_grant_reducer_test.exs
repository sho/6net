defmodule Sixnet.Overlay.NodeGrantReducerTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.NodeGrantReducer

  # `occurred_at` is on every real event and this reducer reads none of it:
  # a grant's row carries no timestamp the stream decides. It is here so the
  # shape a reducer is handed is the shape the ledger really writes.
  defp event(kind, payload) do
    %{kind: kind, payload: payload, occurred_at: ~U[2026-08-28 10:00:00.000000Z]}
  end

  test "an empty stream folds to 'this node holds no address here', not a crash" do
    state = NodeGrantReducer.reduce([])

    assert state == NodeGrantReducer.initial()
    assert state.status == nil
    assert state.host_index == nil
    assert state.dns_label == nil
    assert state.node_id == nil
    assert state.organization_id == nil
  end

  test "granted gives the node its address in the organization" do
    state =
      NodeGrantReducer.reduce([
        event("granted", %{
          "node_id" => "n-1",
          "organization_id" => "org-1",
          "host_index" => 1,
          "dns_label" => "laptop"
        })
      ])

    assert state.status == :active
    assert state.node_id == "n-1"
    assert state.organization_id == "org-1"
    assert state.host_index == 1
    assert state.dns_label == "laptop"
  end

  test "deactivated ends the grant and the slot stays reserved" do
    state =
      NodeGrantReducer.reduce([
        event("granted", %{
          "node_id" => "n-1",
          "organization_id" => "org-1",
          "host_index" => 7,
          "dns_label" => "laptop"
        }),
        event("deactivated", %{"reason" => "left the org"})
      ])

    assert state.status == :inactive
    assert state.host_index == 7
    assert state.dns_label == "laptop"
  end

  test "a reactivated grant is active again with the address and label it had" do
    state =
      NodeGrantReducer.reduce([
        event("granted", %{
          "node_id" => "n",
          "organization_id" => "o",
          "host_index" => 7,
          "dns_label" => "harbor.ada"
        }),
        event("deactivated", %{"reason" => "membership ended"}),
        event("reactivated", %{})
      ])

    assert %{status: :active, host_index: 7, dns_label: "harbor.ada"} = state
  end

  describe "a grant that changes hands" do
    @granted %{
      "node_id" => "n-1",
      "organization_id" => "org-1",
      "host_index" => 7,
      "dns_label" => "phone.partner",
      "link_id" => "link-1"
    }

    test "takes the link and the label its return carries, on the address it had" do
      events = [
        event("granted", @granted),
        event("tags_set", %{"tags" => ["tag:db"]}),
        event("deactivated", %{"reason" => "its owner is a member"}),
        event("reactivated", %{"link_id" => nil, "dns_label" => "phone"})
      ]

      own = NodeGrantReducer.reduce(events)
      assert %{status: :active, link_id: nil, dns_label: "phone", host_index: 7} = own
      assert own.tags == ["tag:db"]

      back = [
        event("deactivated", %{"reason" => "membership ended"}),
        event("reactivated", %{"link_id" => "link-2", "dns_label" => "phone.other"})
      ]

      assert %{status: :active, link_id: "link-2", dns_label: "phone.other", host_index: 7} =
               NodeGrantReducer.reduce(events ++ back)

      # The label it had when it was last its own.
      assert NodeGrantReducer.own_label(events ++ back) == "phone"
    end

    test "keeps both where its return names neither" do
      events = [event("granted", @granted), event("deactivated", %{}), event("reactivated", %{})]

      assert %{status: :active, link_id: "link-1", dns_label: "phone.partner"} =
               NodeGrantReducer.reduce(events)

      assert NodeGrantReducer.own_label(events) == nil
    end
  end

  test "a grant taken up again returns on the very same host index" do
    state =
      NodeGrantReducer.reduce([
        event("granted", %{
          "node_id" => "n-1",
          "organization_id" => "org-1",
          "host_index" => 7,
          "dns_label" => "laptop"
        }),
        event("deactivated", %{"reason" => "left the org"}),
        # A later `granted` may carry a new label — a node can be renamed — but
        # the index it names is not the one that counts. The slot was spent
        # once and belongs to this grant forever, so an address never names two
        # nodes in any log or packet filter (design §2).
        event("granted", %{
          "node_id" => "n-1",
          "organization_id" => "org-1",
          "host_index" => 99,
          "dns_label" => "workstation"
        })
      ])

    assert state.status == :active
    assert state.host_index == 7
    assert state.dns_label == "workstation"
  end

  test "the node and the organization are decided once, like the host index" do
    state =
      NodeGrantReducer.reduce([
        event("granted", %{
          "node_id" => "n-1",
          "organization_id" => "org-1",
          "host_index" => 7,
          "dns_label" => "laptop"
        }),
        event("deactivated", %{"reason" => "left the org"}),
        # A `granted` that names a different node or a different organization
        # is not a move: this grant is one node's place in one organization for
        # as long as it exists, and its host index was spent against that pair.
        # Letting either drift would re-point a spent address at a stranger.
        event("granted", %{
          "node_id" => "n-2",
          "organization_id" => "org-2",
          "host_index" => 99,
          "dns_label" => "workstation"
        })
      ])

    assert state.node_id == "n-1"
    assert state.organization_id == "org-1"
    assert state.host_index == 7
    assert state.dns_label == "workstation"
  end

  test "an unrecognised kind leaves the state exactly as it was" do
    granted =
      event("granted", %{
        "node_id" => "n-1",
        "organization_id" => "org-1",
        "host_index" => 1,
        "dns_label" => "laptop"
      })

    assert NodeGrantReducer.reduce([granted, event("teleported", %{"to" => "mars"})]) ==
             NodeGrantReducer.reduce([granted])
  end
end
