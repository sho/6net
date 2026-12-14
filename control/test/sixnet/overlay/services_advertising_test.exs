defmodule Sixnet.Overlay.ServicesAdvertisingTest do
  @moduledoc """
  Presence declares, and only what its owner may declare (design §10).

  `Sixnet.Overlay.Services.declare/3` is the console door — a person, holding
  a scope, declaring a *new* listener, and it refuses a second declaration on a
  port the node already published. `declare_advertised/2` is the other door: the
  node's own heartbeat, which re-advertises its whole set every few seconds, so
  it is idempotent per `(node, organization, port)` and appends no second
  `declared` for a listener it already knows. A kind the owner may not declare —
  and `gateway`, which no node may ever self-declare — is refused loudly, before
  anything is appended, and the whole batch with it.
  """

  use Sixnet.DataCase, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  setup do
    %{scope: overlay_scope_fixture()}
  end

  # Every `declared` event the node authored, across all of its services. The
  # idempotency guarantee is about this count: a repeated beat must not grow it.
  defp declared_event_count(node) do
    Repo.aggregate(
      from(event in NodeServiceEvent,
        where: event.kind == "declared",
        where: fragment("(? ->> 'node_id') = ?", event.payload, ^node.id)
      ),
      :count
    )
  end

  # Every event on one service's stream, in order — how re-entry is proven: a
  # re-advertised removed port must append to THIS stream, never open a second.
  defp events_on(service_id) do
    Repo.aggregate(
      from(event in NodeServiceEvent, where: event.node_service_id == ^service_id),
      :count
    )
  end

  test "a machine node declares an egress service from its heartbeat", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    assert {:ok, [%NodeService{kind: :egress, status: :declared, port: 8443}]} =
             Services.declare_advertised(node, [%{kind: "egress", port: 8443}])

    assert Repo.aggregate(NodeService, :count) == 1
    assert declared_event_count(node) == 1
  end

  test "a case node declares a preview service", %{scope: scope} do
    {node, _grant} = case_node_fixture(scope)

    assert {:ok, [%NodeService{kind: :preview, status: :declared, port: 3000}]} =
             Services.declare_advertised(node, [
               %{kind: "preview", port: 3000, destination: "127.0.0.1:3000"}
             ])
  end

  test "a case node advertising egress is refused, and nothing is declared", %{scope: scope} do
    {node, _grant} = case_node_fixture(scope)

    assert {:error, {:kind_refused, %{kind: "egress"}}} =
             Services.declare_advertised(node, [%{kind: "egress", port: 8443}])

    assert Repo.aggregate(NodeService, :count) == 0
  end

  test "a machine node advertising preview is refused", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    assert {:error, {:kind_refused, %{kind: "preview"}}} =
             Services.declare_advertised(node, [%{kind: "preview", port: 3000}])
  end

  test "an unknown kind is refused", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    assert {:error, {:kind_refused, %{kind: "shell"}}} =
             Services.declare_advertised(node, [%{kind: "shell", port: 22}])
  end

  test "a person's heartbeat cannot declare ssh, though the person may", %{scope: scope} do
    {node, _grant} = user_node_fixture(scope)

    assert {:error, {:kind_refused, %{kind: "ssh"}}} =
             Services.declare_advertised(node, [%{kind: "ssh", port: 22}])

    assert Repo.aggregate(NodeService, :count) == 0
  end

  test "no node may self-declare the gateway from a heartbeat", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    assert {:error, {:kind_refused, %{kind: "gateway"}}} =
             Services.declare_advertised(node, [%{kind: "gateway", port: 443}])

    assert Repo.aggregate(NodeService, :count) == 0
  end

  test "re-advertising the same service appends no second event", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    assert {:ok, [first]} = Services.declare_advertised(node, [%{kind: "egress", port: 8443}])
    assert {:ok, [again]} = Services.declare_advertised(node, [%{kind: "egress", port: 8443}])

    assert again.id == first.id
    assert declared_event_count(node) == 1
    assert Repo.aggregate(NodeService, :count) == 1
  end

  test "a declared service starts unapproved", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    assert {:ok, [%NodeService{status: :declared}]} =
             Services.declare_advertised(node, [%{kind: "egress", port: 8443}])
  end

  test "one refused kind in a batch declares none of the batch", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    assert {:error, {:kind_refused, %{kind: "preview"}}} =
             Services.declare_advertised(node, [
               %{kind: "egress", port: 8443},
               %{kind: "preview", port: 3000}
             ])

    assert Repo.aggregate(NodeService, :count) == 0
  end

  test "re-advertising a removed port re-enters the same stream, never a second", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    assert {:ok, [declared]} = Services.declare_advertised(node, [%{kind: "egress", port: 8443}])
    assert {:ok, %NodeService{status: :removed}} = Services.remove(scope, declared, "stopped")

    # The node restarts and advertises the same port again. `remove/3` kept the
    # row, and the `(node, organization, port)` unique index is not partial, so
    # minting a fresh service would collide and — before this fix — MatchError a
    # `{:error, changeset}` into a permanent 500 on every heartbeat. Presence
    # re-opens the withdrawn listener on its OWN stream instead.
    assert {:ok, [reopened]} = Services.declare_advertised(node, [%{kind: "egress", port: 8443}])

    assert reopened.id == declared.id
    assert reopened.status == :declared
    # One row, so one stream — the withdrawn service was re-entered, not doubled.
    assert Repo.aggregate(NodeService, :count) == 1
    # `declared`, `removed`, `declared`: the re-entry is a third event on the one
    # stream, not the first event of a second.
    assert events_on(declared.id) == 3
  end

  # T-241: a row's kind is part of what it is. A heartbeat that now names
  # another kind on a withdrawn port leaves the row as it was, and the rest of
  # the batch is still declared.
  test "a removed port re-enters only as its own kind, and the beat goes on", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    {:ok, [declared]} = Services.declare_advertised(node, [%{kind: "egress", port: 8443}])
    {:ok, _removed} = Services.remove(scope, declared, "stopped")

    assert {:error, {:port_taken, %{kind: :egress}}} =
             Services.declare_or_reenter(scope, node, %{
               organization_id: scope.network_id,
               kind: :api,
               port: 8443
             })

    assert {:ok, [kept, fresh]} =
             Services.declare_advertised(node, [
               %{kind: "api", port: 8443},
               %{kind: "api", port: 8080}
             ])

    assert %NodeService{id: id, kind: :egress, status: :removed} = kept
    assert id == declared.id
    assert %NodeService{kind: :api, port: 8080, status: :declared} = fresh
    assert events_on(declared.id) == 2
  end

  test "a beat after re-entry is idempotent again", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    {:ok, [declared]} = Services.declare_advertised(node, [%{kind: "egress", port: 8443}])
    {:ok, _removed} = Services.remove(scope, declared, "stopped")
    {:ok, [reopened]} = Services.declare_advertised(node, [%{kind: "egress", port: 8443}])

    # The re-opened row is live again, so a steady beat takes the idempotent path
    # and writes nothing — no fourth event, no second row.
    assert {:ok, [again]} = Services.declare_advertised(node, [%{kind: "egress", port: 8443}])
    assert again.id == reopened.id
    assert again.status == :declared
    assert events_on(declared.id) == 3
    assert Repo.aggregate(NodeService, :count) == 1
  end

  test "a heartbeat that advertises nothing is a no-op", %{scope: scope} do
    {node, _grant} = machine_node_fixture(scope)

    assert {:ok, []} = Services.declare_advertised(node, [])
    assert Repo.aggregate(NodeService, :count) == 0
    assert declared_event_count(node) == 0
  end
end
