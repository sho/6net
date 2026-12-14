defmodule Sixnet.Overlay.EgressTest do
  @moduledoc """
  Admission is decided live on every call. There is no cached allowlist and no
  cached identity: an address is resolved to a live grant, a live case runtime,
  the runtime's organization, and that organization's current selection and
  allowlist, every time — and every attempt, admitted or refused, leaves a fact.

  The case runtime is an `agent_runs` row (master §6, there is no
  `case_runtimes` table): liveness is `completed_at IS NULL`, and the linkage is
  `node → case_runtime_id → agent_runs`.
  """

  use Sixnet.DataCase, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Egress
  alias Sixnet.Overlay.EgressFact
  alias Sixnet.Repo

  setup do
    {:ok, egress_path_fixture(allowed_hosts: ["*.github.com"])}
  end

  test "an allowlisted host is admitted and the fact names the case", ctx do
    assert {:ok, %{decision: :admit, fact_id: fact_id}} =
             Egress.admit(ctx.relay_node, %{
               source_address: ctx.case_address,
               host: "api.github.com",
               port: 443
             })

    fact = Repo.get!(EgressFact, fact_id)
    assert fact.kind == :admit
    assert fact.decision == :admit
    assert fact.case_runtime_id == ctx.case_runtime.id
    assert fact.source_node_id == ctx.case_node.id
    assert fact.relay_node_id == ctx.relay_node.id
    assert fact.service_id == ctx.service.id
    assert fact.host == "api.github.com"
    assert fact.organization_id == ctx.organization.id
  end

  test "a host outside the allowlist is refused and the refusal is recorded", ctx do
    assert {:ok, %{decision: :refuse, reason: "not_allowlisted", fact_id: fact_id}} =
             Egress.admit(ctx.relay_node, %{
               source_address: ctx.case_address,
               host: "example.com",
               port: 443
             })

    assert %EgressFact{decision: :refuse, reason: "not_allowlisted", kind: :admit} =
             Repo.get!(EgressFact, fact_id)
  end

  test "a stale host index in the selected org is unknown_source, with a fact in that org", ctx do
    # The relay IS the org's selected egress, so binding succeeds and it is
    # entitled to have a stale/forged address in its own org audited.
    assert {:ok, %{decision: :refuse, reason: "unknown_source", fact_id: fact_id}} =
             Egress.admit(ctx.relay_node, %{
               source_address: ctx.unknown_address,
               host: "api.github.com",
               port: 443
             })

    fact = Repo.get!(EgressFact, fact_id)
    assert fact.decision == :refuse
    assert fact.reason == "unknown_source"
    assert fact.organization_id == ctx.organization.id
    # No grant resolved, so there is no source node — but the service the
    # binding proved is named.
    assert is_nil(fact.source_node_id)
    assert fact.service_id == ctx.service.id
  end

  test "a source whose runtime has ended is refused even with a stale address", ctx do
    :ok = end_runtime!(ctx.case_runtime)

    assert {:ok, %{decision: :refuse, reason: "runtime_ended"}} =
             Egress.admit(ctx.relay_node, %{
               source_address: ctx.case_address,
               host: "api.github.com",
               port: 443
             })
  end

  test "a relay the org has not selected cannot probe: uniform refusal, no fact, no oracle",
       ctx do
    # An authed relay that is NOT this org's selected egress. It calls admit
    # twice against the org's `/64`: once for a live source (grant + runtime),
    # once for an address with no grant at all.
    other = other_org_relay_fixture()

    live =
      Egress.admit(other.relay_node, %{
        source_address: ctx.case_address,
        host: "api.github.com",
        port: 443
      })

    unknown =
      Egress.admit(other.relay_node, %{
        source_address: ctx.unknown_address,
        host: "api.github.com",
        port: 443
      })

    # (a) both are the single uniform pre-binding refusal.
    assert {:ok, %{decision: :refuse, reason: live_reason} = live_decision} = live
    assert {:ok, %{decision: :refuse, reason: unknown_reason} = unknown_decision} = unknown
    assert live_reason == "not_selected"

    # (b) neither writes a fact.
    refute Map.has_key?(live_decision, :fact_id)
    refute Map.has_key?(unknown_decision, :fact_id)

    # (c) the oracle is collapsed — a live source and an unknown one are
    # indistinguishable to a non-selecting caller.
    assert live_reason == unknown_reason

    # (d) nothing was written in the foreign tenant, by any attribution.
    assert Repo.aggregate(
             from(f in EgressFact, where: f.organization_id == ^ctx.organization.id),
             :count
           ) ==
             0

    assert Repo.aggregate(
             from(f in EgressFact, where: f.source_node_id == ^ctx.case_node.id),
             :count
           ) ==
             0
  end

  test "a port other than the selected service's declared port is recorded", ctx do
    assert {:ok, %{decision: :admit}} =
             Egress.admit(ctx.relay_node, %{
               source_address: ctx.case_address,
               host: "api.github.com",
               port: 8443
             })

    assert Repo.one!(from f in EgressFact, where: f.port == 8443, select: f.port) == 8443
  end

  test "an unparseable source address gets the uniform refusal without a fact", ctx do
    # Even for the org's own selected relay: an address that cannot be parsed
    # cannot be located to a `/64`, so binding never happens and there is no
    # tenant to attribute a fact to.
    assert {:ok, decision} =
             Egress.admit(ctx.relay_node, %{
               source_address: "not-an-ip",
               host: "api.github.com",
               port: 443
             })

    assert %{decision: :refuse, reason: "not_selected"} = decision
    refute Map.has_key?(decision, :fact_id)
    assert Repo.aggregate(EgressFact, :count) == 0
  end

  test "an unparseable source through a relay with no grant gets the uniform refusal, no fact",
       _ctx do
    relay = ungranted_node_fixture(overlay_scope_fixture())

    assert {:ok, decision} =
             Egress.admit(relay, %{
               source_address: "not-an-overlay-address",
               host: "api.github.com",
               port: 443
             })

    # The address resolves to no `/64` and the caller is nobody's selected
    # relay: a pre-binding refusal, answered without a fact.
    assert %{decision: :refuse, reason: "not_selected"} = decision
    refute Map.has_key?(decision, :fact_id)
    assert Repo.aggregate(EgressFact, :count) == 0
  end

  test "a source whose organization has selected no egress relay gets the uniform refusal, no fact",
       _ctx do
    # No selection means no caller can be bound to this org, so the refusal is
    # the same pre-binding answer every non-selected caller gets — and no fact,
    # even though the source itself resolves.
    path = egress_path_fixture(select_egress: false)

    assert {:ok, decision} =
             Egress.admit(path.relay_node, %{
               source_address: path.case_address,
               host: "api.github.com",
               port: 443
             })

    assert %{decision: :refuse, reason: "not_selected"} = decision
    refute Map.has_key?(decision, :fact_id)
    assert Repo.aggregate(EgressFact, :count) == 0
  end

  test "a closed organization's source gets the uniform refusal, no fact, until it reopens",
       ctx do
    request = %{source_address: ctx.case_address, host: "api.github.com", port: 443}
    Sixnet.AccountsFixtures.mark_organization_closed(ctx.organization)

    assert {:ok, decision} = Egress.admit(ctx.relay_node, request)
    assert %{decision: :refuse, reason: "not_selected"} = decision
    refute Map.has_key?(decision, :fact_id)
    assert Repo.aggregate(EgressFact, :count) == 0

    Sixnet.AccountsFixtures.mark_organization_closed(ctx.organization, nil)

    assert {:ok, %{decision: :admit}} = Egress.admit(ctx.relay_node, request)
  end

  test "a fully resolved source with no reach grant to the service is refused", _ctx do
    path = egress_path_fixture(reach: false)

    assert {:ok, %{decision: :refuse, reason: "no_reach_grant", fact_id: fact_id}} =
             Egress.admit(path.relay_node, %{
               source_address: path.case_address,
               host: "api.github.com",
               port: 443
             })

    fact = Repo.get!(EgressFact, fact_id)
    assert fact.decision == :refuse
    assert fact.reason == "no_reach_grant"
    # The service resolved before the reachability check refused, so the refusal
    # still names it.
    assert fact.service_id == path.service.id
    assert fact.organization_id == path.organization.id
  end

  test "close/2 appends a second fact naming the admit it closes", ctx do
    {:ok, %{decision: :admit, fact_id: admit_id}} =
      Egress.admit(ctx.relay_node, %{
        source_address: ctx.case_address,
        host: "api.github.com",
        port: 443
      })

    assert {:ok, %EgressFact{kind: :closed} = closed} =
             Egress.close(ctx.relay_node, %{
               fact_id: admit_id,
               bytes_to_host: 1_024,
               bytes_from_host: 8_192,
               close_reason: "eof"
             })

    assert closed.admit_fact_id == admit_id
    assert closed.bytes_to_host == 1_024
    assert closed.bytes_from_host == 8_192
    assert closed.organization_id == ctx.organization.id
    # The attribution is copied from the admit row, not re-resolved.
    assert closed.source_node_id == ctx.case_node.id
    assert closed.case_runtime_id == ctx.case_runtime.id
    assert closed.service_id == ctx.service.id
    assert closed.relay_node_id == ctx.relay_node.id
  end

  test "close/2 refuses a fact the calling relay did not write", ctx do
    {:ok, %{fact_id: admit_id}} =
      Egress.admit(ctx.relay_node, %{
        source_address: ctx.case_address,
        host: "api.github.com",
        port: 443
      })

    other = other_org_relay_fixture()

    assert {:error, :not_found} =
             Egress.close(other.relay_node, %{
               fact_id: admit_id,
               bytes_to_host: 1,
               bytes_from_host: 1,
               close_reason: "eof"
             })
  end

  test "close/2 refuses a refuse fact — only a genuine admission is closable", ctx do
    # A refusal is written `kind: :admit` too (the decision distinguishes it),
    # so close/2 must gate on `decision == :admit` or a refusal fact would look
    # closable. There is no connection behind a refusal to report bytes for.
    assert {:ok, %{decision: :refuse, reason: "not_allowlisted", fact_id: refuse_id}} =
             Egress.admit(ctx.relay_node, %{
               source_address: ctx.case_address,
               host: "example.com",
               port: 443
             })

    assert {:error, :not_found} =
             Egress.close(ctx.relay_node, %{
               fact_id: refuse_id,
               bytes_to_host: 1,
               bytes_from_host: 1,
               close_reason: "eof"
             })
  end

  test "close/2 refuses a second report for the same admit", ctx do
    {:ok, %{fact_id: admit_id}} =
      Egress.admit(ctx.relay_node, %{
        source_address: ctx.case_address,
        host: "api.github.com",
        port: 443
      })

    report = %{fact_id: admit_id, bytes_to_host: 1, bytes_from_host: 1, close_reason: "eof"}

    assert {:ok, _} = Egress.close(ctx.relay_node, report)
    assert {:error, :already_closed} = Egress.close(ctx.relay_node, report)
  end

  test "a source is resolved to its own org's node when another org holds a grant at the same host index",
       ctx do
    other = overlay_scope_fixture()

    # Fill the other organization's slots up to the source's host index, so its
    # last grant collides exactly. The `/64` prefix predicate in `grant_at/2` is
    # the only thing that keeps the two grants apart: drop it and the lookup
    # matches both, raising on `Repo.one`.
    {decoy_node, decoy_grant} =
      Enum.reduce(1..ctx.case_grant.host_index, nil, fn _i, _acc ->
        machine_node_fixture(other)
      end)

    assert decoy_grant.host_index == ctx.case_grant.host_index
    refute decoy_node.id == ctx.case_node.id

    assert {:ok, %{decision: :admit, fact_id: fact_id}} =
             Egress.admit(ctx.relay_node, %{
               source_address: ctx.case_address,
               host: "api.github.com",
               port: 443
             })

    fact = Repo.get!(EgressFact, fact_id)
    assert fact.source_node_id == ctx.case_node.id
    assert fact.organization_id == ctx.organization.id
  end

  describe "the platform's own traffic" do
    setup do
      scope = overlay_scope_fixture()
      gateway = gateway_fixture(scope)
      relay = selected_relay!(scope)

      {:ok,
       %{
         scope: scope,
         organization: network_of(scope),
         gateway: gateway,
         gateway_address: grant_address_string(gateway.grant),
         relay_node: relay.node,
         service: relay.service
       }}
    end

    test "the gateway is admitted on the org's selection and its reach grant, with no runtime and past the allowlist",
         ctx do
      assert {:ok, %{decision: :admit, fact_id: fact_id}} =
               Egress.admit(ctx.relay_node, %{
                 source_address: ctx.gateway_address,
                 host: "example.com",
                 port: 443
               })

      fact = Repo.get!(EgressFact, fact_id)
      assert fact.decision == :admit
      assert fact.organization_id == ctx.organization.id
      assert fact.source_node_id == ctx.gateway.node.id
      assert fact.service_id == ctx.service.id
      assert is_nil(fact.case_runtime_id)
    end

    test "a relay the org did not select refuses the gateway as uniformly as anyone", ctx do
      other = other_org_relay_fixture()

      assert {:ok, %{decision: :refuse, reason: "not_selected"} = decision} =
               Egress.admit(other.relay_node, %{
                 source_address: ctx.gateway_address,
                 host: "example.com",
                 port: 443
               })

      refute Map.has_key?(decision, :fact_id)
    end

    test "a gateway placed after the relay was approved reaches it all the same" do
      scope = overlay_scope_fixture()
      relay = selected_relay!(scope)
      gateway = gateway_fixture(scope)

      assert {:ok, %{decision: :admit}} =
               Egress.admit(relay.node, %{
                 source_address: grant_address_string(gateway.grant),
                 host: "example.com",
                 port: 443
               })
    end
  end

  # An approved `egress` relay on a machine node, selected by the organization,
  # with an allowlist that names nothing the tests above fetch.
  defp selected_relay!(scope) do
    {node, _grant} = machine_node_fixture(scope)

    {:ok, service} =
      Overlay.declare_service(scope, node, %{
        organization_id: scope.network_id,
        kind: :egress,
        port: 8443
      })

    {:ok, service} = Overlay.approve_service(scope, service, "test egress relay")
    {:ok, _org_egress} = Overlay.select_egress_service(scope, network_of(scope), service.id)
    {:ok, _org_egress} = Overlay.set_egress_allowlist(scope, network_of(scope), ["*.github.com"])

    %{node: node, service: service}
  end
end
