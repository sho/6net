defmodule Sixnet.Overlay.PlaceStanding do
  @moduledoc """
  What a network has for a person's device that its person keeps out: the place
  it would have there, written down and not made.

  A person's keeping a device out (`Sixnet.Overlay.PlaceAbsence`) and the
  network's decision about it are two facts, and neither undoes the other. While
  the device is absent it has no place that could say what the network decided, so
  this does, with no address and no name:

    * `:in`: it would have a place of its own. It had one when its person took it
      out, a decision let it in since, or its person's membership would have made
      it one.
    * `:removed`: the network has taken it out. No membership and no link gives
      it a place, as after `Sixnet.Overlay.UserGrants.end_place/4`.
    * `:left`: it was `:in`, and its person's membership has ended. Nothing of
      the network's stands, and what was decided before that does not either.

  With no standing, what the device's place says of itself holds: that nobody has
  given it one yet, or how the one it had was ended.

  One is of the claim the network's tenant has on the device, as an absence is,
  and counts for as long as that claim is live. It outlasts the absence, since the
  place comes by a job, and until then it is what the network has: the device
  does not wait for approval where it is `:in`, and can be taken out.

  ## It is said of one end of the place

  A standing names the last event that gave, brought back or ended the device's
  place there (`place_seq`, 0 for a device that never had one), and counts only
  while that is still the last. So one that a place has come and gone beside, made
  by a writer that knows of no standings, says nothing any more, and what the
  place says of itself holds.

  ## Who decided

  `decided_by` and `decided_at` are of a decision of the network's, and null where
  nobody made one: the device was in, or its person's membership would have had it
  in. The place that comes of a decision is made in the name of whoever took it
  (`Sixnet.Overlay.Grants`).

  ## What writes one

  Each under the person's lock and the network's grant lock:

    * `Sixnet.Overlay.UserGrants.keep_out/4`, where it ends a place of the
      device's own: `:in`;
    * `Sixnet.Overlay.UserGrants.put_place/4` and `end_place/4`, for a device with
      no place of its own: `:in` and `:removed`;
    * `Sixnet.Overlay.Grants`, where it would make a place and the device is
      absent: `:in`, over none and over `:left`;
    * `Sixnet.Overlay.UserGrants.reconcile_locked/2`, which every end of a
      membership runs: `:left`, of one that is `:in`.

  A place of the device's own that is made ends its standing, and so does the end
  of a place. Every reader asks the standing before it asks the place
  (`Sixnet.Overlay.UserGrants.taken_out?/3`).
  """

  use Sixnet.Schema

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Repo

  @type standing :: :in | :removed | :left

  # A place's other events, its tags' and its name's, neither give nor end it.
  @of_the_place ~w(granted reactivated deactivated)

  @primary_key false

  schema "place_standings" do
    belongs_to :claim, NodeClaim, primary_key: true
    belongs_to :organization, Network, primary_key: true
    field :standing, Ecto.Enum, values: [:in, :removed, :left]
    field :place_seq, :integer
    field :decided_by, :map
    field :decided_at, :utc_datetime_usec
  end

  @doc """
  The standing of the claim `:claim` in the network `:network`, for a query that
  has the two under those names.
  """
  @spec here() :: Ecto.Query.t()
  def here do
    from(held in __MODULE__,
      as: :held,
      where: held.claim_id == parent_as(:claim).id,
      where: held.organization_id == parent_as(:network).id,
      where: held.place_seq == subquery(last_of_the_place())
    )
  end

  @doc "As `here/0`, where it is this one."
  @spec here(standing()) :: Ecto.Query.t()
  def here(standing), do: where(here(), [held], held.standing == ^standing)

  # Of the device of `:claim`, in the network of `:held`.
  defp last_of_the_place do
    from(event in NodeGrantEvent,
      join: place in NodeGrant,
      on: place.id == event.node_grant_id,
      where: place.node_id == parent_as(:claim).node_id,
      where: place.organization_id == parent_as(:held).organization_id,
      where: event.kind in @of_the_place,
      select: coalesce(max(event.seq), 0)
    )
  end

  @doc "The device's standing in the network, or nil."
  @spec get(Ecto.UUID.t(), Ecto.UUID.t()) :: t() | nil
  def get(node_id, network_id), do: [node_id] |> held(network_id) |> Repo.one()

  @doc "What `get/2` says it is: `:in`, `:removed` or `:left`, or nil."
  @spec of(Ecto.UUID.t(), Ecto.UUID.t()) :: standing() | nil
  def of(node_id, network_id) do
    with %__MODULE__{standing: standing} <- get(node_id, network_id), do: standing
  end

  @doc "Those of these devices that the network has taken out."
  @spec removed(Ecto.UUID.t(), [Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def removed(network_id, node_ids) do
    node_ids
    |> held(network_id)
    |> where([held], held.standing == :removed)
    |> select([claim: claim], claim.node_id)
    |> Repo.all()
  end

  # At most one for each device: a tenant has one live claim on it.
  defp held(node_ids, network_id) do
    from(held in __MODULE__,
      as: :held,
      join: claim in assoc(held, :claim),
      as: :claim,
      join: network in assoc(held, :organization),
      where: held.organization_id == ^network_id,
      where: claim.node_id in ^node_ids and is_nil(claim.ended_at),
      where: fragment("? IS NOT DISTINCT FROM ?", claim.tenant_id, network.tenant_id),
      where: held.place_seq == subquery(last_of_the_place())
    )
  end

  @doc """
  Writes down the device's standing in the network, and who decided it where
  somebody did. One that is so already stays as it is, with who decided it.
  """
  @spec put(Ecto.UUID.t(), Ecto.UUID.t(), standing(), Actor.t() | nil) :: :ok
  def put(node_id, network_id, standing, decider \\ nil) do
    %NodeClaim{id: claim_id} = NodeClaims.live_for(node_id, NodeClaims.tenant_of(network_id))

    row = %{
      claim_id: claim_id,
      organization_id: network_id,
      standing: standing,
      place_seq: place_seq(node_id, network_id),
      decided_by: decider && Actor.to_map(decider),
      decided_at: decider && DateTime.utc_now()
    }

    another =
      from(held in __MODULE__,
        where: held.standing != ^standing or held.place_seq != ^row.place_seq,
        update: [
          set: [
            standing: ^standing,
            place_seq: ^row.place_seq,
            decided_by: ^row.decided_by,
            decided_at: ^row.decided_at
          ]
        ]
      )

    Repo.insert_all(__MODULE__, [row],
      on_conflict: another,
      conflict_target: [:claim_id, :organization_id]
    )

    :ok
  end

  defp place_seq(node_id, network_id) do
    Repo.one(
      from(event in NodeGrantEvent,
        join: place in NodeGrant,
        on: place.id == event.node_grant_id,
        where: place.node_id == ^node_id and place.organization_id == ^network_id,
        where: event.kind in @of_the_place,
        select: coalesce(max(event.seq), 0)
      )
    )
  end

  @doc """
  Who decided that the device is in, as an actor in the network, and when. Nil
  where nobody did.
  """
  @spec decision(t() | nil) :: {Actor.t(), DateTime.t()} | nil
  def decision(%__MODULE__{standing: :in, decided_by: %{"kind" => kind} = by} = held) do
    actor =
      Actor.new(kind,
        id: by["id"],
        display: by["display"],
        detail: by["detail"] || %{},
        network_id: held.organization_id,
        role: :manage
      )

    {actor, held.decided_at}
  end

  def decision(_nobodys), do: nil

  @doc """
  Every `:in` of a person's devices is `:left`, but in these networks, where the
  person has a membership still.
  """
  @spec leave(Ecto.UUID.t(), [Ecto.UUID.t()]) :: :ok
  def leave(user_id, member_of) do
    Repo.update_all(
      from(held in __MODULE__,
        join: claim in assoc(held, :claim),
        where: claim.user_id == ^user_id and is_nil(claim.ended_at),
        where: held.standing == :in and held.organization_id not in ^member_of
      ),
      set: [standing: :left, decided_by: nil, decided_at: nil]
    )

    :ok
  end

  @doc "Ends the device's standing in the network: its place says what it is."
  @spec drop(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok
  def drop(node_id, network_id) do
    Repo.delete_all(
      from(held in __MODULE__,
        join: claim in assoc(held, :claim),
        where: claim.node_id == ^node_id and held.organization_id == ^network_id
      )
    )

    :ok
  end
end
