defmodule Sixnet.Overlay.ClaimExpiry do
  @moduledoc """
  When a tenant's claim on a person's device lapses, and what the network
  carries of the device while it has.

  A tenant may give its claim an expiry: when the device joins or is attached
  (`claim_expires_in` on the enrolment), and afterwards with
  `Sixnet.Overlay.Nodes.set_claim_expiry/5`. A claim with none never
  lapses, which is what a machine's, a runtime's and every claim made before
  this have.

  ## A lapse ends nothing

  A lapsed claim is still live. The device keeps its key, its credential, its
  grants and so its addresses and names, its services and every path to it and
  from it, each with whatever expiry of its own it had. Renewing the claim
  therefore restores nothing: it stops leaving them out.

  This is what closing a network does (`Sixnet.Overlay.RenderWorker`, "A
  closed organization"), asked of one device in one tenant. While the claim is
  lapsed the device's places in that tenant's networks are read as inactive:

    * `Sixnet.Overlay.RenderWorker` leaves them out of the device's own
      documents, and out of every other node's as an end of a path, whether
      the path is a reach grant or drawn by a network's policy. A device whose
      every place is lapsed or closed is given an empty World and is not
      removed from the head;
    * `Sixnet.Overlay.Ingress.admit/2` refuses a call from one of those
      addresses with `:claim_expired`;
    * `Sixnet.Overlay.Inspection` leaves the device out of the map and
      answers `check` with `claim_expired`.

  ## One tenant's

  The expiry is the claim's and a claim is one tenant's, so a lapse takes the
  device out of that tenant's networks and no other's. A device two tenants
  have keeps its places, addresses and paths in the second's while the first's
  has lapsed, and neither can set, move or read the other's expiry: the writer
  finds a tenant's own live claim and nothing else.

  ## The clock decides, and a job records

  A claim is lapsed from the instant `expires_at` passes: every reader here
  takes a `now` and compares, as `Sixnet.Overlay.ReachGrants` does for a
  path. Recording the lapse is what has the documents rendered again, which
  is when the head and the peers are told. A job for the claim's own
  deadline records it (`Sixnet.Overlay.ClaimLapseWorker`), and
  `Sixnet.Overlay.ClaimExpirySweeper`, each minute, gives the claims that
  fall due soon their jobs and records whatever is due and unrecorded, a
  lapse whose job was lost among them.

  Both read the database's clock (`clock/0`), as the renderer does, and a
  recorded lapse is a lapse to every reader until a renewal clears it. So a
  render that follows a recorded lapse always leaves the device out, however
  the clocks of the machines differ.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo

  @doc """
  The database's clock, which is the one a render is judged by
  (`Sixnet.Overlay.Render.Store.clock/1`). The sweep and the writers that
  decide whether a claim crossed into a lapse read this one too: a lapse
  recorded by a clock that runs ahead of the renderer's would be rendered as
  no lapse, and never looked at again.
  """
  @spec clock() :: DateTime.t()
  def clock do
    %Postgrex.Result{rows: [[%DateTime{} = at]]} = Repo.query!("SELECT clock_timestamp()", [])
    at
  end

  @doc """
  Whether a claim has lapsed at `now`. One that has ended has not: it is over.
  One whose lapse is recorded has, whatever the clock says, until a renewal
  clears the record.
  """
  @spec lapsed?(NodeClaim.t(), DateTime.t()) :: boolean()
  def lapsed?(%NodeClaim{ended_at: nil, expires_at: %DateTime{}, lapsed_at: %DateTime{}}, _now),
    do: true

  def lapsed?(%NodeClaim{ended_at: nil, expires_at: %DateTime{} = expires_at}, now),
    do: DateTime.compare(expires_at, now) != :gt

  def lapsed?(%NodeClaim{}, _now), do: false

  @doc """
  Whether setting a claim's expiry to `wanted` changes it. Later than `held`
  does, and so does never (`nil`). Earlier does only when `shorten?` says the
  tenant means it, and for that a claim that never lapses is the latest there
  is. The same expiry changes nothing.
  """
  @spec moves?(DateTime.t() | nil, DateTime.t() | nil, boolean()) :: boolean()
  def moves?(nil, nil, _shorten?), do: false
  def moves?(%DateTime{}, nil, _shorten?), do: true
  def moves?(nil, %DateTime{}, shorten?), do: shorten?

  def moves?(%DateTime{} = held, %DateTime{} = wanted, shorten?) do
    case DateTime.compare(wanted, held) do
      :gt -> true
      :eq -> false
      :lt -> shorten?
    end
  end

  @doc """
  These grants with every lapsed place read as inactive. Each must have its
  `:organization` loaded, which says whose tenant the place is in. The rows
  are not changed.
  """
  @spec view([NodeGrant.t()], DateTime.t()) :: [NodeGrant.t()]
  def view([], _now), do: []

  def view(grants, %DateTime{} = now) do
    lapsed = grants |> Enum.map(& &1.node_id) |> Enum.uniq() |> lapsed_claims(now)

    if MapSet.size(lapsed) == 0 do
      grants
    else
      Enum.map(grants, fn %NodeGrant{organization: %Network{tenant_id: tenant_id}} = grant ->
        if MapSet.member?(lapsed, {grant.node_id, tenant_id}),
          do: %{grant | status: :inactive},
          else: grant
      end)
    end
  end

  @doc """
  Whether the claim a node's place in this network stands on has lapsed, by
  the database's clock and in the one query: what the listener asks of every
  call a device makes, so that it refuses by the clock the render is made by.
  """
  @spec lapsed_place?(Ecto.UUID.t(), Network.t()) :: boolean()
  def lapsed_place?(node_id, %Network{tenant_id: tenant_id} = network),
    do: MapSet.member?(lapsed([{node_id, network}]), {node_id, tenant_id})

  @doc """
  Those of these places, each a node's id and the network it is in, that
  `lapsed_place?/2` says have lapsed, as `{node_id, tenant_id}`.
  """
  @spec lapsed([{Ecto.UUID.t(), Network.t()}]) :: MapSet.t({Ecto.UUID.t(), Ecto.UUID.t() | nil})
  def lapsed(places) do
    asked =
      MapSet.new(places, fn {node_id, %Network{tenant_id: tenant_id}} -> {node_id, tenant_id} end)

    node_ids = places |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    node_ids |> lapsed_claims(:database) |> MapSet.intersection(asked)
  end

  # `{node_id, tenant_id}` for each lapsed claim on these nodes.
  defp lapsed_claims(node_ids, now) do
    from(claim in NodeClaim,
      where: claim.node_id in ^node_ids and is_nil(claim.ended_at),
      where: not is_nil(claim.expires_at),
      select: {claim.node_id, claim.tenant_id}
    )
    |> passed(now)
    |> Repo.all()
    |> MapSet.new()
  end

  defp passed(claims, %DateTime{} = now),
    do: where(claims, [claim], claim.expires_at <= ^now or not is_nil(claim.lapsed_at))

  defp passed(claims, :database) do
    where(
      claims,
      [claim],
      claim.expires_at <= fragment("(clock_timestamp() AT TIME ZONE 'UTC')") or
        not is_nil(claim.lapsed_at)
    )
  end

  @doc """
  The live claims on a node that have an expiry, as `{claim, lapsed?}`, the
  one it has had longest first: what a device is told of itself.
  """
  @spec of_node(Ecto.UUID.t(), DateTime.t()) :: [{NodeClaim.t(), boolean()}]
  def of_node(node_id, %DateTime{} = now) do
    from(claim in NodeClaim,
      where: claim.node_id == ^node_id and is_nil(claim.ended_at),
      where: not is_nil(claim.expires_at),
      order_by: [asc: claim.claimed_at, asc: claim.id]
    )
    |> Repo.all()
    |> Enum.map(&{&1, lapsed?(&1, now)})
  end

  @doc "The live claims whose lapse nothing has recorded yet, oldest id first."
  @spec due(DateTime.t(), pos_integer()) :: [NodeClaim.t()]
  def due(%DateTime{} = now, limit) do
    Repo.all(
      from(claim in NodeClaim,
        where: is_nil(claim.ended_at) and is_nil(claim.lapsed_at),
        where: not is_nil(claim.expires_at) and claim.expires_at <= ^now,
        order_by: [asc: claim.id],
        limit: ^limit
      )
    )
  end
end
