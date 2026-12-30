defmodule Sixnet.Overlay.Services do
  @moduledoc """
  The only writer of `node_services`.

  A service is a **declared listener of a fixed kind on a declared port**.
  Undeclared ports do not exist to the network (design §1), and there is no
  generic "grant access to this machine": the target of a reach grant is always
  one of these rows (design §8).

  Every entry point appends to `node_service_events` and lets the ledger's
  projection write the row. Nothing here updates a projection column directly:
  a repair is `mix ledger.rebuild --ledger overlay_node_services`, never an
  `UPDATE`.

  `remove/3` writes two streams more: a service that is gone is upstream of
  every path that pointed at it, and design §8 invariant 4 says a withdrawn
  decision takes its paths in the **same transaction**. So it appends `revoked`
  to each of those reach grants through `Sixnet.Overlay.ReachGrants`, which
  is still their only writer — and, when the organization's egress was pointed
  at this very relay, `service_selected nil` through
  `Sixnet.Overlay.EgressSelection`, which is still the only writer of
  `org_egress`.

  ## Where a service may exist

  In an organization the node holds a grant in, and nowhere else. That is the
  composite foreign key `(node_id, organization_id) → node_grants`, and it is
  the database's answer rather than this module's: a declaration into a tenant
  the node has no address in comes back `{:error, changeset}` from the
  projection, with the constraint named.

  ## And on a node that is still there

  Revocation is terminal, and it is terminal in every organization at once
  (`Sixnet.Overlay.Nodes.revoke/3`). So `declare/3` and `approve/3` both
  refuse a node that is not `:active` — `{:error, :node_not_active}` — read
  from the row rather than from the struct the caller is holding, which may
  have been enrolled long enough ago to be wrong. Without it, re-approving a
  service on a revoked node would hand the platform gateway a path back to a
  machine somebody has already taken away.

  `approve/3` also refuses a `:removed` service, `{:error, :service_removed}`:
  re-entry is `declare_or_reenter/3` then `approve/3`, on the same stream, so
  that the event that put the listener back is written down rather than
  inferred from an approval with no declaration under it.
  """

  import Ecto.Query

  require Logger

  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.Network
  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.ComputerNodes
  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.EgressSelection
  alias Sixnet.Overlay.FarEndsWorker
  alias Sixnet.Overlay.FirstClient
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.LeftOut
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.NodeServiceReducer
  alias Sixnet.Overlay.OrgEgressEvent
  alias Sixnet.Overlay.OwnerReach
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.ServiceKind
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  # Who may declare which kind is `Sixnet.Overlay.Kinds`'s table, column
  # `owners`; the three lists here are that column read by owner.
  #
  # Service declarations are typed (design §10). A case node may declare
  # `preview` services only, to ports the node did not itself open; it must
  # never publish its own proxy, API or management ports, and `db` and `egress`
  # are server-node kinds. The node runs INSIDE the sandbox the agent
  # controls, so this refusal is on the mothership where the agent cannot
  # reach it — never in the node binary.
  @case_runtime_kinds Kinds.declared_by(:runtime)

  # A `db` target and an egress relay are things an operator runs on a server
  # the organization owns. A preview is a case runtime's, and belongs to one.
  # `gateway` is here because the platform's own listener runs on a machine
  # too — the machine's tenancy is what narrows it further, below. `ssh` is
  # the Desk binding's and `desk` the host's door (`declare_machine_service/3`,
  # `Sixnet.Sessions.Door`): reached by the machine's designated operators
  # alone (`Sixnet.Overlay.OperatorReach`), never the platform's gateway.
  # `vmrunner` is a computer runner's door on its host's node, narrowed below
  # to a registered runner's node in the platform organization (T-642 D3, X5)
  # and a tenant's own server in the tenant's network (`registered_runner/2`).
  # `site_runtime` is in none of these lists on purpose, so nobody declares
  # one. Its only writer is `place_site_runtime/2`, which takes neither a node
  # nor a port.
  @machine_kinds Kinds.declared_by(:machine)
  @site_runtime_port Kinds.port(:site_runtime)

  # A laptop publishes its own listeners and nothing else: it is the thing
  # being reached, not a route to anything behind it. All three are reachable
  # from the same person's other machines (`Sixnet.Overlay.OwnerReach`);
  # `ssh` and `desk` from those alone, never the platform's gateway.
  @user_kinds Kinds.declared_by(:user)

  @doc """
  The kinds a person may declare on their own machine, through the
  mothership: what `Sixnet.Overlay.OwnerReach` opens to that person's other
  machines. Wider than what the machine's heartbeat may claim.
  """
  @spec user_kinds() :: [atom()]
  def user_kinds, do: @user_kinds

  # The kinds no client declares: the platform's gateway, a computer runner's
  # door and a network's Sites computer.
  @server_kinds Kinds.server_placed()

  @doc """
  The kinds no client may declare. One is never re-kinded into anything else.
  A runner's door on a tenant's own server is declared by that server's
  heartbeat and approved by the tenant; the others the server alone places.
  """
  @spec server_kinds() :: [atom()]
  def server_kinds, do: @server_kinds

  @doc """
  The service a `service_id` names, or `{:error, :unknown_service}`.

  The read `Sixnet.Overlay.grant_reach/2` authorizes against: a path's
  tenant is the service's, so the door has to hold the row before it can ask
  whether this actor may decide anything about it. It answers a `removed`
  service like any other — whether a withdrawn listener may still be pointed
  at is `Sixnet.Overlay.ReachGrants.grant/2`'s question, and it is asked
  after the actor has been let through the door.
  """
  @spec fetch(Ecto.UUID.t()) :: {:ok, NodeService.t()} | {:error, :unknown_service}
  def fetch(service_id) do
    case Repo.get(NodeService, service_id) do
      nil -> {:error, :unknown_service}
      %NodeService{} = service -> {:ok, service}
    end
  end

  @doc """
  The live service — declared or approved — on a port of a node in an
  organization, or `{:error, :service_not_found}`. A withdrawn one is not
  found: there is nothing left on that port to withdraw.
  """
  @spec live_on_port(Ecto.UUID.t(), Ecto.UUID.t(), pos_integer()) ::
          {:ok, NodeService.t()} | {:error, :service_not_found}
  def live_on_port(node_id, org_id, port) do
    NodeService
    |> where([service], service.node_id == ^node_id and service.organization_id == ^org_id)
    |> where([service], service.port == ^port and service.status != :removed)
    |> Repo.one()
    |> case do
      nil -> {:error, :service_not_found}
      %NodeService{} = service -> {:ok, service}
    end
  end

  @doc "An organization's node services, newest first, node preloaded."
  @spec list(Ecto.UUID.t()) :: [NodeService.t()]
  def list(org_id) do
    NodeService
    |> where([service], service.organization_id == ^org_id)
    |> order_by([service], desc: service.inserted_at)
    |> preload(:node)
    |> Repo.all()
    |> NodeClaims.with_nodes_seen(org_id)
  end

  @doc """
  How many of an organization's services are declared and not yet decided on —
  the number the console's nav badge shows.
  """
  @spec count_declared(Ecto.UUID.t()) :: non_neg_integer()
  def count_declared(org_id) do
    NodeService
    |> where([service], service.organization_id == ^org_id and service.status == :declared)
    |> Repo.aggregate(:count)
  end

  @typedoc "What a person deciding on a waiting runner's door needs to know."
  @type waiting_door :: %{
          registered: boolean(),
          removed: %{at: DateTime.t(), by: Subject.t() | nil, agent: boolean()} | nil
        }

  @doc """
  The organization's `vmrunner` services that wait for a person, by id: whether
  the node may still be a runner there, so that `approve/3` would admit it,
  and the latest `removed`, which is what a returned one waits after. `by` is
  the person who removed it, or whom an agent removed it for (`agent`), and
  `nil` when it was neither.
  """
  @spec waiting_runner_doors(Ecto.UUID.t()) :: %{Ecto.UUID.t() => waiting_door()}
  def waiting_runner_doors(org_id) do
    NodeService
    |> where([service], service.organization_id == ^org_id)
    |> where(^FirstClient.where_runner())
    |> where([service], service.status == :declared)
    |> preload(:node)
    |> Repo.all()
    |> NodeClaims.with_nodes_seen(org_id)
    |> Map.new(fn service ->
      {service.id,
       %{
         registered: registered_runner(service.node, service) == :ok,
         removed: service.id |> latest_removed() |> removed_by()
       }}
    end)
  end

  @doc "The latest `removed` event of a service, or `nil` for one never removed."
  @spec latest_removed(Ecto.UUID.t()) :: %NodeServiceEvent{} | nil
  def latest_removed(service_id) do
    NodeServiceEvent
    |> where([event], event.node_service_id == ^service_id and event.kind == "removed")
    |> order_by([event], desc: event.seq)
    |> limit(1)
    |> Repo.one()
  end

  @person_kinds ~w(user admin)
  @agent_kinds ~w(llm_on_behalf_of_user llm_on_behalf_of_admin)

  defp removed_by(nil), do: nil

  defp removed_by(%NodeServiceEvent{actor_kind: kind, actor_subject_id: user_id} = removed)
       when kind in @person_kinds or kind in @agent_kinds do
    %{at: removed.occurred_at, by: Repo.get(Subject, user_id), agent: kind in @agent_kinds}
  end

  defp removed_by(%NodeServiceEvent{} = removed),
    do: %{at: removed.occurred_at, by: nil, agent: false}

  @doc """
  Places the `site_runtime` service on the organization's dedicated Sites
  computer, and answers it as it stands.

  The one door that writes the kind, and the caller names only the
  organization: the node is `Sixnet.Overlay.ComputerNodes.site_runtime/1`'s,
  `{:error, :starting}` until it has joined, and the port is fixed. Declared,
  approved and given the gateway's path in one transaction.

  It places once. A service already standing is returned and nothing is
  written. One that was removed stays removed, `{:error, :service_removed}`: a
  new computer gets a new node, and that one its own service. A port another
  service holds, or ever held, is `{:error, {:port_taken, %{kind: kind}}}`.

  The node and its grant are read under the `node_service_events` lock, which
  ending either also takes.
  """
  @spec place_site_runtime(Ecto.UUID.t(), Actor.t()) ::
          {:ok, NodeService.t()} | {:error, term()}
  def place_site_runtime(org_id, actor \\ Actor.system(:site_runtime)) do
    AfterCommit.transact(fn ->
      with :ok <- Grants.lock_org(NodeServiceEvent, org_id),
           {:ok, node} <- ComputerNodes.site_runtime(org_id) do
        case existing_on_port(node, org_id, @site_runtime_port) do
          nil ->
            attrs = %{kind: :site_runtime, port: @site_runtime_port, destination: nil}

            with {:ok, service} <- declare_listener(actor, node, org_id, attrs),
                 do: append_approval(actor, service, "the network's dedicated Sites computer")

          %NodeService{kind: :site_runtime, status: :approved} = service ->
            {:ok, service}

          %NodeService{kind: :site_runtime} ->
            {:error, :service_removed}

          %NodeService{kind: held} ->
            {:error, {:port_taken, %{kind: held}}}
        end
      end
    end)
  end

  @doc """
  The organization's Sites service while a connection may be made to it:
  approved, on the dedicated computer's node, with a live path from the
  organization's own gateway. Otherwise `{:error, :starting}`.

  Ask before every connection. The gateway may hold an older config than what
  this reads.
  """
  @spec site_runtime_service(Ecto.UUID.t()) :: {:ok, NodeService.t()} | {:error, :starting}
  def site_runtime_service(org_id) do
    with {:ok, node} <- ComputerNodes.site_runtime(org_id),
         %NodeService{kind: :site_runtime, status: :approved} = service <-
           existing_on_port(node, org_id, @site_runtime_port),
         %NodeService{node_id: gateway_id} <- Grants.gateway_service(org_id),
         true <- gateway_path?(org_id, gateway_id, service.id) do
      {:ok, service}
    else
      _unavailable -> {:error, :starting}
    end
  end

  defp gateway_path?(org_id, gateway_id, service_id) do
    Repo.exists?(
      from(path in ReachGrant,
        join: grant in NodeGrant,
        on:
          grant.node_id == path.grantee_node_id and grant.organization_id == path.organization_id,
        join: node in Node,
        on: node.id == grant.node_id,
        where: path.organization_id == ^org_id and path.service_id == ^service_id,
        where: path.grantee_node_id == ^gateway_id,
        where: path.status == :active and path.basis == :platform_default,
        where: is_nil(path.expires_at),
        where: node.status == :active and grant.status == :active
      )
    )
  end

  @doc """
  Declares a listener on a node, and returns the row the projection wrote.

  `attrs` names the `:organization_id` the service is declared in, its `:kind`,
  its `:port` and its `:destination` — the `host:port` on the node's own LAN a
  `db` or `preview` forwards to. That only `db` and `preview` carry a
  destination is documentary here: the writer records whatever `:destination` it
  is handed and does NOT refuse one on a kind that should have none. TODO:
  enforce destination-only-for-`db`/`preview`.

  The kind must be one the node's owner may declare: `{:error,
  :kind_not_allowed_for_owner}` otherwise, refused before anything is appended.
  `:gateway` is narrower still — it belongs to the platform's own machine, and
  a node whose machine is a customer's is `{:error, :gateway_not_platform_owned}`.
  `:vmrunner` is narrower again: in the platform organization only on a
  configured runner's host node (`Sixnet.Overlay.ComputerRunners`) whose
  machine is the platform's, in a tenant's network only on a server that
  network owns and that is no computer's guest, and otherwise
  `{:error, :runner_not_registered}`.
  A revoked node declares nothing at all: `{:error, :node_not_active}`. Nor
  does a node that is in the organization by a link, with the same answer: it
  takes no service there (`active_node/2`). That is asked again under the
  ledger's organization lock, which a place that changes hands holds
  (`Sixnet.Overlay.Grants`).
  A node the organization has not granted an address to is refused by the
  database, as `{:error, changeset}` on `:node_id`.
  """
  @spec declare(term(), Node.t(), map()) :: {:ok, NodeService.t()} | {:error, term()}
  def declare(actor, %Node{} = node, attrs) do
    # Before the transaction, for a caller that goes on after the refusal in
    # one of its own; the one below ends it.
    with {:ok, node} <- declaring(node, attrs) do
      AfterCommit.transact(fn ->
        with :ok <- Grants.lock_org(NodeServiceEvent, attrs.organization_id),
             {:ok, _still} <- active_node(node.id, attrs.organization_id) do
          declare_listener(actor, node, attrs.organization_id, attrs)
        end
      end)
    end
  end

  defp declare_listener(actor, node, org_id, attrs) do
    append(actor, UUIDv7.generate(), org_id, [
      %{kind: "declared", payload: declared_payload(node, org_id, attrs)}
    ])
  end

  # What `declare/3` and a re-entry both ask of the node, read fresh: that it is
  # still there, and that its owner may declare this kind at all, here.
  @doc """
  Whether `declare/3` would refuse this declaration for what the node is:
  `:ok`, or the refusal it would give. It writes nothing.

  For a caller with something to write before it declares, which is to be
  refused before that and not after
  (`Sixnet.Overlay.Platform.place_gateway/3`). It does not ask whether the
  node holds an address in the organization, which is the database's to say
  when the declaration is written.
  """
  @spec declarable(Node.t(), map()) :: :ok | {:error, term()}
  def declarable(%Node{} = node, attrs) do
    with {:ok, _node} <- declaring(node, attrs), do: :ok
  end

  defp declaring(%Node{id: node_id}, %{kind: kind, organization_id: org_id} = attrs) do
    with :ok <- takes_services(attrs),
         {:ok, node} <- active_node(node_id, org_id),
         :ok <- allowed_kind(node, placed_as(attrs)),
         :ok <- platform_owned_gateway(node, kind),
         :ok <- registered_runner(node, attrs),
         :ok <- tenants_own_server(node, attrs) do
      {:ok, node}
    end
  end

  # A tenant's own kind (`Sixnet.Overlay.ServiceKind`) comes with its
  # definition, and is declared where the kind among the nine with its reach
  # may be: an `open` one where `api` is, an `owner` one where `ssh` is. A
  # `gateway` one goes where a tenant's own runner's door does and nowhere
  # else: on a server the network owns that is no computer's, never a
  # person's device or a case runtime's node. A word with no row that comes
  # with no definition is in no owner's list, and is declared nowhere.
  defp placed_as(%{definition: %ServiceKind{} = definition}), do: ServiceKind.twin(definition)
  defp placed_as(%{kind: kind}), do: kind

  defp tenants_own_server(%Node{} = node, %{
         definition: %ServiceKind{reach: :gateway},
         organization_id: org_id
       }) do
    if tenant_runner?(node, org_id), do: :ok, else: {:error, :kind_not_allowed_for_owner}
  end

  defp tenants_own_server(%Node{}, _attrs), do: :ok

  # A retired kind takes no new service, and a withdrawn one of it is not
  # entered again. One that stands never comes this way.
  defp takes_services(%{definition: %ServiceKind{retired_at: at}}) when not is_nil(at),
    do: {:error, :kind_retired}

  defp takes_services(_attrs), do: :ok

  @doc """
  Declares a listener on a port, idempotently: the listener a port already
  names, a withdrawn one put back, or a fresh one.

  `attrs` is `declare/3`'s. Three outcomes, by what the port of this node in
  this organization holds:

    * a **live** service (declared or approved): returned untouched — no
      second `declared`, no second row. Its kind and destination stay as first
      declared, whatever `attrs` says: a declaration that keeps the port is the
      same listener, and repurposing a port is not something a repeated
      declaration gets to do (`remove/3` retires it first). A caller that cares
      which kind it got back compares. The one thing a repeat may move is the
      Desk install a door records: a live `desk` that another install now
      declares (a non-nil `:desk_machine_id`) gets a fresh
      `declared` naming it, so its next door replaces this one and the
      install that left it does not (T-135). That `declared` takes the
      service back to `declared`, and the caller's approval, idempotent,
      approves it again in the same transaction.
    * a **removed** service of the same kind: re-entered on its OWN stream
      with a fresh `declared`. `UNIQUE (node_id, organization_id, port)` is
      not partial, so the withdrawn row still holds the port and a second
      service on it would collide; the reducer re-opens a `removed` service on
      a later `declared`, which is also what lets every path to it reopen on
      its original stream when it is approved again. The node is checked as
      `declare/3` checks it.
    * a **removed** service of another kind: `{:error, {:port_taken, %{kind:
      held, withdrawn: true}}}`, and nothing is appended — unless `opts` says
      `rekind: :listener`. That is the one declaration evidence outranks: the
      process that has just bound the port and listens on it (a Desk core's
      door, `Sixnet.Sessions.Door`). It re-enters the withdrawn row as its
      own kind, and the `declared` records `rekinded_from`, so the history
      says the row changed kind and why. A live row of another kind is never
      re-kinded, nor is one of `server_kinds/0`, live or withdrawn, nor one
      of a word this release has no row for that carries no answers of its
      own. A withdrawn row of a kind its tenant defined is re-kinded as one of
      a client's kinds is, whether or not the kind has been retired since
      (`Sixnet.Overlay.Kinds.rekindable?/1`): retired, it is entered again as
      nothing else. A row's kind is part of what it is:
      a withdrawn listener's owner may come back to its port — a Desk core
      that stopped, its door withdrawn, starts again — and finds it as it
      left it, not re-entered as whatever somebody allowed meanwhile (T-241).
    * a `site_runtime`, live or removed: `{:error, {:port_taken, %{kind:
      :site_runtime}}}`, whatever `attrs` and `opts` say. Only
      `place_site_runtime/2` decides about that one.
    * **nothing**: `declare/3`.

  The port is read under the `node_service_events` org lock, which every
  `declared` append also takes before it inserts. So two declarations of one
  fresh port serialize — the second reads the first's row — rather than both
  reading nothing and racing to the unique index, whose loser would otherwise
  poison whatever transaction it was called in.
  """
  @spec declare_or_reenter(term(), Node.t(), map(), [{:rekind, :listener}]) ::
          {:ok, NodeService.t()} | {:error, term()}
  def declare_or_reenter(
        actor,
        %Node{} = node,
        %{organization_id: org_id, kind: kind, port: port} = attrs,
        opts \\ []
      ) do
    AfterCommit.transact(fn ->
      with :ok <- Grants.lock_org(NodeServiceEvent, org_id),
           :ok <- lock_install_links(kind, node.id, org_id) do
        on_port = existing_on_port(node, org_id, port)

        # The Sites computer's service first: it keeps its port, live or
        # withdrawn (`Sixnet.Overlay.FirstClient`).
        case {FirstClient.placed?(on_port), on_port} do
          {true, %NodeService{kind: placed}} ->
            {:error, {:port_taken, %{kind: placed}}}

          {false, %NodeService{status: :removed, kind: ^kind, id: service_id}} ->
            reenter(actor, node, service_id, attrs)

          {false, %NodeService{status: :removed, kind: held, id: service_id} = withdrawn} ->
            if Keyword.get(opts, :rekind) == :listener and Kinds.rekindable?(withdrawn),
              do: reenter(actor, node, service_id, Map.put(attrs, :rekinded_from, held)),
              else: {:error, {:port_taken, %{kind: held, withdrawn: true}}}

          {false, %NodeService{} = live} ->
            if FirstClient.taken_over?(live, attrs) and may_reclaim?(node, attrs),
              do: reenter(actor, node, live.id, attrs),
              else: {:ok, live}

          {false, nil} ->
            declare(actor, node, attrs)
        end
      end
    end)
  end

  # Whether this install may take its predecessor's service is the client's
  # to decide before it declares: the record of which install is linked to
  # which person is the client's, not the network's.
  defp may_reclaim?(%Node{}, _attrs), do: true

  defp reenter(actor, %Node{} = node, service_id, %{organization_id: org_id} = attrs) do
    with {:ok, node} <- declaring(node, attrs) do
      append(actor, service_id, org_id, [
        %{kind: "declared", payload: declared_payload(node, org_id, attrs)}
      ])
    end
  end

  @doc """
  Declares a listener on an organisation machine's node and approves it, for
  the server to call when a Desk host is bound to the machine
  (`Sixnet.Sessions.Bindings`): `declare_machine_service(machine, :ssh, 22)`.

  The platform's decision rather than a person's, so there is no `%Actor{}`:
  the binding was authorised by the operator relation before it got here, and
  what this records is that the bound machine serves `ssh` to its operators.
  The actor is the binding itself.

  Idempotent through `declare_or_reenter/3`: the live listener a port already
  names, a withdrawn one put back, or a fresh one — and approved in the same
  transaction unless it already is, which is what makes the operators' paths
  derivable (`Sixnet.Overlay.OperatorReach.for_service/3`). A machine with
  no active node is `{:error, :no_node}`; a port already holding a live
  listener of another kind is `{:error, {:port_taken, %{kind: kind}}}`.

  When the bound host's door is the one declaring (`Sixnet.Sessions.Door`),
  `opts` names its Desk install, `desk_machine_id:`, recorded on the
  `declared` so its next door replaces this one (`withdraw_earlier_doors/3`),
  and says `rekind: :listener`, as `declare_or_reenter/4` reads it.
  """
  @spec declare_machine_service(Subject.t(), atom(), pos_integer(), keyword()) ::
          {:ok, NodeService.t()} | {:error, term()}
  def declare_machine_service(
        %Subject{kind: "machine", id: machine_id, organization_id: org_id},
        kind,
        port,
        opts \\ []
      )
      when kind in @machine_kinds do
    case machine_node(machine_id) do
      nil ->
        {:error, :no_node}

      %Node{} = node ->
        actor = Actor.system(:desk_binding)

        AfterCommit.transact(fn ->
          with {:ok, service} <-
                 declare_or_reenter(
                   actor,
                   node,
                   %{
                     organization_id: org_id,
                     kind: kind,
                     port: port,
                     desk_machine_id: Keyword.get(opts, :desk_machine_id)
                   },
                   Keyword.take(opts, [:rekind])
                 ),
               :ok <- declared_kind(service, kind) do
            approve_declared(actor, service)
          end
        end)
    end
  end

  @doc """
  Withdraws the live `desk` service on `port` of `node` in an organization,
  for a Desk core closing its door (`Sixnet.Sessions.Door.withdraw/4`):
  through `remove/3`, every path to it in the same transaction. Read under
  the organization's lock, so a sibling install's declaration of the same
  port is either before it or after it.

  Only `desk_machine_id`'s own door: one another install declared since —
  a sibling that bound the port as this core let it go — is not this core's
  to withdraw, and is `{:error, :service_not_found}`, as nothing live on the
  port is. A door that records no install (declared before installs were
  recorded) is withdrawn. A port holding another kind is
  `{:error, {:kind_mismatch, %{kind: held}}}`, and is left alone.
  """
  @spec remove_door(term(), Node.t(), Ecto.UUID.t(), pos_integer(), Ecto.UUID.t() | nil) ::
          {:ok, NodeService.t()} | {:error, term()}
  def remove_door(actor, %Node{id: node_id}, org_id, port, desk_machine_id) do
    AfterCommit.transact(fn ->
      with :ok <- Grants.lock_org(NodeServiceEvent, org_id),
           {:ok, service} <- live_on_port(node_id, org_id, port),
           :ok <- door_kind(service),
           :ok <- declared_by(service, desk_machine_id) do
        remove(actor, service, "its Desk core closed the door")
      end
    end)
  end

  defp door_kind(%NodeService{kind: held} = service),
    do: if(FirstClient.door?(service), do: :ok, else: {:error, {:kind_mismatch, %{kind: held}}})

  defp declared_by(%NodeService{desk_machine_id: nil}, _desk_machine_id), do: :ok
  defp declared_by(%NodeService{desk_machine_id: id}, id), do: :ok
  defp declared_by(%NodeService{}, _another), do: {:error, :service_not_found}

  @doc """
  Withdraws the doors a Desk install declared before `door` on `door`'s node in
  its organization: every live `desk` service there whose latest `declared`
  named `desk_machine_id`, but `door` itself. A core that crashed never
  withdrew its door, so the next one it opens replaces it, and a stale port
  never outlives the install's next start (T-135).

  Only the install's own: two Desk cores may share a node, and a sibling's
  door is live however stale it looks from here. A service no install
  declared, or one declared before installs were recorded, is left alone; an
  install of `nil` withdraws nothing. Run inside the declaring transaction,
  which holds the organization's `node_service_events` lock; a withdrawal
  that fails rolls the whole declaration back, and the door is refused.
  """
  @spec withdraw_earlier_doors(term(), NodeService.t(), Ecto.UUID.t() | nil) ::
          {:ok, [NodeService.t()]} | {:error, term()}
  def withdraw_earlier_doors(_actor, %NodeService{}, nil), do: {:ok, []}

  def withdraw_earlier_doors(actor, %NodeService{kind: :desk} = door, desk_machine_id) do
    NodeService
    |> where([service], service.node_id == ^door.node_id)
    |> where([service], service.organization_id == ^door.organization_id)
    |> where(^FirstClient.where_door())
    |> where([service], service.status != :removed)
    |> where([service], service.desk_machine_id == ^desk_machine_id and service.id != ^door.id)
    |> Repo.all()
    |> Enum.reduce_while({:ok, []}, fn earlier, {:ok, withdrawn} ->
      case remove(actor, earlier, "replaced by its Desk's door on port #{door.port}") do
        {:ok, earlier} -> {:cont, {:ok, [earlier | withdrawn]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  The live `desk` services on a port other than `door_port`, oldest first, node
  preloaded: the doors no released Desk core listens on, for an operator to
  review before `withdraw_stale_door/2` (T-135). A released core binds its
  door on one port alone (`DOOR_PORT` in `desk/core/src/door.rs`), so one
  elsewhere was opened on an ephemeral port by a proof harness, and stayed
  approved after it stopped. A `desk` someone declared by hand on another
  port (`net_service_declare`) is listed too: the review is what tells the
  two apart. Reads only.
  """
  @spec stale_doors(pos_integer()) :: [NodeService.t()]
  def stale_doors(door_port) do
    NodeService
    |> where(^FirstClient.where_door())
    |> where([service], service.status != :removed)
    |> where([service], service.port != ^door_port)
    |> order_by([service], asc: service.inserted_at, asc: service.id)
    |> preload(:node)
    |> Repo.all()
  end

  @doc """
  Withdraws one service `stale_doors/1` lists, through `remove/3`, as an
  operator: read again under its organization's lock, so a service no longer
  stale when this runs — withdrawn, or not a `desk` off `door_port` — is
  `{:error, :not_stale}` and nothing is appended.
  """
  @spec withdraw_stale_door(Ecto.UUID.t(), pos_integer()) ::
          {:ok, NodeService.t()} | {:error, term()}
  def withdraw_stale_door(service_id, door_port) do
    AfterCommit.transact(fn ->
      with {:ok, %NodeService{organization_id: org_id}} <- fetch(service_id),
           :ok <- Grants.lock_org(NodeServiceEvent, org_id),
           {:ok, service} <- fetch(service_id),
           :ok <- stale(service, door_port) do
        remove(
          Actor.system(:cli),
          service,
          "a stale Desk door on an ephemeral port, withdrawn by an operator"
        )
      end
    end)
  end

  defp stale(%NodeService{status: status, port: port} = service, door_port)
       when status != :removed and port != door_port,
       do: if(FirstClient.door?(service), do: :ok, else: {:error, :not_stale})

  defp stale(%NodeService{}, _door_port), do: {:error, :not_stale}

  @doc """
  Whether organization machine `machine` has an active node on 6net, which
  any door declared on it needs.
  """
  @spec on_network?(Subject.t()) :: boolean()
  def on_network?(%Subject{kind: "machine", id: machine_id}),
    do: not is_nil(machine_node(machine_id))

  defp machine_node(machine_id),
    do: :machine_id |> NodeClaims.active_nodes(machine_id) |> List.first()

  defp declared_kind(%NodeService{kind: kind}, kind), do: :ok
  defp declared_kind(%NodeService{kind: held}, _kind), do: {:error, {:port_taken, %{kind: held}}}

  defp approve_declared(_actor, %NodeService{status: :approved} = service), do: {:ok, service}

  defp approve_declared(actor, %NodeService{} = service),
    do: approve(actor, service, "declared by the Desk binding")

  # The `declared` payload a fresh declaration or a re-entry writes. The reducer
  # takes `node_id`, `organization_id` and `port` from the FIRST `declared` and
  # inherits them forever after, so on a re-entry these three are along for the
  # ride and only `kind`, `destination` and `desk_machine_id` can move — but the
  # same shape serves both writers, so there is one builder.
  defp declared_payload(%Node{} = node, organization_id, attrs) do
    %{
      "node_id" => node.id,
      "organization_id" => organization_id,
      "kind" => to_string(attrs.kind),
      "port" => attrs.port,
      "destination" => Map.get(attrs, :destination),
      "desk_machine_id" => Map.get(attrs, :desk_machine_id)
    }
    |> rekinded(attrs)
    |> answered(attrs)
  end

  # A service of a tenant's own kind carries that kind's answers from here on
  # (`Sixnet.Overlay.Kinds.copied/2`). One of the nine carries none.
  defp answered(payload, %{definition: %ServiceKind{} = definition}),
    do: Map.merge(payload, ServiceKind.answers(definition))

  defp answered(payload, _attrs), do: payload

  # Only a listener's re-entry of a withdrawn row of another kind says so.
  defp rekinded(payload, %{rekinded_from: held}),
    do: Map.put(payload, "rekinded_from", to_string(held))

  defp rekinded(payload, _attrs), do: payload

  @doc """
  Declares the listeners a node advertised in its presence heartbeat.

  The node's own door, not a person's: the caller is the node the overlay
  ingress resolved from its credential (`Sixnet.Overlay.record_presence/2`
  runs on the same authentication), so there is no `%Actor{}` and no tenant
  role. What authorizes each declaration is instead the node's *owner* — design
  §10: a case runtime's node may declare `preview` and its own `api`, a
  machine's may declare `db`, `egress` and `api`, a laptop's only `api`. A kind
  outside its owner's set — or an unrecognised word, or `gateway`, which is the
  platform's and belongs to `Sixnet.Overlay.place_gateway/3` alone and no
  node may ever mint for itself, or `ssh`, which only the person who owns the
  machine may open — is refused as `{:error, {:kind_refused, %{kind:
  kind}}}`, loudly and before anything is appended. `vmrunner` is admitted only
  where a tenant's own server advertises it in that tenant's network, where it
  waits for the tenant to approve it; the platform's runners get their doors
  from configuration, and a configured one that advertises the kind declares
  nothing and is not refused. Refused loudly rather than
  filtered out, because a compromised case probing the boundary is a thing an
  operator must be able to see, and one refused kind refuses the whole batch:
  the heartbeat is a claim about the node, and a claim with a forbidden part is
  not a claim to act on in part.

  **Idempotent per `(node, organization, port)`.** A heartbeat arrives every few
  seconds and re-advertises the node's whole set each time. A listener already
  declared on a port is left exactly as it is — no second `declared` event, no
  second row — so `declare/3`'s once-only "this port is taken" refusal is the
  wrong tool here. A port already holding its live listener is read and
  returned without a lock; anything else goes through `declare_or_reenter/3`,
  which reads the port again under the org lock before it writes anything.

  **Presence declares; it never withdraws.** A listener the node has stopped
  advertising stays `declared` until a human removes it (`remove/3`) or its
  grant cascades it away. Auto-withdrawing on a beat that did not mention it
  would strip a paused case node of a listener that is perfectly healthy — the
  node is frozen, not gone (`Sixnet.Overlay.Presence`, "silence is not
  death"), and a listener is not the sort of thing a missed heartbeat should
  retract. The presence row itself keeps the node's verbatim current set; this
  is only the ledger of what it has ever declared.

  Declares into every organization the node holds a live grant of its own in:
  the composite foreign key means a service exists only where its node has an
  address, and a node reachable in two tenants offers its listeners to both.
  Not into one it is in by a link: it takes no service there (`active_node/2`),
  and a node whose only live places are by a link declares nothing,
  `{:ok, []}`. A node holding no live grant at all is
  `{:error, :node_not_granted}` — it is off the network and has nowhere to
  declare.

  **An entry that names an organization is declared there and nowhere else.**
  `:org_id` on an entry is the one organization the node serves that listener
  for: the door of a forward, which lets in one organization's gateway. It can
  only narrow. Where the entry may be declared, and whether the batch is
  refused, are decided as they are without it, by each place's owner; then
  every organization but the one named is left out. So a node cannot use it to
  declare where it could not before, and a batch that was accepted is
  accepted. An organization named in which the entry would not have been
  declared anyway (the node has no place of its own there, or its owner there
  may not declare the kind) declares nothing and is logged, not refused: a place ends
  between two of the node's documents, and a refusal is of the whole heartbeat.
  It is logged when what is left out changes, and not on every beat
  (`Sixnet.Overlay.LeftOut`).

  A port outside 1 to 65535 is refused wherever the entry could be declared,
  whichever organization it names and where it names none. Where nothing could
  be, on a node whose only live places are by a link and for the kind a
  configured runner advertises, the port is not asked about.

  Nothing is withdrawn by it either. A listener an earlier beat declared in
  another organization stays as it is until a person removes it.
  """
  @spec declare_advertised(Node.t(), [map()]) :: {:ok, [NodeService.t()]} | {:error, term()}
  def declare_advertised(%Node{} = node, []) do
    log_left_out(node, [])
    {:ok, []}
  end

  def declare_advertised(%Node{} = node, advertised) when is_list(advertised) do
    with %Node{status: :active} = node <- Repo.get!(Node, node.id),
         {:ok, [_ | _] = places} <- declaring_places(node),
         {:ok, declarations} <- parse_advertised(places, advertised) do
      log_left_out(node, declarations)
      declare_into_each(node, declarations)
    else
      %Node{} -> {:error, :node_not_active}
      {:ok, []} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  # Each `(organization, declaration)` is declared in its OWN transaction —
  # `ensure_declared/3` appends through `declare/3`, which opens its own
  # `AfterCommit.transact`, and this loop deliberately does not wrap them in one.
  # So a batch that fails partway leaves the earlier orgs committed. That is
  # safe here specifically because the beat is idempotent: a heartbeat
  # re-advertises the node's whole set every few seconds and `ensure_declared/3`
  # appends no second `declared` for a listener it already knows, so a partial
  # batch is "fewer orgs THIS beat" and the next beat re-declares the rest with
  # no new events for the ones that already landed ("silence is not death"). The
  # kinds are still all-or-nothing up front (`parse_advertised/2`), because a
  # forbidden kind is a claim about the node we refuse to act on in part; a
  # mid-loop projection error, by contrast, is a transient the next beat heals.
  # Wrapping every org's edges in one transaction to roll a later org's failure
  # back over the earlier ones would buy nothing the next beat does not already
  # buy, at the cost of holding a lock across tenants for the whole batch.
  #
  # And the recurring paths cannot crash: a live port is returned untouched,
  # and through `declare_or_reenter/3` a re-advertised `removed` port re-enters
  # its own stream and a fresh port is read and inserted under the org lock,
  # so two beats never race to the unique index. Only a genuinely
  # different projection error surfaces, so a partial batch is never a raise.
  defp declare_into_each(%Node{} = node, declarations) do
    declarations
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case declare_entry(node, entry) do
        {:ok, services} -> {:cont, {:ok, acc ++ services}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp declare_entry(node, {:left_out, organization_id, declaration}) do
    with :ok <- port_in_range(node, organization_id, declaration), do: {:ok, []}
  end

  defp declare_entry(node, {organization_id, declaration}) do
    with :ok <- port_in_range(node, organization_id, declaration),
         {:ok, service} <- ensure_declared(node, organization_id, declaration),
         do: {:ok, [service]}
  end

  # Asked before the port is looked up, so that nothing but a port is ever
  # looked up.
  defp port_in_range(%Node{} = node, organization_id, declaration) do
    attrs =
      Map.merge(declaration, %{
        node_id: node.id,
        organization_id: organization_id,
        status: :declared
      })

    changeset = NodeService.changeset(%NodeService{}, attrs)
    if Keyword.has_key?(changeset.errors, :port), do: {:error, changeset}, else: :ok
  end

  # One line for a beat, and only when it leaves out what the last one did
  # not. It names twenty at most: a heartbeat may name hundreds.
  defp log_left_out(%Node{} = node, declarations) do
    left_out =
      for(
        {:left_out, organization_id, %{kind: kind}} <- declarations,
        do: {kind, organization_id}
      )
      |> Enum.uniq()

    if LeftOut.changed?(node.id, left_out) do
      {named, more} = Enum.split(left_out, 20)
      said = Enum.map_join(named, ", ", fn {kind, id} -> "#{kind} for organization #{id}" end)
      more = if more == [], do: "", else: " and #{length(more)} more"

      Logger.info(
        "presence: node #{node.id} advertised #{said}#{more}, " <>
          "where it may not be declared; declared nothing for it"
      )
    end
  end

  # Every advertised entry turned into a `{kind, port, destination}` the node's
  # owner may declare, or the first one it may not — the whole batch fails on
  # it. `gateway` is refused for every owner (`self_declarable/1` strips it):
  # the platform's own listener is placed by `Sixnet.Overlay.place_gateway/3`
  # with the platform's authority, and a node that could declare itself the
  # gateway from a heartbeat is the "compromised node promotes itself into the
  # org's exit" this two-phase split exists to prevent.
  #
  # The owner is each organization's own (`Sixnet.Overlay.NodeClaims`). A
  # device that is one tenant's server and another's laptop advertises one set,
  # so a kind goes where its owner may declare it, and is refused only where no
  # owner of the device may.
  #
  # An entry that names an organization is narrowed to it last (`only_in/2`),
  # once what is admitted and what is refused have been decided without it.
  defp parse_advertised(places, advertised) do
    Enum.reduce_while(advertised, {:ok, []}, fn entry, {:ok, acc} ->
      raw_kind = Map.fetch!(entry, :kind)

      admitted =
        for {organization_id, node} <- places,
            {:ok, kind} <- [declarable_kind(node, organization_id, raw_kind)] do
          {organization_id,
           %{
             kind: kind,
             port: Map.fetch!(entry, :port),
             destination: Map.get(entry, :destination)
           }}
        end

      cond do
        admitted != [] -> {:cont, {:ok, acc ++ only_in(admitted, entry)}}
        configured_runner?(places, raw_kind) -> {:cont, {:ok, acc}}
        true -> {:halt, {:error, {:kind_refused, %{kind: raw_kind}}}}
      end
    end)
  end

  # What is admitted, less every organization but the one the entry names.
  # Where that leaves none the entry is `:left_out`, and keeps its place in
  # the batch. An entry that names none is admitted where it was.
  defp only_in([{_organization_id, declaration} | _others] = admitted, %{org_id: named})
       when is_binary(named) do
    case Enum.filter(admitted, fn {organization_id, _declaration} -> organization_id == named end) do
      [] -> [{:left_out, named, declaration}]
      there -> there
    end
  end

  defp only_in(admitted, _entry), do: admitted

  # A runner host's connector says it has a runner wherever it runs. On one of
  # the platform's own configured runners that is true and declares nothing:
  # its door is `Sixnet.Overlay.RunnerDoorWorker`'s, from configuration. It
  # is not refused, because a refusal would fail every heartbeat of a host that
  # is doing what it was set up to do.
  defp configured_runner?(places, raw_kind) do
    match?({:ok, _runner}, FirstClient.runner_word(raw_kind)) and
      Enum.any?(places, fn {organization_id, node} ->
        organization_id == Network.platform_id() and ComputerRunners.host_node?(node.id) and
          platform_machine?(node)
      end)
  end

  # The advertised kind is a string off the wire, looked up in the table of
  # kinds (`Sixnet.Overlay.Kinds.fetch/1`) and never turned into an atom from
  # node input. An unknown word is `:refused`, not a crash. A runner's door is
  # asked about first and separately: where the runner is registered decides
  # it, not who owns the node.
  defp declarable_kind(%Node{} = node, org_id, word) do
    case FirstClient.runner_word(word) do
      {:ok, runner} -> if(tenant_runner?(node, org_id), do: {:ok, runner}, else: :refused)
      :error -> declarable_by_owner(node, word)
    end
  end

  defp declarable_by_owner(%Node{} = node, word) do
    with {:ok, kind} <- Kinds.fetch(word),
         true <- kind in self_declarable(node) do
      {:ok, kind}
    else
      _unknown_or_not_this_owners -> :refused
    end
  end

  # What a node's own heartbeat may claim, by its owner
  # (`Sixnet.Overlay.Kinds`, `heartbeat`). On a server that is neither the
  # gateway, `ssh`, `desk` nor `vmrunner`: opening a server's ssh to its
  # operators is the binding's decision, its Desk door the host's own
  # declaration through the lobby (`Sixnet.Sessions.Door`), and a runner's
  # door the server's, from its configuration
  # (`Sixnet.Overlay.RunnerDoorWorker`), all made through the mothership,
  # not the connector's heartbeat deciding on the organisation's behalf. On a
  # laptop it is narrower than what its person may declare: opening ssh is the
  # person's decision, made through the mothership with their own credential.
  defp self_declarable(%Node{case_runtime_id: id}) when not is_nil(id),
    do: Kinds.heartbeat(:runtime)

  defp self_declarable(%Node{machine_id: id}) when not is_nil(id), do: Kinds.heartbeat(:machine)
  defp self_declarable(%Node{user_id: id}) when not is_nil(id), do: Kinds.heartbeat(:user)
  defp self_declarable(%Node{}), do: []

  # Each organization the node has a live grant of its own in, with the node
  # as it is there. Not where it is by a link: it takes no service there
  # (`active_node/2`), so none where every live place it has is by a link.
  defp declaring_places(%Node{} = node) do
    NodeGrant
    |> where([grant], grant.node_id == ^node.id)
    |> where([grant], grant.status == :active)
    |> select([grant], {grant.organization_id, grant.link_id})
    |> Repo.all()
    |> case do
      [] ->
        {:error, :node_not_granted}

      places ->
        {:ok, for({org_id, nil} <- places, do: {org_id, NodeClaims.seen_in(node, org_id)})}
    end
  end

  # A beat's one declaration in one organization, on the node's own authority.
  #
  # Almost every beat re-advertises a port that already holds its live
  # listener, so that case is read without the lock and returned as it is: a
  # live row is never un-made except by a `removed`, after which the next beat
  # re-enters it, so a stale read costs at most one beat. Only a port holding
  # nothing or a withdrawn service needs a write, and that goes through
  # `declare_or_reenter/3`, which takes the org lock and reads again before it
  # appends. Every beat taking the lock would serialize each organization's
  # nodes on their heartbeats for nothing.
  #
  # A withdrawn listener of another kind keeps its port (`declare_or_reenter/3`
  # refuses `port_taken`), and the beat leaves it as it leaves a live one of
  # another kind: one port refused must not halt the rest of the batch on every
  # beat.
  defp ensure_declared(%Node{} = node, organization_id, %{port: port} = declaration) do
    case existing_on_port(node, organization_id, port) do
      %NodeService{status: status} = live when status != :removed ->
        {:ok, live}

      existing ->
        node_actor()
        |> declare_or_reenter(node, Map.put(declaration, :organization_id, organization_id))
        |> kept(existing)
    end
  end

  defp kept({:error, {:port_taken, _held}}, %NodeService{} = withdrawn) do
    Logger.info(
      "A heartbeat left port #{withdrawn.port} of node #{withdrawn.node_id} as it was: " <>
        "its withdrawn #{withdrawn.kind} service keeps the port (organization " <>
        "#{withdrawn.organization_id})"
    )

    {:ok, withdrawn}
  end

  defp kept(declared, _existing), do: declared

  # At most one row per `(node, organization, port)` — that is what the unique
  # index says — so this reads the port's listener whatever its status, the
  # `removed` ones included: a re-entry needs the removed row.
  defp existing_on_port(%Node{} = node, organization_id, port) do
    Repo.one(
      from(service in NodeService,
        where: service.node_id == ^node.id,
        where: service.organization_id == ^organization_id,
        where: service.port == ^port
      )
    )
  end

  # A node-authored fact's actor. The node acts as an autonomous Connector on
  # the overlay, not a person holding a role, so its actor is the overlay
  # channel itself — the same shape `Sixnet.Overlay.EnrollmentFlow` gives a
  # node-driven append. Who declared *what* is the fact's subject and its
  # payload's `node_id`; the actor is how, not who.
  defp node_actor, do: Actor.system(:overlay_presence)

  @doc """
  Admits a declared service — and gives the platform gateway its path to it.

  Approval is the only moment design §8's second and third platform edges can
  appear. A service cannot exist before its node holds a grant (the composite
  foreign key), so at grant time the node publishes nothing and there is
  nothing for the gateway to reach; and the renderer draws a service only once
  it is approved. So `Sixnet.Overlay.Grants.derive_platform_defaults/3` runs
  here too, in the same transaction, caused by the `approved` this appended.

  It is idempotent, so a re-approval opens nothing a second time, and it is
  `{:ok, []}` in an organization with no gateway.

  The same moment makes a person's own paths derivable: an approved `ssh` on
  one of their machines is reached from each of their other machines here,
  through `Sixnet.Overlay.OwnerReach.for_service/3`, in the same transaction
  and caused by the same `approved`. It reads the person's grants under this
  ledger's org lock, which the `approved` append has already taken, so a
  sibling being granted at the same moment is seen by whichever commits second.
  An approved `ssh` on an organisation machine's node is reached the same way
  by each of its designated operators' machines, through
  `Sixnet.Overlay.OperatorReach.for_service/3`.

  ## Approving the gateway is the whole organization's news

  For every other kind this derives one grant's edges — the service's own
  node's. For a `:gateway` it derives **every active grant in the
  organization**, and re-renders every node holding one.

  Because until that moment the organization had no mothership. Every earlier
  `derive_platform_defaults/3` in this tenant — one per grant, one per
  approval — found no gateway and opened nothing, and
  `Sixnet.Overlay.RenderWorker` answered `:awaiting_gateway` for every node
  in it and wrote no documents at all. The gateway's approval is what makes
  all of that derivable, and deriving only its own grant's edges would leave
  every node that was granted an address first with no path to the mothership
  and no World, waiting for an unrelated fact to move.

  Three refusals come before any of that. Two are about the thing being
  admitted still existing: a `:removed` service is `{:error, :service_removed}`
  — re-entry is `declare_or_reenter/3` then `approve/3` — and a service whose node has
  been revoked is `{:error, :node_not_active}`. The third is `declare/3`'s own
  rule asked again: a `vmrunner` service whose node may no longer be a runner
  there is `{:error, :runner_not_registered}`. A `site_runtime` is never
  approved here: `{:error, :server_only}`.
  """
  @spec approve(term(), NodeService.t(), String.t()) ::
          {:ok, NodeService.t()} | {:error, term()}
  def approve(actor, %NodeService{} = service, reason) do
    # The lock first, which a place that changes hands holds while it withdraws
    # the services on it: what is read below is from before that or after.
    AfterCommit.transact(fn ->
      with :ok <- Grants.lock_org(NodeServiceEvent, service.organization_id),
           {:ok, standing} <- approvable(service.id),
           {:ok, node} <- active_node(service.node_id, service.organization_id),
           :ok <- registered_runner(node, standing) do
        append_approval(actor, service, reason)
      end
    end)
  end

  defp append_approval(actor, %NodeService{id: service_id, organization_id: org_id}, reason) do
    with {:ok, appended, approved} <-
           append_projected(actor, service_id, org_id, [
             %{kind: "approved", payload: %{"reason" => reason}}
           ]),
         {:ok, _defaults} <-
           derive_platform_defaults(actor, approved, List.last(appended).id),
         {:ok, _owned} <-
           OwnerReach.for_service(actor, approved, causation_id: List.last(appended).id) do
      {:ok, approved}
    end
  end

  @doc """
  The `approved` event that made this service live, the latest one, or `nil`
  for a service never approved. What a path derived later names as its
  causation.
  """
  @spec approval_event_id(NodeService.t()) :: Ecto.UUID.t() | nil
  def approval_event_id(%NodeService{id: service_id}) do
    Repo.one(
      from(event in NodeServiceEvent,
        where: event.node_service_id == ^service_id and event.kind == "approved",
        order_by: [desc: event.seq],
        limit: 1,
        select: event.id
      )
    )
  end

  # Read from the row, not from the struct the caller handed us: a service is
  # removed by three different upstream decisions (the node, its grant, the
  # service itself) and a caller holding one from before any of them would
  # otherwise re-approve a listener that is gone.
  defp approvable(service_id) do
    case Repo.get!(NodeService, service_id) do
      %NodeService{status: :removed} ->
        {:error, :service_removed}

      # No call approves the Sites computer's service
      # (`Sixnet.Overlay.FirstClient`).
      %NodeService{} = standing ->
        if FirstClient.placed?(standing), do: {:error, :server_only}, else: {:ok, standing}
    end
  end

  # Likewise read fresh, and as the organization has it: the owner whose kinds
  # count is the one its tenant has, and a node the tenant let go of is as gone
  # from here as a revoked one.
  #
  # A node that is in the organization by a link is not one a service is
  # declared or approved on there. It is the provider's, and what reaches it is
  # the consumer's policy cut down to the provider's export (docs/policy.md,
  # "Links between organisations"), which a service and the paths to it would
  # go round.
  defp active_node(node_id, org_id) do
    with false <- there_by_a_link?(node_id, org_id),
         %Node{status: :active} = node <-
           Node |> Repo.get!(node_id) |> NodeClaims.seen_in(org_id) do
      {:ok, node}
    else
      _guest_or_gone -> {:error, :node_not_active}
    end
  end

  # A node has one place in an organization, its own or a link's, never both.
  defp there_by_a_link?(node_id, org_id) do
    Repo.exists?(
      from(grant in NodeGrant,
        where: grant.node_id == ^node_id and grant.organization_id == ^org_id,
        where: not is_nil(grant.link_id)
      )
    )
  end

  # What makes a listener *the gateway* is that the machine behind it belongs
  # to the platform organization — a fact the database already holds, which is
  # why there is no `nodes.role` column. A node with no machine at all (a
  # laptop, a case runtime) never reaches here: `@user_kinds` and
  # `@case_runtime_kinds` do not carry `:gateway`.
  defp platform_owned_gateway(%Node{} = node, :gateway) do
    if platform_machine?(node), do: :ok, else: {:error, :gateway_not_platform_owned}
  end

  defp platform_owned_gateway(%Node{}, _kind), do: :ok

  # A runner's door exists only where a runner is registered: on the host node
  # `Sixnet.Overlay.ComputerRunners` names, whose machine is the platform's,
  # in the platform organization (T-642 D3, X5), and on a tenant's own server
  # in its own network. Anything else is `{:error, :runner_not_registered}`.
  defp registered_runner(%Node{} = node, attrs) do
    if FirstClient.runner_door?(attrs), do: registered_in(node, attrs.organization_id), else: :ok
  end

  defp registered_in(%Node{} = node, org_id) do
    registered? =
      if org_id == Network.platform_id(),
        do: ComputerRunners.host_node?(node.id) and platform_machine?(node),
        else: tenant_runner?(node, org_id)

    if registered?, do: :ok, else: {:error, :runner_not_registered}
  end

  # `node` is as the organization sees it, so its machine is that tenant's. A
  # computer is what a runner hosts and never one itself.
  defp tenant_runner?(%Node{machine_id: nil}, _org_id), do: false

  defp tenant_runner?(%Node{machine_id: machine_id}, org_id) do
    org_id != Network.platform_id() and
      Repo.exists?(
        from(machine in Subject,
          join: network in Network,
          on: network.id == machine.organization_id,
          where: machine.id == ^machine_id and network.id == ^org_id,
          where: is_nil(machine.computer_id) and not is_nil(network.tenant_id)
        )
      )
  end

  defp platform_machine?(%Node{machine_id: machine_id}) do
    Repo.exists?(
      from(machine in Subject,
        where: machine.id == ^machine_id,
        where: machine.organization_id == ^Network.platform_id()
      )
    )
  end

  # A gateway's approval is the organization's, not one node's: see the doc on
  # `approve/3`. Every active grant here, in host-index order — the order they
  # were issued in, so a failure is reproducible rather than a property of how
  # Postgres felt about the scan.
  defp derive_platform_defaults(
         actor,
         %NodeService{kind: :gateway, organization_id: org_id},
         causation_id
       ) do
    NodeGrant
    |> where([grant], grant.organization_id == ^org_id)
    |> where([grant], grant.status == :active)
    |> order_by([grant], asc: grant.host_index)
    |> Repo.all()
    |> Enum.reduce_while({:ok, []}, fn grant, {:ok, opened} ->
      case Grants.derive_platform_defaults(actor, grant, causation_id: causation_id) do
        {:ok, reaches} -> {:cont, {:ok, reaches ++ opened}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # The grant this service hangs off is what the platform edges are derived
  # from — both ends of a path need one. A service whose node holds no grant
  # here cannot exist (the composite foreign key), so a missing row is a broken
  # database and `get_by!` says so.
  defp derive_platform_defaults(
         actor,
         %NodeService{node_id: node_id, organization_id: org_id},
         causation_id
       ) do
    NodeGrant
    |> Repo.get_by!(node_id: node_id, organization_id: org_id)
    |> then(&Grants.derive_platform_defaults(actor, &1, causation_id: causation_id))
  end

  @doc """
  Withdraws a service, and every path that was pointing at it.

  The row stays: a node that re-advertises after a restart appends `declared`
  to this same stream rather than opening a second one.

  The reach grants do not stay. Design §8 invariant 4 — upstream revocation
  withdraws a path **synchronously, in the same transaction** — and a removed
  service is exactly that upstream: the `removed` event and the `revoked`
  events on every path to it commit together, so no window exists in which the
  renderer could read a path to a listener that is gone.

  Nor does the organization's egress selection, when it was pointed here. The
  same commit appends `service_selected nil`, so an organization whose relay is
  withdrawn is **deselected** — which is a refusal, not a fallback to whatever
  it used before.
  """
  @spec remove(term(), NodeService.t(), String.t()) :: {:ok, NodeService.t()} | {:error, term()}
  def remove(actor, %NodeService{id: service_id, organization_id: org_id}, reason) do
    AfterCommit.transact(fn ->
      with {:ok, service} <-
             append(actor, service_id, org_id, [
               %{kind: "removed", payload: %{"reason" => reason}}
             ]),
           {:ok, _withdrawn} <-
             ReachGrants.revoke_for_service(
               actor,
               service_id,
               "the service was removed: #{reason}"
             ),
           {:ok, _egress} <- EgressSelection.deselect_removed_service(actor, service) do
        {:ok, service}
      end
    end)
  end

  # Which kinds this node's owner may declare. In one organization a node is
  # owned by exactly one machine, user or case runtime, and each owner publishes
  # a different kind of thing.
  defp allowed_kind(%Node{case_runtime_id: run_id} = node, kind) when not is_nil(run_id),
    do: allowed_kind(node, kind, @case_runtime_kinds)

  defp allowed_kind(%Node{machine_id: machine_id} = node, kind) when not is_nil(machine_id),
    do: allowed_kind(node, kind, @machine_kinds)

  defp allowed_kind(%Node{user_id: user_id} = node, kind) when not is_nil(user_id),
    do: allowed_kind(node, kind, @user_kinds)

  defp allowed_kind(%Node{}, _kind), do: {:error, :kind_not_allowed_for_owner}

  defp allowed_kind(_node, kind, allowed) do
    if kind in allowed, do: :ok, else: {:error, :kind_not_allowed_for_owner}
  end

  defp append(actor, service_id, org_id, events) do
    with {:ok, _appended, service} <- append_projected(actor, service_id, org_id, events) do
      {:ok, service}
    end
  end

  # `append/4` for the one caller that needs the events back as well as the
  # row: `append_approval/3` passes the `approved` it just wrote as the causation of
  # the platform edges it derives, and nothing derives a causation for it.
  #
  # The render is queued in the SAME transaction as the fact that owes it —
  # see `Sixnet.Overlay.RenderWorker.enqueue/1`.
  defp append_projected(actor, service_id, org_id, events) do
    AfterCommit.transact(fn ->
      with :ok <- Grants.lock_org(NodeServiceEvent, org_id) do
        previous = Repo.get(NodeService, service_id)

        with :ok <- lock_previous_install(previous, events, org_id),
             {:ok, appended, service} <-
               Ledger.append_now_projected(
                 Repo,
                 NodeServiceEvent.ledger_spec(),
                 service_id,
                 actor,
                 events,
                 organization_id: org_id
               ),
             {:ok, _renders} <- RenderWorker.enqueue(render_targets(service)),
             {:ok, _renders} <- enqueue_far_ends(previous, service) do
          release_previous_install(previous)
          ResourceChanges.announce(org_id, "node_services", service_id)
          ResourceChanges.refusals_changed(org_id)
          {:ok, {appended, service}}
        end
      end
    end)
    |> case do
      {:ok, {appended, service}} -> {:ok, appended, service}
      {:error, reason} -> {:error, reason}
    end
  end

  # A Desk core's door, standing or about to be declared
  # (`Sixnet.Overlay.FirstClient`).
  defp lock_previous_install(previous, events, org_id) do
    if FirstClient.door?(previous),
      do: lock_install_links(previous.kind, previous.node_id, org_id),
      else: lock_declared_install(previous, events, org_id)
  end

  defp lock_declared_install(_previous, [%{kind: "declared", payload: payload} | _], org_id) do
    if FirstClient.door_word?(payload["kind"]),
      do: lock_door_organizations([org_id]),
      else: :ok
  end

  defp lock_declared_install(%NodeService{}, _events, _org_id), do: :ok

  # Approval and withdrawal can reach both ledgers after the service append.
  # Take them before the per-node link lock, as node revocation does.
  defp lock_install_links(kind, _node_id, org_id) do
    if FirstClient.locks_install_links?(kind),
      do: lock_door_organizations([org_id]),
      else: :ok
  end

  @doc "Takes the organization locks preceding Desk link changes; see Machines' lock order."
  def lock_door_organizations(org_ids) do
    org_ids
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn org_id, :ok ->
      with :ok <- Grants.lock_org(NodeServiceEvent, org_id),
           :ok <- Grants.lock_org(ReachGrantEvent, org_id),
           :ok <- Grants.lock_org(OrgEgressEvent, org_id) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp release_previous_install(nil), do: :ok

  # The client unlinks the previous install when it reads the withdrawal in
  # the events feed.
  defp release_previous_install(%NodeService{}), do: :ok

  # A service moved: the host's own config document lists it, and the World of
  # everything holding a path to it carries the filter that names its port and
  # its approval. Read while those paths are still live — `remove/3` appends
  # here first and withdraws them second, so this is the last moment the set is
  # knowable, and a grantee told nothing would keep enforcing a filter to a
  # listener that is gone.
  defp render_targets(%NodeService{id: service_id, node_id: node_id} = service) do
    grantees =
      Repo.all(
        from(reach in ReachGrant,
          where: reach.service_id == ^service_id,
          where: reach.status == :active,
          select: reach.grantee_node_id
        )
      )

    [node_id | grantees] ++ gateway_dependents(service)
  end

  # Under a policy a port is opened by a rule, not by a path, and every node
  # the rule joins to the host holds its own copy of it. A service that is not
  # for others takes its port out of those rules
  # (`Sixnet.Overlay.Policy.Compiler.shut_port/1`), so an event that changes
  # whether it does, or whose rules, moves the World of every node a rule
  # could join to the host, and `render_targets/1`, which knows only the host
  # and the paths, names none of them.
  #
  # Those are the organization's nodes, as they are for a grant that changes
  # under a policy (`Sixnet.Overlay.Grants`), and the nodes of every
  # organization this one exports to, whose ceiling is compiled from the same
  # ports (`Sixnet.Overlay.OrgLinks`).
  #
  # Only an event that moves the answer, and only where a rule of the policy
  # names the port. A service's first `declared`, its `removed`, and a
  # `declared` that brings it back move it; its approval does not, the port
  # being shut already; and no event of a service that is for others does. A
  # port no rule names is in nobody's World, shut or not
  # (`Compiler.names_port?/2`), so a runner's door under a policy that opens
  # other ports costs its host's render and no more. A declaration that finds
  # its service standing appends nothing and so never comes here, which is
  # every heartbeat of a runner but its first.
  #
  # They are not queued here. One job is, `Sixnet.Overlay.FarEndsWorker`, in
  # this transaction, and it queues them when it runs. Ten runners declaring
  # in a network of three hundred insert ten rows from ten heartbeats, and
  # each run of a fan-out queues at most one waiting render for each node.
  # Runs started together may each queue one, and a node's first render
  # cancels its others that wait.
  #
  # The fan-out queues them behind every other render
  # (`RenderWorker.behind/0`). A pass of the reconciler that comes between
  # this commit and the fan-out's run queues them at 0, as it does any node
  # owed a render, and the fan-out leaves them there. They may wait because
  # the host's own render, queued above, is what stops the port being reached:
  # its filter is the one that enforces. A far end's World says only where it
  # may go, and until its render runs it is told of a port its packets are
  # dropped at.
  #
  # A fan-out that is not inserted raises, and takes the event with it: it is
  # not one of the answers that say nothing moved.
  defp enqueue_far_ends(previous, %NodeService{organization_id: org_id} = service) do
    moved = Enum.uniq([Compiler.shut_port(previous), Compiler.shut_port(service)])

    with [_before, _after] <- moved,
         policy = Policies.parsed_by_org([org_id])[org_id],
         true <- Enum.any?(moved, &names_shut_port?(policy, &1)) do
      {:ok, fan_out} = FarEndsWorker.enqueue(org_id)
      {:ok, [fan_out]}
    else
      _nothing_moved -> {:ok, []}
    end
  end

  defp names_shut_port?(_policy, nil), do: false
  defp names_shut_port?(policy, {_node_id, port, _whose}), do: Compiler.names_port?(policy, port)

  # The gateway is the one service every other node's documents name without
  # holding a path to it: the World resolves the platform hostname to its
  # address in each organization and the config pins its port and its CA. So a
  # gateway that appears or disappears moves every document in the tenant, and
  # the grantee query above — which knows only about paths — would miss all of
  # them. Live grants only: a node whose grant here ended has no address to
  # render a gateway record beside.
  defp gateway_dependents(%NodeService{kind: :gateway, organization_id: org_id}) do
    Repo.all(
      from(grant in NodeGrant,
        where: grant.organization_id == ^org_id,
        where: grant.status == :active,
        select: grant.node_id
      )
    )
  end

  defp gateway_dependents(%NodeService{}), do: []

  @doc false
  # The projection AND the rebuild. Folds the whole stream and writes the
  # `node_services` row it describes, so the row is always a cache of its
  # stream and never an independent opinion.
  #
  # The organization narrows the stream: this ledger has an org column, and a
  # fold that does not say which tenant it is folding is one schema change away
  # from folding two.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, NodeService.t()} | {:error, term()}
  def project(repo, service_id, org_id) do
    state =
      NodeServiceEvent.ledger_spec()
      |> Ledger.stream(service_id, repo, organization_id: org_id)
      |> NodeServiceReducer.reduce()

    attrs = %{
      node_id: state.node_id,
      organization_id: state.organization_id,
      kind: state.kind,
      reach: state.reach,
      carry: state.carry,
      port: state.port,
      destination: state.destination,
      status: state.status,
      desk_machine_id: state.desk_machine_id
    }

    # An empty stream folds to `kind: nil, status: nil`, and
    # `NodeService.changeset` requires both — so rebuilding a subject that has
    # no events is `{:error, changeset}` by design.
    service = repo.get(NodeService, service_id) || %NodeService{id: service_id}

    service
    |> NodeService.changeset(attrs)
    |> repo.insert_or_update()
  end
end
