defmodule Sixnet.Overlay.Platform do
  @moduledoc """
  Standing Sixnet's own gateway up inside an organization.

  Every other decision in this context belongs to the tenant it acts on. This
  one does not: the gateway is a machine node the **platform** owns, and it
  needs an address out of the customer's `/80` and an approved `gateway`
  listener in the customer's organization before a single node there can reach
  the mothership. Nobody in that tenant asked for it, and there is no customer
  admin in the loop when a deployment brings its own gateway up.

  So the authority is the platform's, and it is written down as one LetMe
  object of its own — `:overlay_platform`, checked against the platform
  organization — rather than as a bypass inside `Sixnet.Access`. The door is
  `Sixnet.Overlay.place_gateway/3`; this module is the three facts that door
  appends and nothing more. The one other caller is
  `Sixnet.Overlay.UserGrants.reconcile/1`, which places the gateway as the
  consequence of a membership and a node rather than as anybody's decision.

  Until this existed the recipe was `Sixnet.OverlayFixtures.gateway_fixture/1`,
  which borrowed the customer's own admin to admit the platform's gateway — a
  shape a real deployment has no way to produce.

  ## Three facts, three writers, three transactions

  `Sixnet.Overlay.Grants.grant/3`, then `Sixnet.Overlay.Services.declare/3`,
  then `Sixnet.Overlay.Services.approve/3` — the same writers a customer's
  admin reaches through `grant_address/3` and `approve_service/3`, taking the
  same locks in the same order. They are **not** wrapped in one transaction on
  purpose: `Sixnet.Overlay`'s lock order runs `node_grant_events →
  node_service_events → reach_grant_events`, and a grant derives the platform's
  own reach edges as its last act, so folding a later `declare` into the same
  transaction would take `node_service_events` after `reach_grant_events` and
  invert that order for every writer that obeys it.

  What a half-finished placement leaves behind is a node holding an address in
  the organization and no listener, which is what every node looks like between
  its grant and its first declaration, or a listener declared and not yet
  approved. Running it again finishes the job: it reuses the address and
  approves the declared listener rather than declaring a second.

  ## It is a placement, not an event

  A second call finds what the first wrote: an active grant is reused rather
  than re-minted (the `(node_id, organization_id)` unique index would refuse a
  second anyway), and an approved `gateway` listener already standing on this
  node is returned as it is. The runbook that boots a gateway names one
  organization at a time and is re-run when a step in the middle of it fails,
  so "already placed" is not a refusal an operator can act on.

  A gateway listener belonging to a **different** node, approved or only
  declared, is `{:error, :gateway_already_placed}`. There is at most one per
  organization (`node_services_one_gateway_per_org`) and replacing it is a swap
  — remove the old listener, then place the new one — not something a placement
  should do behind an operator's back. It is refused before the node is given
  an address, so a refused placement leaves nothing.

  A listener of this node's own that was **removed** is
  `{:error, :gateway_removed}`, also before anything is written. A removal is
  somebody's act, and a placement, which an enrolment or a job may make, does
  not undo it.

  ## One at a time in a network

  A placement holds a session lock on its network from that first look to the
  approval, so of two placements of different nodes at once the second finds
  the first's listener and is refused with nothing written. One that cannot
  have the lock within five seconds is `{:error, :placement_busy}`, with
  nothing written: to an enrolment that is a network with no gateway, and the
  job asks again at its next pass.

  The lock is a session's and not a transaction's, so it needs a session to be
  one connection from first to last. A proxy that pools transactions in front
  of Postgres breaks that.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Services
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  require Logger

  # The port a gateway answers on, in every organization. It is not a choice:
  # every node's config document says `gateway.port: 443`, the World's packet
  # filters permit every node → gateway on 443 and nothing else (design §8),
  # and the Go side pins the same number as `gateway.Port`. A gateway declared
  # anywhere else would be one nothing could reach and nothing could tell.
  @port 443

  # A computer runner's door, the same in every deployment. The host's
  # connector reads it from its config document; the runner never sees it,
  # since it listens on a unix socket (T-642 D3, N-4).
  @runner_port 7470

  # Written onto the `approved` event, and read back off `node_services.reason`
  # by whoever is asking later why a listener nobody in this tenant declared is
  # serving in it.
  @reason "the platform's gateway"
  @runner_reason "a registered computer runner's door"

  @typedoc "What a placement leaves in one organization."
  @type placement :: %{grant: NodeGrant.t(), service: NodeService.t()}

  @doc """
  The platform organization — the tenant `:overlay_platform_manage` is checked
  against.

  Here rather than in the facade so that "which organization is the platform"
  has one spelling on this path, and so the facade needs no `Sixnet.Repo`
  of its own.
  """
  @spec organization() :: Network.ref()
  def organization, do: Repo.get!(Network, Network.platform_id())

  @doc """
  The node the platform's gateway runs on, or `nil` while none is placed.

  `Sixnet.Overlay.Grants.gateway_service/1` asked of the platform's OWN
  organization. The gateway holds a listener in every tenant it serves, and the
  one standing in the platform's own is what says which node it is — a
  deployment places it there first, before any customer. `nil` is an ordinary
  answer and not a failure: an installation has no gateway until one is stood
  up.

  Here rather than in the facade for the same reason `organization/0` is: "which
  node is the platform's gateway" has one spelling, and the facade needs no
  `Sixnet.Repo` of its own.
  """
  @spec gateway_node() :: Node.t() | nil
  def gateway_node do
    # By id, not through `organization/0`: an installation that has not stood
    # up its platform organization yet has no gateway, and that is `nil`, not
    # `Ecto.NoResultsError` on every customer's Egress page.
    case Grants.gateway_service(Network.platform_id()) do
      %NodeService{node_id: node_id} -> Repo.get!(Node, node_id)
      nil -> nil
    end
  end

  @doc """
  Gives the gateway an address in `organization` and approves its listener
  there.

  `{:ok, %{grant: grant, service: service}}`. Authorization is the caller's —
  `Sixnet.Overlay.place_gateway/3` is the door for a decision, and the one
  other caller is `Sixnet.Overlay.UserGrants.reconcile/1`, whose placement is
  a membership's consequence rather than anybody's decision.

  The refusals are the writers' own, plus two of this module's, each answered
  before anything is written: `{:error, :gateway_already_placed}` when this
  organization's gateway is a different node, and `{:error, :gateway_removed}`
  when this node's own listener there was removed, which a placement does not
  put back. `{:error, :placement_busy}` when another placement in the same
  organization holds the lock for five seconds. `{:error, :node_not_active}`
  for a revoked node, and
  `{:error, :gateway_not_platform_owned}` for a node whose machine is a
  customer's — that last one is `Sixnet.Overlay.Services.declare/3` refusing
  to let anything but a platform machine be a mothership, and it is the check
  that makes this door safe to hand a node id.
  """
  @spec place_gateway(term(), Node.t(), Network.ref()) ::
          {:ok, placement()} | {:error, term()}
  def place_gateway(actor, %Node{} = node, %{id: org_id} = organization) do
    placing(org_id, fn ->
      with :ok <- placeable(node, org_id),
           {:ok, grant} <- address(actor, node, organization),
           {:ok, service} <- listener(actor, node, org_id) do
        {:ok, %{grant: grant, service: service}}
      end
    end)
  end

  # One placement at a time in a network, from the look for another node's
  # listener to the approval. The three writers below are three transactions,
  # so a lock that ends with a transaction cannot span them: this one is the
  # session's, on a connection held for the whole placement.
  #
  # Nothing else takes it, and every caller places before its own transaction
  # and its own locks, so it is the first lock taken and inverts no order. It
  # holds up nothing but another placement in the same network.
  #
  # **Its key meets nobody's.** It is the two-number form, `(class, key)`, and
  # every other advisory lock here is the one-number form, which the database
  # keeps apart from it: the ledgers', the render lock, the prefix walk, the
  # certificate authority's, a person's grants, the feed, the idempotency
  # keys, the traffic rollup and the relay revocations all take
  # `hashtextextended(text, 0)`, and Oban and Ecto's migrator take one number
  # too. `@placement_class` is the only class in use.
  #
  # **It is given back, or its session is ended.** A session lock outlives a
  # transaction, so one that was never given back would stop every placement
  # in the network. `give_back/1` runs whatever the placement did; if the
  # database does not answer that it released the lock, the session is ended,
  # which is what releases it. A process that dies holding the connection has
  # it closed by the pool, with the same effect.
  #
  # **Its wait is bounded.** A placement that cannot have the lock within
  # `@placement_wait_ms` is `{:error, :placement_busy}` with nothing written.
  # It asks without waiting and holds no connection between two asks.
  @placement_class 6_443
  @placement_wait_ms 5_000
  @placement_retry_ms 100

  @doc false
  # Public, undocumented, so the tests can hold the lock around something that
  # is not a placement: a raise, and a session that has lost the lock.
  @spec placing(Ecto.UUID.t(), (-> result)) :: result | {:error, :placement_busy}
        when result: term()
  def placing(org_id, fun) do
    placing(org_id, fun, System.monotonic_time(:millisecond) + @placement_wait_ms)
  end

  defp placing(org_id, fun, deadline) do
    held =
      Repo.checkout(fn ->
        if take(org_id) do
          try do
            {:done, fun.()}
          after
            give_back(org_id)
          end
        else
          :busy
        end
      end)

    case held do
      {:done, result} ->
        result

      :busy ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@placement_retry_ms)
          placing(org_id, fun, deadline)
        else
          {:error, :placement_busy}
        end
    end
  end

  defp take(org_id) do
    %{rows: [[taken?]]} =
      Repo.query!("SELECT pg_try_advisory_lock($1::int4, hashtext($2::text))", [
        @placement_class,
        org_id
      ])

    taken?
  end

  defp give_back(org_id) do
    released =
      Repo.query("SELECT pg_advisory_unlock($1::int4, hashtext($2::text))", [
        @placement_class,
        org_id
      ])

    case released do
      {:ok, %{rows: [[true]]}} ->
        :ok

      _held_or_unknown ->
        Logger.error(
          "The placement lock of network #{org_id} was not given back; ending the session " <>
            "that holds it"
        )

        # The answer is the connection closing under the question.
        _closed = Repo.query("SELECT pg_terminate_backend(pg_backend_pid())")
        :ok
    end
  end

  # Asked before the address is given, so a placement that is going to be
  # refused writes nothing: a node given an address in a network and no
  # listener there is a machine of the platform's with a place and no gateway
  # rule about it.
  #
  # A listener of this node's that was removed is somebody's act. Declaring
  # another on its port is refused by the index, so it is refused here by name.
  defp placeable(%Node{id: node_id}, org_id) do
    case standing_listener(org_id) do
      %NodeService{node_id: ^node_id} -> :ok
      %NodeService{} -> {:error, :gateway_already_placed}
      nil -> if removed_listener?(node_id, org_id), do: {:error, :gateway_removed}, else: :ok
    end
  end

  # On a node that still holds its place. One whose place ended lost its
  # listener with it, and is `address/3`'s to refuse: a place is not given
  # twice.
  defp removed_listener?(node_id, org_id) do
    NodeService
    |> where([service], service.node_id == ^node_id and service.organization_id == ^org_id)
    |> where([service], service.kind == :gateway and service.status == :removed)
    |> where([service], exists(active_grant(node_id, org_id)))
    |> Repo.exists?()
  end

  @doc """
  Declares a configured computer runner's `vmrunner` door on its host's node,
  in the platform organization (T-642 D3, X5), and answers the door as it
  stands. For `Sixnet.Overlay.RunnerDoorWorker`.

  It approves only in the transaction in which it first declares, and at no
  other time, so Remove is a person's off switch that holds and Approve the way
  back (the AM's ruling on C-4):

    * nothing on the port: declared and approved, in one transaction, so a
      `declared` door is never this function's own half-finished work. Approval
      gives the platform's gateway its path and nobody else one.
    * a removed door: re-entered as `declared`, through
      `Sixnet.Overlay.Services.declare_or_reenter/4`, and no more. The
      configuration still names the runner; putting the door back in service is
      a person's decision (`Sixnet.Overlay.approve_service/3`).
    * a declared or approved door: returned, and nothing written.

  It never removes one. The grant is read under the organization's
  `node_service_events` lock, which `Sixnet.Overlay.Grants.deactivate/3` also
  takes. The foreign key cannot say it: a deactivated grant's row stays.

  `{:error, :node_not_granted}` for a node holding no active grant in the
  platform organization; `{:error, :runner_not_registered}` for one that is no
  configured runner's (`Sixnet.Overlay.ComputerRunners`) or whose machine is
  a customer's; `{:error, :node_not_active}` for a revoked one; and `{:error,
  {:port_taken, %{kind: kind}}}` when another kind, live or removed, holds the
  port.
  """
  @spec place_runner(term(), Node.t()) :: {:ok, NodeService.t()} | {:error, term()}
  def place_runner(actor, %Node{} = node) do
    org_id = Network.platform_id()

    AfterCommit.transact(fn ->
      with :ok <- Grants.lock_org(NodeServiceEvent, org_id),
           :ok <- granted(node, org_id) do
        place_door(actor, node, runner_door(org_id), on_runner_port(node, org_id))
      end
    end)
  end

  defp place_door(actor, node, door, nil),
    do: declare_and_approve(actor, node, door, @runner_reason)

  defp place_door(actor, node, door, %NodeService{kind: :vmrunner, status: :removed}),
    do: Services.declare_or_reenter(actor, node, door)

  defp place_door(_actor, _node, _door, %NodeService{kind: :vmrunner} = standing),
    do: {:ok, standing}

  defp place_door(_actor, _node, _door, %NodeService{kind: held}),
    do: {:error, {:port_taken, %{kind: held}}}

  defp runner_door(org_id),
    do: %{organization_id: org_id, kind: :vmrunner, port: @runner_port, destination: nil}

  defp on_runner_port(%Node{id: node_id}, org_id) do
    Repo.get_by(NodeService, node_id: node_id, organization_id: org_id, port: @runner_port)
  end

  defp granted(%Node{id: node_id}, org_id) do
    if Repo.one(active_grant(node_id, org_id)), do: :ok, else: {:error, :node_not_granted}
  end

  # An active grant is the address; anything else is a grant to mint. A
  # deactivated one is deliberately not reused — `Sixnet.Overlay.Grants`
  # never recycles a slot, and re-granting is `grant/3`'s decision to refuse on
  # the unique index rather than this module's to paper over.
  defp address(actor, %Node{id: node_id} = node, %{id: org_id} = organization) do
    case Repo.one(active_grant(node_id, org_id)) do
      %NodeGrant{} = grant -> {:ok, grant}
      nil -> Grants.grant(actor, node, organization)
    end
  end

  defp active_grant(node_id, org_id) do
    NodeGrant
    |> where([grant], grant.node_id == ^node_id)
    |> where([grant], grant.organization_id == ^org_id)
    |> where([grant], grant.status == :active)
  end

  # The gateway listener this organization holds, in whatever state the last
  # placement left it. A `declared` one is this module's own half-finished
  # work — the declaration committed and the approval did not — and is
  # approved rather than declared again, which `node_services_one_gateway_per_org`
  # would refuse on every run. Another node's, approved or only declared, is a
  # swap and not this call's to make.
  defp listener(actor, %Node{id: node_id} = node, org_id) do
    case standing_listener(org_id) do
      %NodeService{node_id: ^node_id, status: :approved} = service ->
        {:ok, service}

      %NodeService{node_id: ^node_id} = declared ->
        Services.approve(actor, declared, @reason)

      %NodeService{} ->
        {:error, :gateway_already_placed}

      nil ->
        gateway = %{organization_id: org_id, kind: :gateway, port: @port, destination: nil}
        declare_and_approve(actor, node, gateway, @reason)
    end
  end

  # Every gateway listener the unique index counts — anything not removed —
  # rather than `Sixnet.Overlay.Grants.gateway_service/1`, which answers
  # only for an approved one.
  defp standing_listener(org_id) do
    NodeService
    |> where([service], service.organization_id == ^org_id)
    |> where([service], service.kind == :gateway and service.status != :removed)
    |> Repo.one()
  end

  defp declare_and_approve(actor, %Node{} = node, attrs, reason) do
    with {:ok, declared} <- Services.declare(actor, node, attrs) do
      Services.approve(actor, declared, reason)
    end
  end
end
