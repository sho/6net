defmodule Sixnet.Overlay.Egress do
  @moduledoc """
  Admission for the `egress` CONNECT relay.

  **Nothing here is cached, anywhere, ever.** Design §6: the relay holds no
  allowlist — the copy in its config document is for display and preflight only
  — and every CONNECT is a synchronous question to this module. That is what
  makes revocation immediate and what makes the answer trustworthy on a node
  whose process the agent can replace (§10). The cost is that egress needs the
  mothership up, which is accepted: an unreachable mothership is a refusal, not
  a fallback.

  The resolution chain is re-walked per call — a live join every time, and
  *nothing* rather than a fallback when the identity is absent.

  The relay-selection binding is the FIRST authorization, and it comes before
  any source-tenant fact is written (design §6, §8). A caller is bound to a
  source's organization only if that organization SELECTED it as its egress
  relay; every other caller gets one indistinguishable refusal and writes
  nothing in a tenant it does not serve. Only past the binding is the source
  resolved in detail, so the specific reasons are visible only to the relay
  that legitimately carries that org's traffic. An unresolvable source is a
  refusal with a named reason, never a widening:

    1. the source overlay address → the `/80` it belongs to and the host index
       it spent (`Sixnet.Overlay.Prefix.locate/1`);
    2. → the organization that owns that `/80`
       (`Sixnet.Accounts.Organization.overlay_prefix`);
    3. → **the binding**: that organization's `org_egress` selection must name
       an `approved` `egress` listener on **this** relay. A node has no home
       org and one relay serves many orgs, so the binding is against the
       source-prefix org, never a presumed relay home org. Steps 1–3 failing is
       one identical refusal (`not_selected`) with no fact — an unparseable
       address, an unknown `/80`, and a caller the org did not select are
       indistinguishable, and none writes into a foreign tenant;
    4. → the **active** `Sixnet.Overlay.NodeGrant` at that address (the
       address is not a column — it is the org's prefix plus the grant's host
       index, so the pair is the lookup key). An unknown host index is
       `unknown_source`, now legitimately audited: the caller is the org's
       selected relay. A place there that is a link's is given no path
       there, and is `no_reach_grant`;
    5. → the node, and its `case_runtime_id`;
    6. → the live case runtime, which is an `agent_runs` row whose
       `completed_at` is still `nil` (master §6: there is no `case_runtimes`
       table, and no `ended_at`) — otherwise `runtime_ended`;
    7. → a live reach grant from the source node to that service (design §8
       invariant 5: a packet that arrived does not prove a grant still stands)
       — otherwise `no_reach_grant`;
    8. → the allowlist match (`Sixnet.Overlay.Egress.Allowlist.permits?/2`)
       — otherwise `not_allowlisted`.

  ## The platform's own traffic

  The source at steps 4–5 may be the organization's **platform gateway** — the
  node holding its approved `gateway` listener (`Sixnet.Overlay.Grants.gateway_service/1`).
  That is the mothership leaving through the org's selected relay
  (`Sixnet.Overlay.Exit` → `Sixnet.Overlay.Gateway.Lease` → this relay),
  which design §5 names as the app's own egress path. A gateway has no case
  runtime, so step 6 does not apply, and step 8 does not either: the request
  behind the CONNECT was already bounded by the run's own
  `Sixnet.Net.Policy` at `Sixnet.Net.request/3`, the application
  authorization the relay's second boundary exists to confirm, and the org's
  allowlist is the one it wrote for its sandboxes. Steps 3 and 7 stand —
  the org must have selected this relay, and the gateway's `platform_default`
  reach grant to it must be live — and the fact is written like any other,
  with the gateway as `source_node_id` and no `case_runtime_id`, which is how
  a reader tells the platform's traffic from a case's.

  Every call past the binding appends an `Sixnet.Overlay.EgressFact` —
  admissions and refusals alike — attributed to the bound source organization,
  a tenant the caller legitimately serves. A pre-binding refusal (steps 1–3)
  writes no row: there is no tenant a foreign caller's probe may be attributed
  to. That is the only path that records nothing, and it never raises. See
  `Sixnet.Overlay.EgressFact` for why it is not a ledger, and why the attrs
  are built field by field from resolved rows rather than from anything that
  arrived over the wire.
  """

  require Logger

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Egress.Allowlist
  alias Sixnet.Overlay.EgressFact
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  @type request :: %{
          required(:source_address) => String.t(),
          required(:host) => String.t(),
          required(:port) => pos_integer()
        }

  @type decision :: %{
          required(:decision) => :admit | :refuse,
          optional(:fact_id) => Ecto.UUID.t(),
          optional(:reason) => String.t()
        }

  # The single reason every pre-binding failure answers with. An unparseable
  # source, a `/80` no organization owns, and a caller the source's org did not
  # select are all one refusal, so no caller can read a per-address oracle out
  # of the reason — and none writes a fact in a tenant it does not serve.
  @unbound_reason "not_selected"

  @doc """
  Decides one CONNECT, records it, and answers the decision.

  `relay` is the node that made the call — resolved by the overlay ingress from
  the signed peer address, never from anything in the request body. The reply
  is always `{:ok, decision}`: a refusal is an answer, not an error, and the
  fact is written before the answer is returned — except the one degenerate
  attempt that resolves to no organization at all, which is answered without a
  fact (see the moduledoc) rather than raising. This function never raises on a
  request it can decide, and a refusal is a decision.
  """
  @spec admit(Node.t(), request()) :: {:ok, decision()}
  def admit(%Node{} = relay, %{host: host, port: port} = request)
      when is_binary(host) and is_integer(port) do
    case resolve(relay, request) do
      {:ok, resolved} -> record(relay, request, resolved, verdict(resolved, host))
      {:refuse, reason, partial} -> record(relay, request, partial, {:refuse, reason})
      {:refuse_unbound, reason} -> {:ok, %{decision: :refuse, reason: reason}}
    end
  end

  @doc """
  Records the byte counts for a connection the relay previously had admitted.

  A second row, not an update: `egress_facts` carries the shared append-only
  trigger, and a count that arrives after the decision is a later fact about the
  same connection. The `closed` row copies its tenant and attribution
  (`source_node_id`, `case_runtime_id`, `service_id`) field by field from the
  admit row it names — never by re-walking resolution, which could have changed
  under it since the admission.

  Only the relay that wrote the admit may close it: a `fact_id` that is not a
  genuine admission (`kind: :admit` AND `decision: :admit` — a refusal is also
  written `kind: :admit` but is not a connection there is anything to close)
  belonging to this relay is `{:error, :not_found}`. The relay may
  report once; a duplicate is `{:error, :already_closed}` — a retry the relay
  should drop rather than a failure it should escalate — enforced by the
  `egress_facts_one_close_per_admit` partial unique index, not a check-then-act.
  """
  @spec close(Node.t(), map()) ::
          {:ok, EgressFact.t()} | {:error, :not_found | :already_closed}
  def close(%Node{} = relay, %{fact_id: fact_id} = report) do
    EgressFact
    |> where(
      [fact],
      fact.id == ^fact_id and fact.kind == :admit and fact.decision == :admit and
        fact.relay_node_id == ^relay.id
    )
    |> Repo.one()
    |> case do
      nil ->
        {:error, :not_found}

      %EgressFact{} = admit ->
        %EgressFact{}
        |> EgressFact.changeset(%{
          organization_id: admit.organization_id,
          relay_node_id: relay.id,
          source_node_id: admit.source_node_id,
          case_runtime_id: admit.case_runtime_id,
          service_id: admit.service_id,
          kind: :closed,
          admit_fact_id: admit.id,
          bytes_to_host: report.bytes_to_host,
          bytes_from_host: report.bytes_from_host,
          close_reason: report.close_reason
        })
        |> Repo.insert()
        |> case do
          {:ok, fact} -> {:ok, fact}
          {:error, %Ecto.Changeset{}} -> {:error, :already_closed}
        end
    end
  end

  # ── the chain, walked live ──────────────────────────────────────────────

  # The relay-selection binding first (steps 1–3), before any source-tenant
  # fact: parse the source address to its `/80` and host index, resolve the
  # `/80` to the organization that owns it, and check that organization's
  # selected egress service names an `approved` `:egress` listener on THIS
  # caller. Any of the three failing is `{:refuse_unbound, @unbound_reason}` —
  # one identical reason for all, and no fact, because there is no tenant a
  # caller the org did not select may write into. Only once the caller IS the
  # org's selected relay does `detailed/4` resolve the source in full and expose
  # the specific reasons, writing facts to that org — a tenant it now serves.
  defp resolve(%Node{} = relay, %{source_address: address}) do
    with {:ok, prefix, host_index} <- Prefix.locate(address),
         {:ok, organization} <- prefix_organization(prefix),
         {:ok, org_egress, service} <- bound_relay(organization, relay) do
      detailed(organization, host_index, org_egress, service)
    else
      {:error, :not_an_overlay_address} -> {:refuse_unbound, @unbound_reason}
      :not_bound -> {:refuse_unbound, @unbound_reason}
    end
  end

  # The `/80` back to the organization that owns it. A source address names a
  # tenant only through the org that holds its prefix; no such org, or a closed
  # one, is a pre-binding refusal, indistinguishable from every other.
  defp prefix_organization(prefix) do
    case Repo.get_by(Network.open(), overlay_prefix: prefix) do
      %{id: _} = organization -> {:ok, organization}
      nil -> :not_bound
    end
  end

  # THE authorization: the organization's selected egress service must name an
  # `approved` `:egress` listener on the calling relay. A NULL selection, a
  # selection pointing at a relay the org placed elsewhere, or a caller that is
  # not that relay all fail here — one refusal, before any source-tenant fact.
  defp bound_relay(%{id: organization_id}, %Node{} = relay) do
    with %OrgEgress{selected_service_id: service_id} = org_egress
         when not is_nil(service_id) <- Repo.get_by(OrgEgress, organization_id: organization_id),
         %NodeService{} = service <- selected_service_on_relay(service_id, relay) do
      {:ok, org_egress, service}
    else
      _not_bound -> :not_bound
    end
  end

  # A node that is in the organization by a link takes no service there
  # (docs/policy.md, "Links between organisations"), so a relay on one is not
  # the organization's relay, whatever the selection still names:
  # `Sixnet.Overlay.EgressSelection` refuses to select one, and a selection
  # made before it did stays as the organization made it. The caller is then
  # one the organization did not select, which is answered as any other is and
  # writes no fact there.
  defp selected_service_on_relay(service_id, %Node{} = relay) do
    NodeService
    |> where([service], service.id == ^service_id and service.node_id == ^relay.id)
    |> where([service], service.kind == :egress and service.status == :approved)
    |> join(:left, [service], by_a_link in NodeGrant,
      on:
        by_a_link.node_id == service.node_id and
          by_a_link.organization_id == service.organization_id and
          not is_nil(by_a_link.link_id)
    )
    |> where([_service, by_a_link], is_nil(by_a_link.id))
    |> Repo.one()
  end

  # The source, resolved only now that the caller is the org's selected relay.
  # `partial` starts with the tenant and service the binding proved, so every
  # refusal below is a fact this org's own selected relay wrote about its own
  # traffic. A host index with no active grant is `unknown_source` — the stale
  # or forged address a selected relay is entitled to have audited.
  defp detailed(%{id: organization_id}, host_index, org_egress, service) do
    partial = %{organization_id: organization_id, service_id: service.id}

    with %NodeGrant{} = grant <- grant_at(organization_id, host_index),
         partial = Map.put(partial, :source_node_id, grant.node_id),
         :ok <- own_place(grant, partial),
         {:ok, node} <- source_node(grant.node_id, organization_id),
         {:ok, partial} <- standing(node, organization_id, partial),
         :ok <- reachable?(grant.node_id, service.id, partial) do
      {:ok, Map.put(partial, :allowed_hosts, org_egress.allowed_hosts)}
    else
      nil -> {:refuse, "unknown_source", partial}
      {:refuse, reason, refused_partial} -> {:refuse, reason, refused_partial}
    end
  end

  # The address is not stored (`Sixnet.Overlay.NodeGrant`): it is the org's
  # `/80` plus the grant's host index, so within the bound organization the
  # source is the one active grant at that host index.
  defp grant_at(organization_id, host_index) do
    Repo.one(
      from(grant in NodeGrant,
        where: grant.organization_id == ^organization_id,
        where: grant.host_index == ^host_index,
        where: grant.status == :active
      )
    )
  end

  # A node that is in the organization by a link is given no path there
  # (docs/policy.md, "Links between organisations"), so it has none to the
  # relay, whatever row names it: the writers give it none, and the render
  # draws none for one that stands. It is refused as any source with no path
  # is, before its runtime is asked about.
  defp own_place(%NodeGrant{link_id: nil}, _partial), do: :ok
  defp own_place(%NodeGrant{}, partial), do: {:refuse, "no_reach_grant", partial}

  # A grant's `node_id` is a foreign key, so the node always exists: a missing
  # row is a broken database, not a case to handle. Its runtime is the one the
  # organization's tenant has there.
  defp source_node(node_id, organization_id),
    do: {:ok, Node |> Repo.get!(node_id) |> NodeClaims.seen_in(organization_id)}

  # What makes the source a source: a case node is one while its runtime is
  # live; the organization's platform gateway is one by what it is (moduledoc,
  # "The platform's own traffic"). The kind is the identity, as everywhere in
  # this context — the gateway is the node holding the org's approved
  # `gateway` listener, read live, never a flag on the node.
  defp standing(%Node{} = node, organization_id, partial) do
    case Grants.gateway_service(organization_id) do
      %NodeService{node_id: gateway_node_id} when gateway_node_id == node.id ->
        {:ok, Map.put(partial, :platform?, true)}

      _not_the_gateway ->
        with {:ok, runtime} <- live_runtime(node, partial) do
          {:ok, Map.put(partial, :case_runtime_id, runtime.id)}
        end
    end
  end

  # A runtime token is identity only (master §2.8): the scope is this query,
  # every time. The liveness signal is `completed_at IS NULL` on the
  # `agent_runs` row the node names — a node with no runtime, or one whose
  # runtime has ended, is not a source of anything.
  defp live_runtime(%Node{case_runtime_id: nil}, partial), do: {:refuse, "runtime_ended", partial}

  defp live_runtime(%Node{case_runtime_id: runtime_id}, partial) do
    Subject
    |> where([run], run.id == ^runtime_id and is_nil(run.removed_at))
    |> Repo.one()
    |> case do
      %Subject{kind: "runtime"} = runtime -> {:ok, runtime}
      nil -> {:refuse, "runtime_ended", partial}
    end
  end

  # The filter is the first boundary and this is the second (design §8
  # invariant 5): a packet that arrived does not prove a grant still stands.
  defp reachable?(node_id, service_id, partial) do
    ReachGrant
    |> where([grant], grant.grantee_node_id == ^node_id and grant.service_id == ^service_id)
    |> where([grant], grant.status == :active)
    |> where([grant], is_nil(grant.expires_at) or grant.expires_at > ^DateTime.utc_now())
    |> Repo.exists?()
    |> case do
      true -> :ok
      false -> {:refuse, "no_reach_grant", partial}
    end
  end

  # The platform's own request was bounded by its run's policy before the
  # CONNECT existed; the org's allowlist is for its sandboxes (moduledoc).
  defp verdict(%{platform?: true}, _host), do: :admit

  defp verdict(%{allowed_hosts: hosts}, host) do
    if Allowlist.permits?(hosts, host), do: :admit, else: {:refuse, "not_allowlisted"}
  end

  # ── the record ──────────────────────────────────────────────────────────

  # The fact is built field by field from rows already resolved — never from
  # the request body, which cannot be trusted to name its own tenant. Both an
  # admission and a refusal are `kind: :admit`; a byte report (`:closed`) is a
  # second row. `record/4` is reached only past the binding, so `resolved`
  # always carries the bound source organization — there is no relay-tenant
  # fallback, and a caller the org did not select never reaches here (its
  # refusal is answered in `admit/2` without a fact).
  #
  # The insert must not raise a `MatchError` (an HTTP 500 that records NOTHING
  # is the worst outcome). A `source_address` reaching here has already parsed
  # in `Prefix.locate/1`, so `storable_source_address/1` re-confirms it for the `:inet`
  # column cast rather than defending against an unparseable value the binding
  # would have refused first; any other insert failure (a constraint, a row
  # deleted under it) still gets its refusal decision and is logged, so a
  # systemic problem stays visible.
  defp record(%Node{} = relay, request, resolved, verdict) do
    {decision, reason} =
      case verdict do
        :admit -> {:admit, nil}
        {:refuse, reason} -> {:refuse, reason}
      end

    attrs =
      resolved
      |> Map.take([:source_node_id, :case_runtime_id, :service_id])
      |> Map.merge(%{
        organization_id: Map.fetch!(resolved, :organization_id),
        relay_node_id: relay.id,
        kind: :admit,
        source_address: storable_source_address(request.source_address),
        host: request.host,
        port: request.port,
        decision: decision,
        reason: reason
      })

    answer = %{decision: decision, reason: reason}

    case %EgressFact{} |> EgressFact.changeset(attrs) |> Repo.insert() do
      {:ok, fact} ->
        {:ok, drop_nils(Map.put(answer, :fact_id, fact.id))}

      {:error, changeset} ->
        Logger.warning(
          "egress admission recorded no fact - the audit insert failed for a bound attempt; " <>
            "decision: #{decision}, reason: #{reason}, " <>
            "changeset errors: #{inspect(changeset.errors)}"
        )

        {:ok, drop_nils(answer)}
    end
  end

  defp drop_nils(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  # The address the request claimed, cast into the fact's `:inet` column. It has
  # already parsed once in `Prefix.locate/1` — nothing reaches `record/4` without a
  # bound source, and binding needs a parseable address — so this re-confirms
  # the literal for the column rather than the cast raising a 500 on it.
  defp storable_source_address(address) when is_binary(address) do
    case address |> String.to_charlist() |> :inet.parse_ipv6strict_address() do
      {:ok, _tuple} -> address
      {:error, _reason} -> nil
    end
  end
end
