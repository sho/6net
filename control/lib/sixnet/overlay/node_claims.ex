defmodule Sixnet.Overlay.NodeClaims do
  @moduledoc """
  Reads whose a node is. `Sixnet.Overlay.Nodes` is the only writer.

  **A node's owner in a network is the live claim of that network's tenant.**
  `nodes.machine_id`, `user_id` and `case_runtime_id` only say who enrolled
  the node first. Reading one of them as the owner tells one tenant about
  another's person, or gives that person's authority to nobody's node, so
  every reader asks here instead, and says which network it is asking about.

  ## The platform's own nodes

  The platform's gateway holds an address in every tenant's networks, and no
  tenant has claimed it. It answers as the platform's machine everywhere, which
  is how a reader tells it from a customer's. No other unclaimed node answers
  with an owner at all.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  @typedoc "A tenant's id, or nil for the platform and for rows older than tenants."
  @type tenant_id :: Ecto.UUID.t() | nil

  # What a node is called where nobody's claim names it.
  @unclaimed "unclaimed"

  @doc """
  The node as a network's tenant has it: the owner, the name and the status
  are that tenant's. `:revoked` covers both a node that is gone and one this
  tenant has let go of, which to the tenant are the same thing.

  Every other field is the node's own. The struct is for reading; the columns
  it replaces are not the row's.
  """
  @spec seen_in(Node.t(), Ecto.UUID.t()) :: Node.t()
  @spec seen_in([Node.t()], Ecto.UUID.t()) :: [Node.t()]
  def seen_in([], _network_id), do: []
  def seen_in(%Node{} = node, network_id), do: [node] |> seen_in(network_id) |> hd()

  def seen_in(nodes, network_id) when is_list(nodes),
    do: seen_by(nodes, tenant_of(network_id))

  @doc "`seen_in/2` for a tenant rather than one of its networks."
  @spec seen_by(Node.t(), tenant_id()) :: Node.t()
  @spec seen_by([Node.t()], tenant_id()) :: [Node.t()]
  def seen_by(%Node{} = node, tenant_id), do: [node] |> seen_by(tenant_id) |> hd()

  def seen_by(nodes, tenant_id) when is_list(nodes) do
    claims =
      nodes
      |> Enum.map(& &1.id)
      |> answering(tenant_id)
      |> Enum.group_by(& &1.node_id)

    Enum.map(nodes, &view(&1, List.first(Map.get(claims, &1.id, []))))
  end

  @doc "What these nodes are called in a network, by id."
  @spec names_in([Ecto.UUID.t()], Ecto.UUID.t()) :: %{Ecto.UUID.t() => String.t()}
  def names_in(node_ids, network_id),
    do: node_ids |> nodes_in(network_id) |> Map.new(fn {id, node} -> {id, node.name} end)

  @doc "These nodes as a network's tenant has them, by id."
  @spec nodes_in([Ecto.UUID.t()], Ecto.UUID.t()) :: %{Ecto.UUID.t() => Node.t()}
  def nodes_in(node_ids, network_id) do
    from(node in Node, where: node.id in ^Enum.uniq(node_ids))
    |> Repo.all()
    |> seen_in(network_id)
    |> Map.new(&{&1.id, &1})
  end

  @doc """
  `seen_in/2` over records that carry a preloaded `node`: grants or services of
  one network.
  """
  @spec with_nodes_seen([record], Ecto.UUID.t()) :: [record] when record: %{node: Node.t()}
  def with_nodes_seen(records, network_id) do
    nodes = records |> Enum.map(& &1.node) |> seen_in(network_id)
    Enum.zip_with(records, nodes, &%{&1 | node: &2})
  end

  @doc """
  The claim a network's tenant has on each of these nodes, by id.

  `at` is when the tenant came to have the node: when it registered, for the
  tenant that enrolled it, and when it was attached, for one that was given it
  later. `enrollment_id` is the enrollment that made the claim, which names
  this claim among every one the tenant has had on the node, and is what the
  tenant takes back to end this one and no other
  (`Sixnet.Overlay.Nodes.release_enrolled/5`).

  Only a claim of the tenant's own answers. The platform's gateway is in
  every network and was claimed by nobody there, and a node the tenant has let
  go of is no longer its to date, so neither is in the map.
  """
  @spec claims_in([Ecto.UUID.t()], Ecto.UUID.t()) ::
          %{Ecto.UUID.t() => %{at: DateTime.t(), enrollment_id: Ecto.UUID.t() | nil}}
  def claims_in([], _network_id), do: %{}

  def claims_in(node_ids, network_id) do
    Repo.all(
      from(claim in subquery(live_in(network_id)),
        where: claim.node_id in ^Enum.uniq(node_ids),
        select: {claim.node_id, %{at: claim.claimed_at, enrollment_id: claim.enrollment_id}}
      )
    )
    |> Map.new()
  end

  @doc "The node as one claim has it. See `seen_in/2`."
  @spec view(Node.t(), NodeClaim.t() | nil) :: Node.t()
  def view(%Node{} = node, nil) do
    %{
      node
      | name: @unclaimed,
        status: :revoked,
        machine_id: nil,
        user_id: nil,
        case_runtime_id: nil
    }
  end

  def view(%Node{} = node, %NodeClaim{} = claim) do
    %{
      node
      | name: claim.name,
        status: if(is_nil(claim.ended_at), do: node.status, else: :revoked),
        machine_id: claim.machine_id,
        user_id: claim.user_id,
        case_runtime_id: claim.case_runtime_id
    }
  end

  # The claims that may answer for these nodes to this tenant, best first: its
  # own live one, the platform's, then the last of its own to end.
  defp answering(node_ids, tenant_id) do
    platform = Network.platform_id()

    Repo.all(
      from(claim in NodeClaim,
        left_join: machine in Subject,
        on: machine.id == claim.machine_id,
        where: claim.node_id in ^node_ids,
        where:
          fragment("? IS NOT DISTINCT FROM ?", claim.tenant_id, type(^tenant_id, :binary_id)) or
            (is_nil(claim.ended_at) and is_nil(claim.tenant_id) and
               machine.organization_id == ^platform),
        order_by: [
          desc: is_nil(claim.ended_at),
          asc: is_nil(claim.tenant_id),
          desc: claim.claimed_at,
          desc: claim.id
        ]
      )
    )
  end

  @doc """
  Whether this node may hold a place in this network: it is live, and the
  network's tenant has a live claim on it or it is the platform's own.
  """
  @spec claimed_in?(Node.t(), Ecto.UUID.t()) :: boolean()
  def claimed_in?(%Node{} = node, network_id), do: seen_in(node, network_id).status == :active

  @doc "A node's live claims, the one it has had longest first."
  @spec live(Ecto.UUID.t()) :: [NodeClaim.t()]
  def live(node_id), do: node_id |> live_query() |> Repo.all()

  @doc """
  The claim a node has had longest, or nil. The one to ask where a node has to
  be one tenant's: its home network, or the single lease a relay gives it.
  """
  @spec oldest(Ecto.UUID.t()) :: NodeClaim.t() | nil
  def oldest(node_id), do: node_id |> live_query() |> limit(1) |> Repo.one()

  defp live_query(node_id) do
    from(claim in NodeClaim,
      where: claim.node_id == ^node_id and is_nil(claim.ended_at),
      order_by: [asc: claim.claimed_at, asc: claim.id]
    )
  end

  @doc "The claim an enrollment made, while it is live, or nil."
  @spec live_by(Ecto.UUID.t()) :: NodeClaim.t() | nil
  def live_by(enrollment_id) do
    Repo.one(
      from(claim in NodeClaim,
        where: claim.enrollment_id == ^enrollment_id and is_nil(claim.ended_at)
      )
    )
  end

  @doc "The live nodes a machine had before this claim of its, the oldest first."
  @spec older(NodeClaim.t()) :: [Ecto.UUID.t()]
  def older(%NodeClaim{id: id, machine_id: machine_id, claimed_at: at})
      when is_binary(machine_id) do
    Repo.all(
      from(claim in NodeClaim,
        join: node in Node,
        on: node.id == claim.node_id and node.status == :active,
        where: claim.machine_id == ^machine_id and is_nil(claim.ended_at),
        where: claim.claimed_at < ^at or (claim.claimed_at == ^at and claim.id < ^id),
        order_by: [asc: claim.claimed_at, asc: claim.id],
        select: claim.node_id
      )
    )
  end

  @doc "The tenant's live claim on a node, or nil."
  @spec live_for(Ecto.UUID.t(), tenant_id()) :: NodeClaim.t() | nil
  def live_for(node_id, tenant_id),
    do: node_id |> live() |> Enum.find(&(&1.tenant_id == tenant_id))

  @doc """
  The network a claim is told of in where its node has no place: its machine's
  or runtime's own, or its enrollment's for a person's. The import moves a
  machine and not its enrollment, so the machine's own comes first. Nil for a
  person's claim that names no enrollment, since a person belongs to no one
  network.
  """
  @spec home(NodeClaim.t()) :: Ecto.UUID.t() | nil
  def home(%NodeClaim{id: id}) do
    Repo.one(
      from(claim in NodeClaim,
        left_join: enrollment in assoc(claim, :enrollment),
        left_join: machine in assoc(claim, :machine),
        left_join: runtime in assoc(claim, :case_runtime),
        where: claim.id == ^id,
        select:
          coalesce(
            coalesce(machine.organization_id, runtime.organization_id),
            enrollment.organization_id
          )
      )
    )
  end

  @doc """
  The tenant that enrolled the node, as `{:ok, tenant_id}`, or `:none` for a
  node nobody claimed. Its claim may have ended.
  """
  @spec enroller(Ecto.UUID.t()) :: {:ok, tenant_id()} | :none
  def enroller(node_id) do
    Repo.one(
      from(claim in NodeClaim,
        where: claim.node_id == ^node_id,
        order_by: ^first_made(),
        limit: 1,
        select: {:ok, claim.tenant_id}
      )
    ) || :none
  end

  # The enrolling claim first. It is made with the node, when nothing is
  # stored, and records no numbers; a claim on a node that is already there
  # records the node's newest stored numbers, 0 where it has none
  # (`Sixnet.Overlay.Nodes.claim/3`). So the claim that recorded none comes
  # before every one that did, and no date says which was first.
  #
  # A claim made before those numbers were kept recorded none either. Among
  # the claims with none it is the dates that say which was first, as they
  # did for every claim before.
  defp first_made do
    [
      desc: dynamic([claim], is_nil(claim.stored_world)),
      asc: dynamic([claim], claim.claimed_at),
      asc: dynamic([claim], claim.id)
    ]
  end

  @typedoc """
  A claim as the numbering of a shared device reads it: when it was made, and
  the numbers of the node's newest stored World and config then, nil in a
  claim made before those were kept.
  """
  @type made :: %{
          at: DateTime.t(),
          world: non_neg_integer() | nil,
          config: non_neg_integer() | nil
        }

  @doc """
  Every claim there has been on each of these nodes: whose it was, nil for
  one with no tenant, and how it was made. The first is the enrolling one, as
  `enroller/1` has it. After it the claims that recorded no numbers, earliest
  first, and then those that did, whose order says nothing: read their
  numbers. In one read.
  """
  @spec order([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => [{tenant_id(), made()}]}
  def order(node_ids) do
    from(claim in NodeClaim,
      where: claim.node_id in ^node_ids,
      order_by: ^first_made(),
      select:
        {claim.node_id,
         {claim.tenant_id,
          %{at: claim.claimed_at, world: claim.stored_world, config: claim.stored_config}}}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "Whether the tenant is the one that enrolled the node."
  @spec enrolled_for?(Ecto.UUID.t(), tenant_id()) :: boolean()
  def enrolled_for?(node_id, tenant_id), do: enroller(node_id) == {:ok, tenant_id}

  @doc "Whether the tenant has ever claimed the node."
  @spec ever?(Ecto.UUID.t(), tenant_id()) :: boolean()
  def ever?(node_id, tenant_id) do
    Repo.exists?(
      from(claim in NodeClaim,
        where: claim.node_id == ^node_id,
        where: fragment("? IS NOT DISTINCT FROM ?", claim.tenant_id, type(^tenant_id, :binary_id))
      )
    )
  end

  @doc """
  Whether a tenant other than this one has ever claimed the node. Its claim
  may have ended.
  """
  @spec another?(Ecto.UUID.t(), tenant_id()) :: boolean()
  def another?(node_id, tenant_id) do
    Repo.exists?(
      from(claim in NodeClaim,
        where: claim.node_id == ^node_id,
        where: fragment("? IS DISTINCT FROM ?", claim.tenant_id, type(^tenant_id, :binary_id))
      )
    )
  end

  @doc """
  Everyone that has ever claimed the node: each tenant's id once, and nil
  once where a claim has no tenant. Their claims may have ended.
  """
  @spec claimants(Ecto.UUID.t()) :: [tenant_id()]
  def claimants(node_id) do
    Repo.all(
      from(claim in NodeClaim,
        where: claim.node_id == ^node_id,
        distinct: true,
        select: claim.tenant_id
      )
    )
  end

  @doc "The nodes more than one has ever claimed, as `claimants/1` counts them."
  @spec shared() :: [Ecto.UUID.t()]
  def shared, do: Repo.all(from(claim in shared_query(), order_by: claim.node_id))

  @doc "`shared/0` as a query of node ids, for another query to read inside itself."
  @spec shared_query() :: Ecto.Query.t()
  def shared_query do
    from(claim in NodeClaim,
      group_by: claim.node_id,
      having: fragment("count(DISTINCT coalesce(?::text, ''))", claim.tenant_id) > 1,
      select: claim.node_id
    )
  end

  @doc "Those of these nodes a tenant other than this one has ever claimed, in one read."
  @spec others([Ecto.UUID.t()], tenant_id()) :: MapSet.t(Ecto.UUID.t())
  def others(node_ids, tenant_id) do
    from(claim in NodeClaim,
      where: claim.node_id in ^node_ids,
      where: fragment("? IS DISTINCT FROM ?", claim.tenant_id, type(^tenant_id, :binary_id)),
      distinct: true,
      select: claim.node_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc "The tenant a network belongs to."
  @spec tenant_of(Ecto.UUID.t()) :: tenant_id()
  def tenant_of(network_id),
    do:
      Repo.one(
        from(network in Network, where: network.id == ^network_id, select: network.tenant_id)
      )

  @doc """
  The live claims of a network's tenant, for a query to join on `node_id`.
  There is at most one for each node.
  """
  @spec live_in(Ecto.UUID.t()) :: Ecto.Query.t()
  def live_in(network_id) do
    from(claim in NodeClaim,
      join: network in Network,
      on:
        network.id == ^network_id and
          fragment("? IS NOT DISTINCT FROM ?", claim.tenant_id, network.tenant_id),
      where: is_nil(claim.ended_at)
    )
  end

  @doc """
  The live claims by a machine of the platform's, for a query to join on
  `node_id`: the nodes that are the platform's own machines, in whichever
  network they hold a place.

  The one rule for what the platform's machine is. A network's gateway is a
  listener on one (`Sixnet.Overlay.Grants.gateway_service/1`), and a tenant's
  policy opens nothing at one (`Sixnet.Overlay.Policies.platform_machines/1`).
  A tenant writes neither half of it: the claim is the platform's own, and the
  machine is in the platform's network, which no tenant's credential reaches.
  """
  @spec of_platform_machines() :: Ecto.Query.t()
  def of_platform_machines do
    from(claim in NodeClaim,
      join: machine in Subject,
      on: machine.id == claim.machine_id,
      where: is_nil(claim.ended_at),
      where: machine.organization_id == ^Network.platform_id()
    )
  end

  @doc """
  The ids of the nodes that a tenant has let go of, or that are gone, of those
  these machines had claimed for it, in the order they were claimed. `machines`
  is a query of subjects. A node the tenant still has, by one of these machines
  or by any other subject of its, is not among them.
  """
  @spec let_go(Ecto.Query.t(), Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def let_go(machines, tenant_id) do
    live =
      from(claim in NodeClaim,
        where: claim.node_id == parent_as(:claim).node_id,
        where: claim.tenant_id == ^tenant_id and is_nil(claim.ended_at)
      )

    Repo.all(
      from(claim in NodeClaim,
        as: :claim,
        where: claim.machine_id in subquery(select(machines, [machine], machine.id)),
        where: claim.tenant_id == ^tenant_id and not exists(live),
        group_by: claim.node_id,
        order_by: [asc: min(claim.claimed_at), asc: claim.node_id],
        select: claim.node_id
      )
    )
  end

  @doc "A subject's live nodes, in the order they were claimed, as its tenant has them."
  @spec active_nodes(:machine_id | :user_id | :case_runtime_id, Ecto.UUID.t()) :: [Node.t()]
  def active_nodes(owner, subject_id)
      when owner in [:machine_id, :user_id, :case_runtime_id] do
    from(claim in NodeClaim,
      join: node in Node,
      on: node.id == claim.node_id,
      where: field(claim, ^owner) == ^subject_id,
      where: is_nil(claim.ended_at) and node.status == :active,
      order_by: [asc: claim.claimed_at, asc: claim.id],
      select: {node, claim}
    )
    |> Repo.all()
    |> Enum.map(fn {node, claim} -> view(node, claim) end)
  end
end
