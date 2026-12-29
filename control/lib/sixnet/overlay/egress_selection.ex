defmodule Sixnet.Overlay.EgressSelection do
  @moduledoc """
  The only writer of `org_egress`.

  An organization decides two things about egress and they are independent:
  **which approved relay its traffic leaves through**, and **which hosts it may
  reach once it is out there**. Both entry points here append to
  `org_egress_events` and let the ledger's projection write the row. Nothing
  here updates a projection column directly: a repair is
  `mix ledger.rebuild --ledger overlay_org_egress`, never an `UPDATE`.

  Today's `egress_routes` is a parallel answer to the same question and it does
  not stay one: S5's `mix overlay.import_egress_routes` migrates it INTO this
  stream and the table is retired (design §3, master §6). Until then nothing
  reads both.

  ## What may be selected

  An approved `Sixnet.Overlay.NodeService` of kind `:egress`, declared in
  the organization doing the selecting, **on a node that is still active** and
  that is there in its own right, not by a link.
  Anything else is `{:error, :service_not_selectable}` — including a service
  that does not exist. The rule lives here rather than in the database because
  `selected_service_id` is an ordinary foreign key and a `declared` relay in
  another tenant is a perfectly real row.

  The ways to fail are **one** refusal on purpose. Telling a caller that
  the relay it named exists but is not approved, or exists but belongs to
  somebody else, answers a question about a tenant it cannot see.

  ## Deselecting is a decision

  `select_service/3` with `nil` writes a `service_selected` event naming no
  service, and an organization in that state gets no egress reach grant at all.
  It does not fall back to the relay it used last, and it does not leave
  through the mothership.

  Removing the selected relay is that same decision, taken for the
  organization: `Sixnet.Overlay.Services.remove/3` calls
  `deselect_removed_service/2` inside its own transaction, so the selection
  ends in the same commit the relay does. Without it the only thing that
  cleared `selected_service_id` was the foreign key's `ON DELETE SET NULL`,
  which fires when the *row* goes rather than when the service is withdrawn —
  and a row cleared that way disagrees with a stream that still names the
  relay, which is the one thing a disposable cache may never do.

  ## Host normalisation, and where it stops

  `set_allowlist/3` hands each host to
  `Sixnet.Overlay.Egress.Allowlist.normalise_pattern/1`, the writer's half of
  the matcher: it ASCII case-folds, strips the one root dot a resolver-shaped
  name may carry, and refuses anything that normalises to a shape the matcher
  could never act on — so `"API.Stripe.com."` and `"api.stripe.com"` are one
  entry and cannot be two answers, and a pattern that could match nothing is
  `{:error, :invalid_host}` rather than a decision the org never made. A
  bracketed IPv6 entry (`[2001:db8::1]`) is unwrapped to the literal it names.
  De-duplication of what survives is this module's, since it is the whole list
  it holds. Storing and matching share one normaliser so an entry cannot be
  written in a shape the matcher then reads dead.

  Whether a *resolved address* is a legitimate destination — a private range, a
  metadata address — is design §6's hygiene rule and belongs to the relay (Go),
  not here.

  ## Authorization is the facade's

  Nothing here asks whether the actor may decide this, and that is deliberate
  rather than owed: `Sixnet.Overlay.select_egress_service/3` and
  `set_egress_allowlist/3` check `:overlay_manage` against the organization
  they name, `Sixnet.Overlay.egress_for/2` checks `:overlay_read`, and
  `deselect_removed_service/2` is a consequence rather than a decision — it
  runs inside `Sixnet.Overlay.Services.remove/3`, which can be reached from
  a revocation in a different tenant. `Sixnet.Overlay`'s moduledoc says why
  the check lives at the door and not in the writer, and lists which writers
  here are cascades.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Egress.Allowlist
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.OrgEgressEvent
  alias Sixnet.Overlay.OrgEgressReducer
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  @doc """
  Points an organization's egress at one approved relay, or at none.

  `service_id` names an approved `:egress` service declared in this
  organization; `nil` deselects. Anything else is
  `{:error, :service_not_selectable}`.

  The read that decides that happens **under the organization's ledger lock**,
  inside the transaction the event is appended in. Outside it, a relay could be
  approved, read here, and removed again before the append landed — and the
  selection would name a service that was already gone.
  """
  @spec select_service(term(), Network.ref(), Ecto.UUID.t() | nil) ::
          {:ok, OrgEgress.t()} | {:error, term()}
  def select_service(actor, %{id: org_id}, service_id) do
    AfterCommit.transact(fn ->
      with :ok <- lock_org(org_id),
           :ok <- selectable(service_id, org_id) do
        append(actor, org_id, [
          %{kind: "service_selected", payload: %{"service_id" => service_id}}
        ])
      end
    end)
  end

  @doc """
  Replaces the hosts an organization's egress traffic may reach.

  The whole list, every time: `hosts` is what the allowlist becomes, not what
  is added to it. `[]` means reach nothing, which is a decision and not an
  absence.

  Each host is normalised — see the moduledoc — and a host that does not
  normalise to a pattern the matcher could act on is `{:error, :invalid_host}`
  for the whole call: a partially written allowlist is a worse answer than a
  refused one.
  """
  @spec set_allowlist(term(), Network.ref(), [String.t()]) ::
          {:ok, OrgEgress.t()} | {:error, term()}
  def set_allowlist(actor, %{id: org_id}, hosts) when is_list(hosts) do
    with {:ok, normalised} <- normalise_hosts(hosts) do
      append(actor, org_id, [
        %{kind: "allowlist_changed", payload: %{"allowed_hosts" => normalised}}
      ])
    end
  end

  @doc """
  One organization's egress policy, as the rest of the overlay reads it.

  An organization that has decided nothing has no row, and **no row is
  deny-all and no selection** — not "not configured yet". The struct this
  hands back says so in its columns: `selected_service_id` is `nil`, so no case
  gets an egress reach grant, and `allowed_hosts` is `[]`, so nothing is
  reachable. A caller never has to know which of the two shapes it is holding.
  """
  @spec get(Ecto.UUID.t()) :: OrgEgress.t()
  def get(org_id) do
    Repo.get_by(OrgEgress, organization_id: org_id) || %OrgEgress{organization_id: org_id}
  end

  @doc """
  The relay an organization's own requests leave through: its selected
  service's id, while that service is still an approved `:egress` listener —
  or `nil`, which is this app's own address.

  Read live on every call, like everything else that decides where traffic
  goes: `Sixnet.Overlay.Services.remove/3` deselects a removed service in
  the same transaction, and a selection that outlived its approval must not
  keep routing.
  """
  @spec exit(Ecto.UUID.t()) :: Ecto.UUID.t() | nil
  def exit(org_id) do
    Repo.one(
      from(org_egress in OrgEgress,
        join: service in NodeService,
        on: service.id == org_egress.selected_service_id,
        where: org_egress.organization_id == ^org_id,
        where: service.kind == :egress and service.status == :approved,
        select: service.id
      )
    )
  end

  @doc false
  # The selection half of design §8 invariant 4: a withdrawn decision takes what
  # rested on it, in the same transaction. Called from
  # `Sixnet.Overlay.Services.remove/3` — and so, one level up, from
  # `Sixnet.Overlay.Grants.deactivate/3` and `Sixnet.Overlay.Nodes.revoke/3`,
  # which remove services of their own.
  #
  # One read: `org_egress` holds one row per organization and a service belongs
  # to one organization, so at most one row can be pointing here.
  #
  # The lock comes FIRST and it is taken whether or not the read finds
  # anything. The organization is the service's, so this call knows which lock
  # it needs before it knows whether it has work — and a read that decides
  # "nothing to do" outside the lock is a check-then-act: `select_service/3`
  # could commit a selection naming this very relay in the window between the
  # read and the removal committing, and the selection would outlive the
  # service. Taking it unconditionally also means every writer of this ledger
  # takes its org lock at the same point in the order, which is what makes the
  # order in `Sixnet.Overlay`'s moduledoc a rule rather than a description.
  #
  # The `case` below has no clause for a row whose `organization_id` is not the
  # service's, and that is deliberate rather than an oversight. A service
  # belongs to exactly one organization and `org_egress` holds one row per
  # organization, so an `org_egress` row selecting THIS service while naming a
  # DIFFERENT tenant is a database that has already broken a foreign key
  # (`org_egress.selected_service_id → node_services.id`) and its own
  # single-tenant arithmetic. Coding a clause for it would mean choosing what
  # to do about a database nobody can reason about — silently skip, and the
  # other tenant keeps routing through a relay that is gone; deselect it, and
  # this call writes into a tenant it was never authorized for. A
  # `CaseClauseError` naming the row is the honest answer, and it fails the
  # transaction that would otherwise commit on top of the corruption.
  @spec deselect_removed_service(term(), NodeService.t()) ::
          {:ok, OrgEgress.t()} | {:ok, :not_selected} | {:error, term()}
  def deselect_removed_service(actor, %NodeService{id: service_id, organization_id: org_id}) do
    AfterCommit.transact(fn ->
      with :ok <- lock_org(org_id) do
        case Repo.get_by(OrgEgress, selected_service_id: service_id) do
          nil ->
            {:ok, :not_selected}

          %OrgEgress{organization_id: ^org_id} ->
            append(actor, org_id, [%{kind: "service_selected", payload: %{"service_id" => nil}}])
        end
      end
    end)
  end

  # The ledger's own org lock, taken through `Ledger.lock_now/4` rather than as
  # a second one of this module's own: two locks for one aggregate is two lock
  # orders, and two lock orders is a deadlock waiting for load. `append/5`
  # takes it again below, and advisory transaction locks are re-entrant.
  defp lock_org(org_id) do
    Ledger.lock_now(OrgEgressEvent.ledger_spec(), org_id, Repo, organization_id: org_id)
  end

  @doc """
  Whether the service the organization's selection already names may be named
  again: `:ok`, or `{:error, :service_not_selectable}` for a relay on a node
  that is in the organization by a link. It writes nothing and takes no lock.

  For the door that finds it has nothing to write because the selection
  already names the service. A node that is in an organization by a link takes
  no service there (docs/policy.md, "Links between organisations"), so a relay
  on one is refused when it is named, the stored selection included: the
  selection stays as it is until the organization clears it or selects
  another.

  It asks that and nothing else of what `select_service/3` asks. Naming the
  selection again is otherwise the decision already made, and is answered as
  one whatever has become of the relay since.
  """
  @spec reselectable(Ecto.UUID.t() | nil, Ecto.UUID.t()) ::
          :ok | {:error, :service_not_selectable}
  def reselectable(nil, _org_id), do: :ok

  def reselectable(service_id, org_id) do
    by_a_link? =
      Repo.exists?(
        from(service in NodeService,
          join: place in NodeGrant,
          on:
            place.node_id == service.node_id and
              place.organization_id == service.organization_id and
              not is_nil(place.link_id),
          where: service.id == ^service_id,
          where: service.organization_id == ^org_id
        )
      )

    if by_a_link?, do: {:error, :service_not_selectable}, else: :ok
  end

  # Deselecting names no service, so there is nothing to check.
  defp selectable(nil, _org_id), do: :ok

  # One query naming the only selectable shape, and one refusal for everything
  # else: see the moduledoc on why the ways to fail are not told apart.
  # The node's own status is one of them — a revoked node's relay is a relay
  # nothing can leave through, whatever the service row still says. So is the
  # node's place: a node that is in the organization by a link takes no service
  # there (docs/policy.md, "Links between organisations"), and the render draws
  # no exit through one, so selecting it would be choosing no exit at all.
  defp selectable(service_id, org_id) do
    selectable? =
      Repo.exists?(
        from(service in NodeService,
          join: node in Node,
          on: node.id == service.node_id,
          left_join: by_a_link in NodeGrant,
          on:
            by_a_link.node_id == service.node_id and
              by_a_link.organization_id == service.organization_id and
              not is_nil(by_a_link.link_id),
          where: service.id == ^service_id,
          where: service.organization_id == ^org_id,
          where: service.kind == :egress,
          where: service.status == :approved,
          where: node.status == :active,
          where: is_nil(by_a_link.id)
        )
      )

    if selectable?, do: :ok, else: {:error, :service_not_selectable}
  end

  # One refusal fails the whole list — see `set_allowlist/3`. De-duplication is
  # ours because the list is: `Allowlist.normalise_pattern/1` decides one entry
  # at a time and cannot see that two of them collapsed to the same host.
  defp normalise_hosts(hosts) do
    hosts
    |> Enum.reduce_while({:ok, []}, fn host, {:ok, acc} ->
      case Allowlist.normalise_pattern(host) do
        {:ok, host} -> {:cont, {:ok, [host | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, normalised} -> {:ok, normalised |> Enum.reverse() |> Enum.uniq()}
      {:error, reason} -> {:error, reason}
    end
  end

  # The render is queued in the SAME transaction as the fact that owes it —
  # see `Sixnet.Overlay.RenderWorker.enqueue/1`.
  #
  # The nodes holding an `org_egress_selection` path here, and no others.
  # `Sixnet.Overlay.Render.world_for/6` ignores `org_egress` entirely — an
  # egress path is an ordinary reach grant and is already in the filters — and
  # `config_for/6` renders its `"egress"` block only where the node holds a
  # live path of that basis to the selected relay. So a node with no such path
  # renders byte-identical documents either side of both events here, and
  # queueing it would spend a render to conclude `:unchanged`.
  #
  # Live paths to ANY relay, not only the newly selected one: a selection
  # moving from one relay to another has to reach the nodes that were leaving
  # through the old one, and nothing revokes their paths — the config's
  # `"egress"` simply stops naming a relay they no longer select. Reading it
  # after the append is what makes both ends of that move one set.
  #
  # A node granted an address but holding no path yet is reached by the grant
  # of that path, which queues its own render. There is no window: the
  # document does not mention egress until the path exists.
  defp append(actor, org_id, events) do
    AfterCommit.transact(fn ->
      with {:ok, _appended, egress} <-
             Ledger.append_now_projected(
               Repo,
               OrgEgressEvent.ledger_spec(),
               org_id,
               actor,
               events,
               organization_id: org_id
             ),
           {:ok, _renders} <- RenderWorker.enqueue(egress_nodes(org_id)) do
        ResourceChanges.announce(org_id, "org_egress", nil)
        {:ok, egress}
      end
    end)
  end

  # The live paths only: a revoked one renders no egress block and its own
  # revocation already queued the render that said so.
  defp egress_nodes(org_id) do
    Repo.all(
      from(reach in ReachGrant,
        where: reach.organization_id == ^org_id,
        where: reach.basis == :org_egress_selection,
        where: reach.status == :active,
        distinct: true,
        select: reach.grantee_node_id
      )
    )
  end

  @doc false
  # The projection AND the rebuild. Folds the whole stream and writes the
  # `org_egress` row it describes, so the row is always a cache of its stream
  # and never an independent opinion.
  #
  # Two arguments where the sibling projections take three: the subject IS the
  # organization, so there is no second id to narrow the stream by.
  #
  # Unlike its siblings this cannot refuse an empty stream through its
  # changeset — `organization_id` comes from the subject rather than from the
  # fold, so it is always present. Nothing hands it one: an append has the
  # events it just wrote, and `Sixnet.Ledger.rebuild/3` refuses an empty
  # stream before it calls this.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t()) :: {:ok, OrgEgress.t()} | {:error, term()}
  def project(repo, org_id) do
    state =
      OrgEgressEvent.ledger_spec()
      |> Ledger.stream(org_id, repo, organization_id: org_id)
      |> OrgEgressReducer.reduce()

    attrs = %{
      organization_id: org_id,
      selected_service_id: state.selected_service_id,
      allowed_hosts: state.allowed_hosts
    }

    egress = repo.get_by(OrgEgress, organization_id: org_id) || %OrgEgress{}

    egress
    |> OrgEgress.changeset(attrs)
    |> repo.insert_or_update()
  end
end
