defmodule Sixnet.Overlay.Platform do
  @moduledoc """
  Standing Sixnet's own gateway up inside an organization.

  Every other decision in this context belongs to the tenant it acts on. This
  one does not: the gateway is a machine node the **platform** owns, and it
  needs an address out of the customer's `/64` and an approved `gateway`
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

  An approved gateway belonging to a **different** node is
  `{:error, :gateway_already_placed}`. There is at most one per organization
  (`node_services_one_gateway_per_org`) and replacing it is a swap — remove the
  old listener, then place the new one — not something a placement should do
  behind an operator's back.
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

  The refusals are the writers' own, plus one of this module's:
  `{:error, :gateway_already_placed}` when this organization's gateway is a
  different node. `{:error, :node_not_active}` for a revoked node, and
  `{:error, :gateway_not_platform_owned}` for a node whose machine is a
  customer's — that last one is `Sixnet.Overlay.Services.declare/3` refusing
  to let anything but a platform machine be a mothership, and it is the check
  that makes this door safe to hand a node id.
  """
  @spec place_gateway(term(), Node.t(), Network.ref()) ::
          {:ok, placement()} | {:error, term()}
  def place_gateway(actor, %Node{} = node, %{id: _} = organization) do
    with {:ok, grant} <- address(actor, node, organization),
         {:ok, service} <- listener(actor, node, organization.id) do
      {:ok, %{grant: grant, service: service}}
    end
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
