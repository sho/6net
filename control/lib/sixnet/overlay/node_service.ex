defmodule Sixnet.Overlay.NodeService do
  @moduledoc """
  One declared listener of a fixed kind, on one port of one node, in one
  organization.

  Undeclared ports do not exist to the network (design §1), and there is no
  generic "grant access to this machine": the target of a reach grant is always
  a row of this table (design §8). Nine kinds and no tenth:

    * `db` — a customer database the node can reach on its own LAN.
    * `preview` — a port a build sandbox is sharing for one case.
    * `egress` — the relay a node runs on an organization's behalf.
    * `api` — the node's own overlay listener.
    * `gateway` — the platform's own listener in this organization.
    * `ssh` — a person's own machine's ssh listener, reachable only from that
      person's other machines (`same_owner` paths). Not the gateway's, and not
      a teammate's.
    * `desk` — a person's own machine's Desk core listener, reachable only
      from that person's other machines (`same_owner` paths), as `ssh` is.
      What the phone app dials.
    * `vmrunner` — a computer runner's door, on its host's node (T-642 D3,
      X5). In the platform organization the server declares it, on a configured
      runner's node (`Sixnet.Overlay.RunnerDoorWorker`). In a tenant's network
      the tenant's own server advertises it in its heartbeat and the tenant
      approves it. Only the organization's gateway reaches it.
    * `site_runtime` — the organization's dedicated Sites computer. Only the
      server places it (`Sixnet.Overlay.Services.place_site_runtime/2`), on
      port 7471, and only the organization's gateway reaches it.

  An approved `vmrunner` or `site_runtime`, and no other kind, is marked
  `forwardable` in its node's config document: the connector there may hand it
  to a fixed local socket (`Sixnet.Overlay.Render`).

  `destination` is `host:port` on the node's own LAN, and belongs to `db` and
  `preview` alone: an egress relay has no fixed destination, and an `api`,
  `ssh`, `desk`, `vmrunner` or `site_runtime` service is the node itself.

  ## The gateway is a kind, and it is singular

  The mothership's own listener used to be recognised by shape — an `api`
  service on port 443 whose machine belonged to the platform organization —
  and a shape is not an identity. A customer could declare the same shape, and
  only the machine's tenancy told the two apart; a gateway that moved off 443
  would stop being one. So it is its own kind, `node_services_one_gateway_per_org`
  says an organization has at most one live one, and
  `Sixnet.Overlay.Services.declare/3` refuses the kind to any node whose
  machine is not the platform's. The port stays on the row — the renderer needs
  it — but it is no longer part of who the gateway is.

  ## The composite foreign key

  `(node_id, organization_id)` references `node_grants (node_id,
  organization_id)`, so a service exists in an organization only where its node
  **holds a grant** there. Two independent foreign keys would let a service
  name a tenant the node has no address in — a row S2's renderer cannot turn
  into a filter. That is also why neither column is a reference of its own:
  the pair is the fact.

  What the key proves is that the grant ROW exists — nothing more. A grant is
  **deactivated, never deleted** (its host index is spent forever, design §2),
  so no cascade fires when one ends and this row survives it. Taking the
  service down with the grant is therefore the writer's job:
  `Sixnet.Overlay.Grants.deactivate/3` appends `removed` here, and
  `Sixnet.Overlay.Services.remove/3` withdraws the paths that pointed at it.
  The key is the floor, the status cascade is the behaviour.

  Every column here is a projection of `Sixnet.Overlay.NodeServiceEvent`.
  Nothing else writes them, and `mix ledger.rebuild --ledger
  overlay_node_services` rewrites all of them from the stream.
  """

  use Sixnet.Schema

  import Ecto.Changeset
  import Ecto.Query, only: [dynamic: 2]

  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node

  @statuses [:declared, :approved, :removed]

  @doc "Every kind of service the control plane defines (`Sixnet.Overlay.Kinds`)."
  def kinds, do: Kinds.names()

  @doc "Every status a service can hold — master plan §2.6, exact."
  def statuses, do: @statuses

  @doc """
  The services a policy has to be compiled against, as a condition on the
  query's first binding.

  Every approved one. And a declared one whose kind is not one the table says
  is for others (`Sixnet.Overlay.Kinds.for_others/0`): the gateway's own two
  kinds, `vmrunner` and `site_runtime`, and a kind this release has no row
  for, whatever it carries. `Sixnet.Overlay.Policy.Compiler` asks each
  whether it is for others and keeps a rule off the port of one that is not,
  before it is approved as after, which it can only do for a row it was
  handed. And a declared gateway listener: the compiler opens nothing at the
  gateway from the moment its listener is declared, and has to be handed the
  listener to know which node that is. A declared service of any other kind in
  the table that is for others closes nothing, so it is left out.
  """
  @spec read_by_policy() :: Ecto.Query.dynamic_expr()
  def read_by_policy do
    left_out = Kinds.for_others() -- [:gateway]

    dynamic(
      [service],
      service.status == :approved or
        (service.status == :declared and service.kind not in ^left_out)
    )
  end

  schema "node_services" do
    # One of `kinds/0` as an atom, or the word itself when a later release
    # wrote a kind this one has no row for (`Sixnet.Overlay.Kinds`).
    field :kind, Kinds.Type
    # Who reaches it and what its node may do with it, for a kind that is not
    # one of `kinds/0`: the words its `declared` event carried. Null for one of
    # `kinds/0`, which the table answers for. Read through
    # `Sixnet.Overlay.Kinds.reach/1` and `forwardable?/1`, never directly.
    field :reach, :string
    field :carry, :string
    field :port, :integer
    field :destination, :string
    field :status, Ecto.Enum, values: @statuses, default: :declared
    # The Desk install whose core declared it through its door, as the latest
    # `declared` said; not a reference (the migration says why).
    field :desk_machine_id, Ecto.UUID

    # Associations, not database references: the pair is the fact, and the pair
    # is what the composite foreign key above enforces.
    belongs_to :node, Node
    belongs_to :organization, Network

    timestamps()
  end

  @doc false
  def changeset(node_service, attrs) do
    node_service
    |> cast(attrs, [
      :node_id,
      :organization_id,
      :kind,
      :reach,
      :carry,
      :port,
      :destination,
      :status,
      :desk_machine_id
    ])
    |> validate_required([:node_id, :organization_id, :kind, :port, :status])
    # A port is a port. Out of range it is not a listener the node could ever
    # have opened, and S2's renderer would put it into a filter verbatim. The
    # database says the same thing (`node_services_port_range`); this is the
    # copy that answers as a two-tuple.
    |> validate_number(:port, greater_than_or_equal_to: 1, less_than_or_equal_to: 65_535)
    |> unique_constraint([:node_id, :organization_id, :port])
    # One live gateway per organization, named because it is a partial index
    # Ecto would never infer. Declaring it is what turns "this organization
    # already has a gateway" into a two-tuple instead of a raised
    # `Ecto.ConstraintError` out of the projection.
    |> unique_constraint(:kind,
      name: :node_services_one_gateway_per_org,
      message: "this organization already has a gateway"
    )
    # The composite FK, named because it is not the one Ecto would infer from a
    # column. Declaring it is what turns "this node has no address in that
    # organization" into a two-tuple instead of a raised `Ecto.ConstraintError`
    # out of the projection.
    |> foreign_key_constraint(:node_id,
      name: :node_services_node_grants_fkey,
      message: "the node holds no grant in this organization"
    )
  end
end
