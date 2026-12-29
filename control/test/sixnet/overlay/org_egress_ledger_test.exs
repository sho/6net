defmodule Sixnet.Overlay.OrgEgressLedgerTest do
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.Ledger.ParityCase
  import Sixnet.OverlayFixtures

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.OrgEgressEvent

  register_parity!(:overlay_org_egress)

  # The subject of this ledger IS the organization, so every `assert_dense_seq`
  # and every `Ledger.stream` below is passed the organization's id where the
  # other five overlay ledgers are passed an aggregate's. That is not a
  # shorthand: `org_egress_events.organization_id` is the subject column and
  # the org column at once, and the two advisory locks it takes collapse onto
  # the same key.

  setup do
    stub_head!()

    %{scope: overlay_scope_fixture()}
  end

  # An approved egress relay in `organization` — the one thing a selection may
  # name. The node is a machine's: `egress` is a server-node kind.
  defp egress_service(scope, organization, opts \\ []) do
    machine = machine_fixture(%{organization: organization})

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: Keyword.get(opts, :name, "relay"),
        head_node_id: head_node_id(),
        machine_id: machine.id
      })

    {:ok, _grant} = Overlay.grant_address(scope, node, organization)

    {:ok, service} =
      Overlay.declare_service(scope, node, %{
        organization_id: organization.id,
        kind: Keyword.get(opts, :kind, :egress),
        port: 1080,
        destination: nil
      })

    case Keyword.get(opts, :approve, true) do
      true ->
        {:ok, approved} = Overlay.approve_service(scope, service, "the relay we run")
        approved

      false ->
        service
    end
  end

  defp org_egress(organization), do: Repo.get_by!(OrgEgress, organization_id: organization.id)

  test "selecting a service writes the organization's egress row", %{scope: scope} do
    service = egress_service(scope, network_of(scope))

    assert {:ok, egress} =
             Overlay.select_egress_service(scope, network_of(scope), service.id)

    assert egress.organization_id == scope.network_id
    assert egress.selected_service_id == service.id
    assert egress.allowed_hosts == []

    assert_dense_seq(OrgEgressEvent.ledger_spec(), scope.network_id)
  end

  test "an organization holds one egress row however often it reselects", %{scope: scope} do
    first = egress_service(scope, network_of(scope))

    second =
      egress_service(scope, network_of(scope), name: "relay-2")

    {:ok, _egress} = Overlay.select_egress_service(scope, network_of(scope), first.id)
    {:ok, egress} = Overlay.select_egress_service(scope, network_of(scope), second.id)

    assert egress.selected_service_id == second.id
    assert Repo.aggregate(OrgEgress, :count) == 1
  end

  test "deselecting leaves no selection, which is a refusal and not a default", %{scope: scope} do
    service = egress_service(scope, network_of(scope))

    {:ok, _egress} = Overlay.select_egress_service(scope, network_of(scope), service.id)

    assert {:ok, egress} = Overlay.select_egress_service(scope, network_of(scope), nil)
    assert egress.selected_service_id == nil
  end

  test "changing the allowlist replaces it rather than merging into it", %{scope: scope} do
    {:ok, egress} =
      Overlay.set_egress_allowlist(scope, network_of(scope), [
        "api.stripe.com",
        "api.openai.com"
      ])

    assert egress.allowed_hosts == ["api.stripe.com", "api.openai.com"]

    assert {:ok, egress} =
             Overlay.set_egress_allowlist(scope, network_of(scope), ["api.stripe.com"])

    assert egress.allowed_hosts == ["api.stripe.com"]
  end

  test "the allowlist and the selection do not disturb each other", %{scope: scope} do
    service = egress_service(scope, network_of(scope))

    {:ok, _egress} = Overlay.select_egress_service(scope, network_of(scope), service.id)
    {:ok, egress} = Overlay.set_egress_allowlist(scope, network_of(scope), ["api.stripe.com"])

    assert egress.selected_service_id == service.id
    assert egress.allowed_hosts == ["api.stripe.com"]

    {:ok, egress} = Overlay.select_egress_service(scope, network_of(scope), nil)

    assert egress.allowed_hosts == ["api.stripe.com"]
  end

  test "a service that is not approved may not be selected", %{scope: scope} do
    # The rule lives in the writer, not the database: `selected_service_id` is
    # a plain foreign key and a `declared` service is a perfectly real row.
    service = egress_service(scope, network_of(scope), approve: false)

    assert Overlay.select_egress_service(scope, network_of(scope), service.id) ==
             {:error, :service_not_selectable}

    refute Repo.exists?(from(egress in OrgEgress))
    assert Ledger.stream(OrgEgressEvent.ledger_spec(), scope.network_id) == []
  end

  test "a service that is not an egress relay may not be selected", %{scope: scope} do
    service = egress_service(scope, network_of(scope), kind: :api)

    assert service.kind == :api

    assert Overlay.select_egress_service(scope, network_of(scope), service.id) ==
             {:error, :service_not_selectable}
  end

  test "another organization's relay may not be selected", %{scope: scope} do
    # A real relay, approved by somebody who may approve it: the refusal below
    # is about the tenant, and a relay nobody could have approved would prove
    # nothing about tenants.
    elsewhere = bound_to(scope, organization_fixture())
    service = egress_service(elsewhere, network_of(elsewhere))

    assert service.organization_id == elsewhere.network_id

    # The same refusal as an unapproved one, deliberately: distinguishing them
    # would tell a caller which services exist in a tenant it cannot see.
    assert Overlay.select_egress_service(scope, network_of(scope), service.id) ==
             {:error, :service_not_selectable}
  end

  test "a service id that names nothing may not be selected", %{scope: scope} do
    assert Overlay.select_egress_service(scope, network_of(scope), UUIDv7.generate()) ==
             {:error, :service_not_selectable}
  end

  test "the projection matches the replayed stream", %{scope: scope} do
    service = egress_service(scope, network_of(scope))

    {:ok, _egress} = Overlay.select_egress_service(scope, network_of(scope), service.id)
    {:ok, _egress} = Overlay.set_egress_allowlist(scope, network_of(scope), ["api.stripe.com"])

    replayed =
      Ledger.replay(OrgEgressEvent.ledger_spec(), scope.network_id,
        organization_id: scope.network_id
      )

    row = org_egress(network_of(scope))

    assert_parity(replayed, row, [:selected_service_id, :allowed_hosts])

    # `nil == nil` is not parity. Both fields above carry a value the stream had
    # to put there.
    assert row.selected_service_id == service.id
    assert row.allowed_hosts == ["api.stripe.com"]
  end

  test "org_egress_events refuse UPDATE and DELETE", %{scope: scope} do
    {:ok, _egress} = Overlay.set_egress_allowlist(scope, network_of(scope), ["api.stripe.com"])

    [event | _rest] = Ledger.stream(OrgEgressEvent.ledger_spec(), scope.network_id)

    assert_append_only(OrgEgressEvent, event.id)
  end

  test "removing the selected relay deselects it", %{scope: scope} do
    service = egress_service(scope, network_of(scope))

    {:ok, egress} = Overlay.select_egress_service(scope, network_of(scope), service.id)
    assert egress.selected_service_id == service.id

    {:ok, _service} = Overlay.remove_service(scope, service, "the relay was decommissioned")

    # The row deselects...
    assert org_egress(network_of(scope)).selected_service_id == nil

    # ...and the stream says why, so a rebuild reaches the same answer. A row
    # deselected only by the foreign key's `nilify_all` would disagree with its
    # own stream, which is the one thing a disposable cache may never do.
    last =
      OrgEgressEvent.ledger_spec()
      |> Ledger.stream(scope.network_id, Repo, organization_id: scope.network_id)
      |> Enum.filter(&(&1.kind == "service_selected"))
      |> List.last()

    assert last.payload["service_id"] == nil
  end

  test "a rebuild after the removal reproduces the deselection", %{scope: scope} do
    service = egress_service(scope, network_of(scope))

    {:ok, _egress} = Overlay.select_egress_service(scope, network_of(scope), service.id)
    {:ok, _egress} = Overlay.set_egress_allowlist(scope, network_of(scope), ["api.stripe.com"])
    {:ok, _service} = Overlay.remove_service(scope, service, "the relay was decommissioned")

    # The projection is a cache; throwing it away and rebuilding is the
    # operator's repair.
    Repo.delete_all(from(row in OrgEgress, where: row.organization_id == ^scope.network_id))

    assert {:ok, rebuilt} =
             Ledger.rebuild(OrgEgressEvent.ledger_spec(), scope.network_id,
               organization_id: scope.network_id
             )

    assert rebuilt.selected_service_id == nil
    assert rebuilt.allowed_hosts == ["api.stripe.com"]
  end

  test "deleting the node behind a formerly-selected relay leaves a rebuildable organization",
       %{scope: scope} do
    service = egress_service(scope, network_of(scope))

    {:ok, _egress} = Overlay.select_egress_service(scope, network_of(scope), service.id)

    {:ok, _node} =
      Overlay.revoke_node(scope, Repo.get!(Node, service.node_id), network_of(scope), "seized")

    # The node's row goes, and `node_services` cascades with it. Before the
    # removal deselected, the stream still named a service that no longer
    # exists and a rebuild refused on the foreign key.
    Repo.delete!(Repo.get!(Node, service.node_id))

    Repo.delete_all(from(row in OrgEgress, where: row.organization_id == ^scope.network_id))

    assert {:ok, rebuilt} =
             Ledger.rebuild(OrgEgressEvent.ledger_spec(), scope.network_id,
               organization_id: scope.network_id
             )

    assert rebuilt.selected_service_id == nil
  end

  test "removing an unselected service leaves the selection alone", %{scope: scope} do
    selected = egress_service(scope, network_of(scope))

    other =
      egress_service(scope, network_of(scope), name: "relay-2")

    {:ok, _egress} = Overlay.select_egress_service(scope, network_of(scope), selected.id)

    before = Ledger.stream(OrgEgressEvent.ledger_spec(), scope.network_id)

    {:ok, _service} = Overlay.remove_service(scope, other, "it was never the one")

    assert org_egress(network_of(scope)).selected_service_id == selected.id
    assert Ledger.stream(OrgEgressEvent.ledger_spec(), scope.network_id) == before
  end

  test "an organization with no egress row reads as deny-all and no selection", %{scope: scope} do
    refute Repo.get_by(OrgEgress, organization_id: scope.network_id)

    assert {:ok, egress} = Overlay.egress_for(scope, network_of(scope))

    assert egress.organization_id == scope.network_id
    assert egress.selected_service_id == nil
    assert egress.allowed_hosts == []
    assert is_nil(egress.id)
  end

  test "egress_for reads the row back once one exists", %{scope: scope} do
    {:ok, _egress} = Overlay.set_egress_allowlist(scope, network_of(scope), ["api.stripe.com"])

    assert {:ok, egress} = Overlay.egress_for(scope, network_of(scope))

    assert egress.allowed_hosts == ["api.stripe.com"]
    refute is_nil(egress.id)
  end

  test "the allowlist is downcased, has its trailing dot stripped and is deduplicated",
       %{scope: scope} do
    assert {:ok, egress} =
             Overlay.set_egress_allowlist(scope, network_of(scope), [
               "API.Stripe.com.",
               "api.stripe.com",
               "API.OPENAI.COM"
             ])

    assert egress.allowed_hosts == ["api.stripe.com", "api.openai.com"]
  end

  test "an empty host is refused and nothing is appended", %{scope: scope} do
    assert Overlay.set_egress_allowlist(scope, network_of(scope), ["api.stripe.com", ""]) ==
             {:error, :invalid_host}

    # A lone root dot is the same refusal: it normalises to nothing.
    assert Overlay.set_egress_allowlist(scope, network_of(scope), ["."]) ==
             {:error, :invalid_host}

    assert Ledger.stream(OrgEgressEvent.ledger_spec(), scope.network_id) == []
  end

  test "a bracketed IPv6 host is stored as the literal it names", %{scope: scope} do
    # The URL-authority form an org may paste. Left as-is `[2001:db8::1]` would be
    # `literal?/1 == false`, match no host and enter no `literal_allow` — an
    # allowlist entry that permits nothing and says nothing (Task 2 amendment d).
    assert {:ok, egress} =
             Overlay.set_egress_allowlist(scope, network_of(scope), ["[2001:db8::1]"])

    assert egress.allowed_hosts == ["2001:db8::1"]
  end

  test "an entry that could never match is refused rather than stored dead", %{scope: scope} do
    # Consistent with `Allowlist.permits?/2`: a wildcard whose suffix is not a
    # hostname, a name with an empty label, and an underscore label can each
    # match no host, so the allowlist refuses the whole call instead of holding
    # a pattern the org did not really decide.
    for dead <- ["*.bad_suffix.com", "api.github.com..", "api_1.github.com"] do
      assert Overlay.set_egress_allowlist(scope, network_of(scope), ["api.stripe.com", dead]) ==
               {:error, :invalid_host}
    end

    assert Ledger.stream(OrgEgressEvent.ledger_spec(), scope.network_id) == []
  end

  test "the selectable read happens under the organization's ledger lock", %{scope: scope} do
    service = egress_service(scope, network_of(scope))

    queries =
      capture_queries(fn ->
        {:ok, _egress} = Overlay.select_egress_service(scope, network_of(scope), service.id)
      end)

    lock = Enum.find_index(queries, &String.contains?(&1, "pg_advisory_xact_lock"))
    read = Enum.find_index(queries, &reads_node_services?/1)

    assert lock, "no advisory lock was taken: #{inspect(queries)}"
    assert read, "the service was never read: #{inspect(queries)}"

    assert lock < read,
           "the selectable check read `node_services` before the organization's ledger " <>
             "lock was taken — the window in which a relay is approved, read, and " <>
             "removed between the read and the append: " <> inspect(queries)
  end

  defp reads_node_services?(query) do
    String.starts_with?(query, "SELECT") and String.contains?(query, "node_services")
  end

  # The same telemetry capture `Sixnet.Overlay.LockOrderTest` uses: read the
  # SQL one caller emits and assert the order it emits it in.
  defp capture_queries(fun) do
    test_pid = self()
    handler_id = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler_id,
      [:sixnet, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid, do: send(test_pid, {:captured_query, metadata.query})
      end,
      nil
    )

    fun.()
    :telemetry.detach(handler_id)

    drain_captured([])
  end

  defp drain_captured(acc) do
    receive do
      {:captured_query, query} -> drain_captured([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # `nodes.head_node_id` is UNIQUE installation-wide. A literal shared by two
  # async test files is two sandboxed transactions queueing on one index entry
  # — a deadlock nobody can read off the failure — so every id here is minted.
  defp head_node_id, do: "hn-#{System.unique_integer([:positive])}"
end
