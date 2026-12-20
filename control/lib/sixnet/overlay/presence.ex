defmodule Sixnet.Overlay.Presence do
  @moduledoc """
  One ephemeral row per node: last seen, running version, declared capver,
  legacy endpoint/home-relay summary, and measured per-peer observations.

  A heartbeat is an upsert on `node_id` — the row is overwritten in place, and
  `last_seen_at` is stamped here rather than taken from the node, because a
  clock the thing being measured controls is not a measurement. It writes only
  what the node says about itself: `last_probe_at` and `last_probe_ok` are S4's
  gateway probe's and this call leaves them exactly as it found them.

  Deliberately **not** a ledger, and `Sixnet.Overlay.NodePresence` says why.

  ## What a heartbeat announces

  A heartbeat whose node-said columns differ from the row it replaces — or
  the first one, or the first after more than 120 s of silence, when the page
  had drawn the node stale — announces `node_presence` to every organization
  the node holds an active grant in, so a Network page redraws its topology
  now rather than at its 30-second refresh. An unchanged heartbeat announces
  nothing: `last_seen_at`, `network_reported_at` and `updated_at` move on
  every beat and are not what anybody is looking at.

  The same is kept as `presence` in the events feed (`Sixnet.Events.Feed`) of
  each tenant that has the node, in the transaction that writes the row. The
  platform's gateway is no tenant's and is in every network, so it is in no
  tenant's feed. A node that goes quiet says nothing, so nothing is announced:
  a reader tells that from `last_seen_at`.

  ## A heartbeat is total, not a patch

  Every column in `@heartbeat_columns` is written on **every** beat, from the
  attrs the node sent. A field the node leaves out is not "unchanged", it is
  `nil` — because a heartbeat is the node's whole current answer to "what are
  you and what are you listening on", and merging it with the last one would
  leave a service the node has stopped publishing in the row forever, looking
  live. The row is a snapshot of the last thing we heard, and half a snapshot
  is worse than none.

  So a node with less to say must still say all of it. The two probe columns
  are the exception that proves the rule: they are not the node's to speak
  for, so they are not in the set at all.

  ## Silence is not death

  A sprite pauses when idle and **overlay traffic does not wake it**
  (`protocol/spikes/2026-08-28-tsnet-in-sprite.md`): after ~90 s with no exec
  output the tsnet process is frozen and every dial from outside times out. One
  exec unfroze it and the path recovered in ~10 s.

  So heartbeats from a paused case node stop while the case is perfectly
  healthy, and "isolated since T" would fire for it. Only the Sprites API can
  tell **suspended** from **isolated**, never silence; this table only reports
  what it last heard.
  """

  import Ecto.Changeset
  import Ecto.Query

  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.LocalAddress
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.AfterCommit
  alias Sixnet.Events
  alias Sixnet.Events.Feed
  alias Sixnet.Subjects
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  @typedoc "What a node last said of itself, as its own tenant reads it."
  @type report :: %{
          last_seen_at: DateTime.t() | nil,
          local_addresses: [LocalAddress.t()],
          relayed: boolean() | nil,
          home_derp: String.t() | nil,
          capver: integer() | nil,
          connector_version: String.t() | nil
        }

  # Everything a heartbeat is allowed to overwrite, and nothing else. The two
  # probe columns are absent on purpose: a node's heartbeat may not silently
  # rewrite the mothership's own measurement of it.
  @heartbeat_columns [
    :last_seen_at,
    :version,
    :capver,
    :endpoint,
    :relayed,
    :addresses,
    :services,
    :network_report_version,
    :network_reported_at,
    :home_derp,
    :peer_paths,
    :local_addresses,
    :updated_at
  ]

  # Four missed 30-second heartbeats: where the Network page draws a node's
  # report stale (`Sixnet.Overlay.Inspection`).
  @stale_seconds 120

  # What a heartbeat says that a person on the Network page can see change.
  @observed [
    :version,
    :capver,
    :endpoint,
    :relayed,
    :addresses,
    :services,
    :network_report_version,
    :home_derp,
    :peer_paths,
    :local_addresses
  ]

  @doc """
  Records a heartbeat from `node`, and returns the row it wrote.

  `attrs` carries what the node says about itself: its `:version`, its
  `:capver`, the `:endpoint` it is reachable at, whether the path is
  `:relayed`, its `:addresses` and the `:services` it is listening on. String
  keys are accepted, because a heartbeat arrives as decoded JSON and nothing
  between the wire and here atomises it.

  The node's claims are cast first and the two server-owned columns are put on
  after, so neither can be spoken for by the heartbeat: `node_id` is the node
  that presented the credential, and `last_seen_at` is our clock — a clock the
  thing being measured controls is not a measurement.
  """
  @spec record(Node.t(), map()) :: {:ok, NodePresence.t()} | {:error, Ecto.Changeset.t()}
  def record(%Node{id: node_id}, attrs) do
    now = DateTime.utc_now()
    previous = Repo.get_by(NodePresence, node_id: node_id)
    changeset = NodePresence.changeset(%NodePresence{}, attrs)
    report_time = if get_field(changeset, :network_report_version) == 1, do: now

    heartbeat =
      changeset
      |> put_change(:node_id, node_id)
      |> put_change(:last_seen_at, now)
      |> put_change(:network_reported_at, report_time)

    AfterCommit.transact(fn ->
      heartbeat
      |> Repo.insert(
        on_conflict: {:replace, @heartbeat_columns},
        conflict_target: [:node_id],
        returning: true
      )
      |> announce_change(previous, now)
    end)
  end

  @doc """
  What each of these nodes last said of itself, by id, blank for one not heard
  from. A node's own networks' addresses are in it, so it is for the tenant
  that has the node and nobody else.
  """
  @spec reports([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => report()}
  def reports(node_ids) do
    heard =
      from(presence in NodePresence, where: presence.node_id in ^node_ids)
      |> Repo.all()
      |> Map.new(&{&1.node_id, &1})

    Map.new(node_ids, &{&1, report(Map.get(heard, &1, %NodePresence{}))})
  end

  defp report(%NodePresence{} = presence) do
    presence
    |> Map.take([:last_seen_at, :local_addresses, :relayed, :home_derp, :capver])
    |> Map.put(:connector_version, presence.version)
  end

  @doc """
  Whether an active node of this machine's has joined the network, or been
  heard from, since `at`. A node that joined before and has been silent since is
  not: its row outlives the road it came by.
  """
  @spec machine_seen_since?(Ecto.UUID.t(), DateTime.t()) :: boolean()
  def machine_seen_since?(machine_id, %DateTime{} = at) do
    Repo.exists?(
      from(node in Node,
        join: claim in NodeClaim,
        on: claim.node_id == node.id and is_nil(claim.ended_at),
        left_join: presence in NodePresence,
        on: presence.node_id == node.id,
        where: claim.machine_id == ^machine_id and node.status == :active,
        where: claim.claimed_at > ^at or presence.last_seen_at > ^at
      )
    )
  end

  @doc """
  When a subject's live nodes last joined and were last heard from, over all of
  them: `nil` for neither. A computer's nodes are those of the machines made for
  it in its own network.

  `machine_seen_since?/2` is either of the two being after its `at`.
  """
  @spec of_subject(Subject.t()) :: %{
          joined_at: DateTime.t() | nil,
          last_seen_at: DateTime.t() | nil
        }
  def of_subject(%Subject{} = subject) do
    from(node in Node,
      join: claim in NodeClaim,
      as: :claim,
      on: claim.node_id == node.id and is_nil(claim.ended_at),
      left_join: presence in NodePresence,
      on: presence.node_id == node.id,
      where: node.status == :active,
      select: %{joined_at: max(claim.claimed_at), last_seen_at: max(presence.last_seen_at)}
    )
    |> claimed_by(subject)
    |> Repo.one!()
  end

  defp claimed_by(query, %Subject{kind: "machine", id: id}),
    do: where(query, [claim: claim], claim.machine_id == ^id)

  defp claimed_by(query, %Subject{kind: "runtime", id: id}),
    do: where(query, [claim: claim], claim.case_runtime_id == ^id)

  # Its own network's alone: a `computer_id` is no reference, and another
  # tenant's machine may name this one.
  defp claimed_by(query, %Subject{kind: "computer"} = computer) do
    machines = from(machine in Subjects.machines_of(computer), select: machine.id)
    where(query, [claim: claim], claim.machine_id in subquery(machines))
  end

  defp announce_change({:ok, presence} = recorded, previous, now) do
    if observed(previous) != observed(presence) or silent?(previous, now),
      do: announce(presence.node_id)

    recorded
  end

  defp announce_change(refused, _previous, _now), do: refused

  defp silent?(nil, _now), do: false

  defp silent?(%NodePresence{last_seen_at: last_seen_at}, now),
    do: DateTime.diff(now, last_seen_at, :second) > @stale_seconds

  defp observed(nil), do: nil
  defp observed(%NodePresence{} = presence), do: Map.take(presence, @observed)

  # One hint per organization the node is live in.
  defp announce(node_id) do
    node_id
    |> Grants.active_organization_ids()
    |> Enum.each(fn org_id ->
      AfterCommit.run(
        fn ->
          Events.changed(org_id, "node_presence", :update,
            id: node_id,
            source: "overlay_presence"
          )
        end,
        key: {:node_presence, org_id, node_id}
      )
    end)

    node_id |> claimed_network_ids() |> Enum.each(&Feed.record(&1, "presence", node_id))
  end

  # The networks a node is live in whose tenant has it.
  defp claimed_network_ids(node_id) do
    Repo.all(
      from(grant in NodeGrant,
        join: network in Network,
        on: network.id == grant.organization_id,
        join: claim in NodeClaim,
        on: claim.node_id == grant.node_id and claim.tenant_id == network.tenant_id,
        where: grant.node_id == ^node_id and grant.status == :active,
        where: is_nil(claim.ended_at),
        order_by: network.id,
        select: network.id
      )
    )
  end

  @doc """
  Records what `Sixnet.Overlay.Gateway.Probe` saw, and nothing else.

  The two probe columns and `updated_at`; every column a heartbeat owns is
  left exactly as the node last set it, which is the other half of the split
  `@heartbeat_columns` makes from this side.

  It **updates and never inserts**, so `:no_presence` is a real answer: a node
  that has never sent a heartbeat has no row, `last_seen_at` is `NOT NULL`, and
  the only value this could put there would be one nobody observed. A clock we
  made up is not a measurement — the same reason `record/2` stamps its own
  rather than the node's. The count is the caller's to report; nothing about a
  node we have never heard from is news.
  """
  @spec record_probe(Ecto.UUID.t(), boolean()) :: :recorded | :no_presence
  def record_probe(node_id, reachable?) when is_binary(node_id) and is_boolean(reachable?) do
    now = DateTime.utc_now()

    {count, nil} =
      NodePresence
      |> where([presence], presence.node_id == ^node_id)
      |> Repo.update_all(set: [last_probe_at: now, last_probe_ok: reachable?, updated_at: now])

    if count == 1, do: :recorded, else: :no_presence
  end

  @doc """
  The active case node for `run` that has reported presence, or `:not_yet`.

  A build waits on this after launching the connector: it is the mothership's
  own evidence the sandbox joined, joining `nodes` (by `case_runtime_id`,
  `status: :active`) to the ephemeral `node_presence` row. The presence row is
  what a heartbeat writes (`record/2`), so its existence means the node has
  spoken at least once.

  Freshness is deliberately not checked here. The caller is polling a node that
  has just joined, whose first heartbeat is the signal it is waiting for — a
  staleness window would reject a row that is by definition seconds old.
  """
  @spec node_with_presence(Subject.t()) :: {:ok, Node.t()} | {:error, :not_yet}
  def node_with_presence(%Subject{kind: "runtime", id: run_id}) do
    query =
      from(node in Node,
        join: claim in NodeClaim,
        on: claim.node_id == node.id and is_nil(claim.ended_at),
        join: presence in NodePresence,
        on: presence.node_id == node.id,
        where: claim.case_runtime_id == ^run_id,
        where: node.status == :active,
        order_by: [desc: claim.claimed_at],
        limit: 1,
        select: {node, claim}
      )

    case Repo.one(query) do
      nil -> {:error, :not_yet}
      {%Node{} = node, claim} -> {:ok, NodeClaims.view(node, claim)}
    end
  end
end
