defmodule Sixnet.Overlay.NodeServiceReducerTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.NodeServiceReducer

  # `occurred_at` is on every real event and this reducer reads none of it: a
  # service's row carries no timestamp the stream decides. It is here so the
  # shape a reducer is handed is the shape the ledger really writes.
  defp event(kind, payload) do
    %{kind: kind, payload: payload, occurred_at: ~U[2026-08-28 10:00:00.000000Z]}
  end

  defp declared(overrides \\ %{}) do
    event(
      "declared",
      Map.merge(
        %{
          "node_id" => "n-1",
          "organization_id" => "org-1",
          "kind" => "db",
          "port" => 5432,
          "destination" => "10.0.0.4:5432"
        },
        overrides
      )
    )
  end

  test "an empty stream folds to 'nothing is listening here', not a crash" do
    state = NodeServiceReducer.reduce([])

    assert state == NodeServiceReducer.initial()
    assert state.status == nil
    assert state.kind == nil
    assert state.port == nil
    assert state.destination == nil
    assert state.node_id == nil
    assert state.organization_id == nil
  end

  test "declared opens the service on its port" do
    state = NodeServiceReducer.reduce([declared()])

    assert state.status == :declared
    assert state.node_id == "n-1"
    assert state.organization_id == "org-1"
    assert state.kind == :db
    assert state.port == 5432
    assert state.destination == "10.0.0.4:5432"
  end

  test "a service with no destination is the node itself" do
    state = NodeServiceReducer.reduce([declared(%{"kind" => "api", "destination" => nil})])

    assert state.kind == :api
    assert state.destination == nil
  end

  test "approved admits the service and changes nothing else" do
    declared_state = NodeServiceReducer.reduce([declared()])
    state = NodeServiceReducer.reduce([declared(), event("approved", %{"reason" => "reviewed"})])

    assert state.status == :approved
    assert %{state | status: :declared} == declared_state
  end

  test "removed ends the service" do
    state =
      NodeServiceReducer.reduce([
        declared(),
        event("approved", %{"reason" => "reviewed"}),
        event("removed", %{"reason" => "the node stopped listening"})
      ])

    assert state.status == :removed
    assert state.kind == :db
    assert state.port == 5432
  end

  test "a kind with no row keeps the answers its declaration carries, said again each time" do
    printer = %{"kind" => "printer", "reach" => "gateway", "carry" => "socket"}
    state = NodeServiceReducer.reduce([declared(printer)])
    assert %{kind: "printer", reach: "gateway", carry: "socket"} = state

    # Approving and removing change neither.
    later = NodeServiceReducer.reduce([declared(printer), event("approved", %{})])
    assert %{later | status: :declared} == state

    # A later declaration that carries none leaves none, and one that carries
    # others replaces them: they go with the kind it names.
    again = declared(%{"kind" => "printer"})
    assert %{reach: nil, carry: nil} = NodeServiceReducer.reduce([declared(printer), again])

    other = declared(%{"kind" => "scanner", "reach" => "owner", "carry" => "none"})

    assert %{kind: "scanner", reach: "owner", carry: "none"} =
             NodeServiceReducer.reduce([declared(printer), other])
  end

  test "a kind in the table keeps none, whatever its declaration carries" do
    for kind <- ~w(db preview egress api gateway ssh desk vmrunner site_runtime) do
      smuggled = declared(%{"kind" => kind, "reach" => "open", "carry" => "socket"})
      state = NodeServiceReducer.reduce([smuggled])
      assert %{reach: nil, carry: nil} = state
      assert state == NodeServiceReducer.reduce([declared(%{"kind" => kind})])
    end

    # And it clears what an earlier declaration of another word left.
    printer = declared(%{"kind" => "printer", "reach" => "gateway", "carry" => "socket"})
    api = declared(%{"kind" => "api", "reach" => "gateway", "carry" => "socket"})
    assert %{kind: :api, reach: nil, carry: nil} = NodeServiceReducer.reduce([printer, api])
  end

  test "a node that re-advertises after a restart re-opens the service" do
    state =
      NodeServiceReducer.reduce([
        declared(),
        event("removed", %{"reason" => "the node stopped listening"}),
        # Back, on the same port, pointed at a new address on the node's LAN.
        # A restart is not an error and does not need a new service row.
        declared(%{"destination" => "10.0.0.9:5432"})
      ])

    assert state.status == :declared
    assert state.destination == "10.0.0.9:5432"
  end

  test "the node, the organization and the port are decided once" do
    state =
      NodeServiceReducer.reduce([
        declared(),
        event("removed", %{"reason" => "the node stopped listening"}),
        # A `declared` that names another node, another tenant or another port
        # is not a move: this aggregate IS one listener on one port of one node
        # in one organization, and `UNIQUE (node_id, organization_id, port)` is
        # the database saying the same thing. Only what the node advertises
        # about that listener — its kind and where it forwards — may change.
        declared(%{
          "node_id" => "n-2",
          "organization_id" => "org-2",
          "port" => 9999,
          "kind" => "preview",
          "destination" => "10.0.0.9:3000"
        })
      ])

    assert state.node_id == "n-1"
    assert state.organization_id == "org-1"
    assert state.port == 5432
    assert state.kind == :preview
    assert state.destination == "10.0.0.9:3000"
  end

  test "an unrecognised kind leaves the state exactly as it was" do
    assert NodeServiceReducer.reduce([declared(), event("teleported", %{"to" => "mars"})]) ==
             NodeServiceReducer.reduce([declared()])
  end

  test "a person's ssh listener folds like any other kind" do
    state =
      NodeServiceReducer.reduce([
        declared(%{"kind" => "ssh", "port" => 22, "destination" => nil})
      ])

    assert state.kind == :ssh
    assert state.port == 22
    assert state.destination == nil
  end

  test "a kind with no row in the table folds as the word it is" do
    # A later release's kind, not a corrupt stream (`Sixnet.Overlay.Kinds`).
    state = NodeServiceReducer.reduce([declared(%{"kind" => "telnet"})])
    assert state.kind == "telnet"
    assert state.status == :declared

    assert NodeServiceReducer.reduce([declared(%{"kind" => "db"})]).kind == :db
  end

  test "a kind that is no word at all is a corrupt stream, and raises" do
    for not_a_word <- [nil, 7, %{"name" => "db"}] do
      assert_raise FunctionClauseError, fn ->
        NodeServiceReducer.reduce([declared(%{"kind" => not_a_word})])
      end
    end
  end
end
