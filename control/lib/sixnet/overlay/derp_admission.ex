defmodule Sixnet.Overlay.DerpAdmission do
  @moduledoc """
  Who the DERP relay admits, and what the lease it is given says
  (`docs/plans/2026-11-24-derp-admission.md`, "Admission").

  `authorize/3` answers one node key for the relay that asked, read fresh on
  each call. Phoenix keeps no cache: the relay does.

  ## The region is the relay's

  A lease names the region it is good in, and a relay refuses one that is not
  its own. That region is the caller's: the one the asking relay's credential
  is bound to (`Sixnet.Overlay.DerpRegions`), never one read from the map
  nodes are given. So two relays are each answered for their own region, and a
  relay the map does not name is answered all the same. Who is admitted does
  not depend on the region. A revocation names none and covers the key at
  every relay.

  - **A lease** for a node's current key: a `node_keys` interval still open,
    on an `active` node. No grant is required, so a node is admitted the
    moment head's register callback commits, before `GrantWorker` grants it.
    A closed organization's nodes are not refused here; gate 15 takes their
    egress.
  - **A revocation** for a key whose interval has closed: its
    `derp_revocations` row, written in the transaction that closed it.
  - **`{:error, :unknown_node}`** for anything else. Never a revocation for a
    key nobody holds: the relay keeps at most 10,000 revocations, and
    answering every made-up key with one would let anyone push real ones out.

  ## The lease

  The policy revision is the interval's `active_from` in microseconds. A
  revocation carries the interval's `active_until`, never earlier, so it
  covers every lease ever signed for the key, whichever was written first.
  A key has one interval ever (`node_keys`' unique index), so no later lease
  can carry a higher revision than an old revocation.

  ## Owner kinds

  - `platform` (R1) is a typed role, read fresh on each call: the node holding
    the platform's approved `gateway` listener
    (`Sixnet.Overlay.Platform.gateway_node/0`), or a configured runner's
    host node (`Sixnet.Overlay.ComputerRunners`). A platform relay would
    be a third role by a mark of its own; no such mark exists, so no node
    holds it. Owning a machine in the platform organization is never enough:
    every staff member belongs to it.
  - `computer@<runner id>` for a computer's own node: the node its join
    trade enrolled, while the computer is live and placed on a configured
    runner (`Sixnet.Overlay.ComputerNodes`, the answer the World's
    `computer` and head's register check share). Any other node of that
    machine, such as one a manager enrolled by hand, is `machine`.
  - `machine`, `user` and `runtime` by the node's owner.

  A node of a machine made for a computer that is now revoked or retired gets
  no lease: `{:error, :unknown_node}` (check 3, `ComputerNodes.ended?/1`).
  Nothing is confined before DA-4.

  The organization is the owning machine's or run's, and `user:<id>` for a
  person's node, which may span organizations. A node several tenants have is
  leased as the one that has had it longest (`Sixnet.Overlay.NodeClaims`): a
  key has one lease.
  """

  import Ecto.Query

  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.ComputerNodes
  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.DerpRevocation
  alias Sixnet.Overlay.DerpRevocations
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.Platform
  alias Sixnet.Repo

  @lease_ms :timer.minutes(10)
  @quota_revision 1

  # Above today's peaks, so no limit binds yet. A node holds one connection,
  # two across a reconnect. Production's largest owner holds four active nodes
  # (2026-11-24). DERPEX reads a connection limit of 0 as "none admitted", but
  # a byte rate of 0 as unmetered, and nothing meters DERP bytes yet.
  # DERPEX's own per-source limits still apply. A metered quota is a new
  # `quota_revision`.
  @limits %{
    node_connection_limit: 8,
    organization_connection_limit: 1_024,
    node_bytes_per_second: 0,
    node_byte_burst: 0,
    organization_bytes_per_second: 0,
    organization_byte_burst: 0
  }
  @telemetry [:sixnet, :overlay, :derp, :authorize]

  @type lease :: %{
          node_key: <<_::256>>,
          node_id: Ecto.UUID.t(),
          organization: String.t(),
          owner_kind: String.t(),
          deployment: String.t(),
          region_id: pos_integer(),
          policy_revision: non_neg_integer(),
          quota_revision: pos_integer(),
          issued_at: DateTime.t(),
          expires_at: DateTime.t(),
          node_connection_limit: non_neg_integer(),
          organization_connection_limit: non_neg_integer(),
          node_bytes_per_second: non_neg_integer(),
          node_byte_burst: non_neg_integer(),
          organization_bytes_per_second: non_neg_integer(),
          organization_byte_burst: non_neg_integer()
        }

  @doc "How long a lease runs from its signing, in milliseconds."
  @spec lease_ms() :: pos_integer()
  def lease_ms, do: @lease_ms

  @doc """
  Answers the question a relay serving `region_id` asks about one 32-byte node
  key.

  Emits `#{inspect(@telemetry)}` with the outcome (`lease`, `revocation` or
  `unknown`) and the owner kind as a metric label: `computer@<runner id>` is
  labelled `computer`, so no runner id becomes a series.
  """
  @spec authorize(<<_::256>>, pos_integer(), DateTime.t()) ::
          {:lease, lease()} | {:revocation, DerpRevocation.t()} | {:error, :unknown_node}
  def authorize(<<_::256>> = node_key, region_id, %DateTime{} = now)
      when is_integer(region_id) and region_id in 1..0xFFFF do
    node_key
    |> answer(region_id, now)
    |> tap(&measure/1)
  end

  defp answer(node_key, region_id, now) do
    text = "nodekey:" <> Base.encode16(node_key, case: :lower)

    case current(text) do
      nil ->
        {:error, :unknown_node}

      {%NodeKey{active_until: nil} = key, %Node{status: :active} = node} ->
        live(key, node, region_id, now)

      {%NodeKey{active_until: nil}, %Node{}} ->
        {:error, :unknown_node}

      {%NodeKey{}, %Node{}} ->
        {:revocation, %DerpRevocation{} = DerpRevocations.for_key(text)}
    end
  end

  defp live(key, node, region_id, now) do
    node = claimed(node)

    if ComputerNodes.ended?(node),
      do: {:error, :unknown_node},
      else: lease(key, node, region_id, now)
  end

  # A relay gives a key one lease, with one owner to count it against. A node
  # several tenants have is counted against the one that has had it longest.
  # One no claim names is still its enroller's.
  defp claimed(%Node{} = node) do
    case NodeClaims.oldest(node.id) do
      nil -> node
      claim -> NodeClaims.view(node, claim)
    end
  end

  defp current(text) do
    Repo.one(
      from(key in NodeKey,
        join: node in Node,
        on: node.id == key.node_id,
        where: key.node_key == ^text,
        select: {key, node}
      )
    )
  end

  defp lease(key, node, region_id, now) do
    {kind, organization} = owner(node)
    "nodekey:" <> hex = key.node_key

    {:lease,
     Map.merge(@limits, %{
       node_key: Base.decode16!(hex, case: :lower),
       node_id: node.id,
       organization: organization,
       owner_kind: kind,
       deployment: deployment(),
       region_id: region_id,
       policy_revision: DateTime.to_unix(key.active_from, :microsecond),
       quota_revision: @quota_revision,
       issued_at: now,
       expires_at: DateTime.add(now, @lease_ms, :millisecond)
     })}
  end

  @doc """
  The owner kind and organization a node's lease carries. See the moduledoc.
  """
  @spec owner(Node.t()) :: {String.t(), String.t()}
  def owner(%Node{} = node) do
    node = claimed(node)
    kind = if platform?(node), do: "platform", else: owner_kind(node)
    {kind, organization(node)}
  end

  defp platform?(%Node{id: node_id}) do
    gateway_node?(node_id) or ComputerRunners.host_node?(node_id)
  end

  defp gateway_node?(node_id) do
    case Platform.gateway_node() do
      %Node{id: ^node_id} -> true
      _other -> false
    end
  end

  defp owner_kind(%Node{machine_id: machine_id} = node) when is_binary(machine_id) do
    case ComputerNodes.of(node) do
      {:computer, runner} -> "computer@" <> runner
      :none -> "machine"
    end
  end

  defp owner_kind(%Node{user_id: user_id}) when is_binary(user_id), do: "user"
  defp owner_kind(%Node{case_runtime_id: run_id}) when is_binary(run_id), do: "runtime"

  defp organization(%Node{machine_id: machine_id}) when is_binary(machine_id),
    do:
      Repo.one!(
        from(machine in Subject,
          where: machine.id == ^machine_id,
          select: machine.organization_id
        )
      )

  defp organization(%Node{user_id: user_id}) when is_binary(user_id), do: "user:" <> user_id

  defp organization(%Node{case_runtime_id: run_id}) when is_binary(run_id),
    do: Repo.one!(from(run in Subject, where: run.id == ^run_id, select: run.organization_id))

  defp deployment, do: Application.fetch_env!(:sixnet, :deploy_destination)

  defp measure(answer) do
    :telemetry.execute(@telemetry, %{count: 1}, labels(answer))
  end

  defp labels({:lease, %{owner_kind: kind}}),
    do: %{outcome: :lease, owner_kind: metric_kind(kind)}

  defp labels({:revocation, _revocation}), do: %{outcome: :revocation, owner_kind: nil}
  defp labels({:error, :unknown_node}), do: %{outcome: :unknown, owner_kind: nil}

  defp metric_kind("computer@" <> _runner), do: "computer"
  defp metric_kind(kind), do: kind
end
