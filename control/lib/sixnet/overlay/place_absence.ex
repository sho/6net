defmodule Sixnet.Overlay.PlaceAbsence do
  @moduledoc """
  That a person keeps a device of theirs out of a network.

  A device that is absent from a network has no place there, its own or a
  link's, whoever would give it one: no membership, no link and no decision of
  the network's. Its other places are as they were.

  An absence is of one claim, the one the network's tenant has on the device,
  and lasts as long as the claim does. A person who leaves the network and comes
  back finds the device absent still, unless it was the last of the tenant's
  they were in, which ends the claim. One the tenant let go and claims again is
  a new claim, and is absent from nothing. An absence may be set where the
  person is no member yet.

  `Sixnet.Overlay.UserGrants.keep_out/4` sets one and
  `Sixnet.Overlay.UserGrants.end_absence/4` ends it, under the network's grant
  lock, which every writer of a place holds while it decides. What reads it:

    * `Sixnet.Overlay.Grants`, before it makes or brings back a place;
    * `Sixnet.Overlay.DeviceApproval.waiting/0`: a device that is absent does
      not wait for approval, which could not let it in;
    * `Sixnet.Overlay.OrgLinks`, which asks for no place on behalf of one;
    * `of_person/2`, for the person whose devices they are, and nobody else
      (`Sixnet.Api.Nodes.absences/3`).

  It says nothing of what the network would have for the device, and ends without
  changing that: `Sixnet.Overlay.PlaceStanding` does.

  ## What is told of one

  A network is not told that a person keeps a device out, only that the device is
  not there. What an absence ends, the ledgers have by the person, whose act it
  is, with a mark (`by_its_person/1`). `Sixnet.Overlay.Inspection.timeline/2`
  tells an event that has the mark as it tells what the end of a membership ended,
  to every reader. What comes back afterwards comes by a job, in no person's name
  or in that of whoever let the device in meanwhile.
  """

  use Sixnet.Schema

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Repo

  @primary_key false

  schema "place_absences" do
    belongs_to :claim, NodeClaim, primary_key: true
    belongs_to :organization, Network, primary_key: true
    field :inserted_at, :utc_datetime_usec
  end

  @doc """
  The person, as the actor of everything that their keeping a device out ends:
  the place, its services and paths, and the places it had by links from there.
  The mark is in the actor's `detail`, which no client writes.
  """
  @spec by_its_person(Actor.t()) :: Actor.t()
  def by_its_person(%Actor{detail: detail} = person),
    do: %{person | detail: Map.put(detail, "act", "kept_out")}

  @doc "Whether an event with this `actor_principal` is of `by_its_person/1`."
  @spec by_its_person?(map() | nil) :: boolean()
  def by_its_person?(%{"detail" => %{"act" => "kept_out"}}), do: true
  def by_its_person?(_another), do: false

  @doc """
  The absence of the claim `:claim` from the network `:network`, for a query
  that has the two under those names.
  """
  @spec here() :: Ecto.Query.t()
  def here do
    from(absence in __MODULE__,
      where: absence.claim_id == parent_as(:claim).id,
      where: absence.organization_id == parent_as(:network).id
    )
  end

  @doc "Whether the device is absent from the network."
  @spec absent?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def absent?(node_id, network_id), do: node_ids(network_id, [node_id]) != []

  @doc "Those of these devices that are absent from the network."
  @spec node_ids(Ecto.UUID.t(), [Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def node_ids(network_id, node_ids) do
    Repo.all(
      from(absence in __MODULE__,
        join: claim in assoc(absence, :claim),
        where: absence.organization_id == ^network_id,
        where: claim.node_id in ^node_ids and is_nil(claim.ended_at),
        select: claim.node_id
      )
    )
  end

  @typedoc "One absence, with the enrolment that made the claim it is of, if one did."
  @type kept_out :: %{
          network_id: Ecto.UUID.t(),
          node_id: Ecto.UUID.t(),
          enrollment_id: Ecto.UUID.t() | nil
        }

  @doc """
  What the person keeps out of the tenant's networks, closed ones among them,
  by network and then device. Of claims that have not ended, a lapsed one's
  included: the absence outlasts the lapse.
  """
  @spec of_person(Ecto.UUID.t(), Ecto.UUID.t()) :: [kept_out()]
  def of_person(tenant_id, person_id) do
    Repo.all(
      from(absence in __MODULE__,
        join: claim in assoc(absence, :claim),
        where: claim.user_id == ^person_id and claim.tenant_id == ^tenant_id,
        where: is_nil(claim.ended_at),
        order_by: [absence.organization_id, claim.node_id],
        select: %{
          network_id: absence.organization_id,
          node_id: claim.node_id,
          enrollment_id: claim.enrollment_id
        }
      )
    )
  end

  @doc "Sets the claim's absence from the network. One there already stays as it is."
  @spec put(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok
  def put(claim_id, network_id) do
    absence = %{
      claim_id: claim_id,
      organization_id: network_id,
      inserted_at: DateTime.utc_now()
    }

    Repo.insert_all(__MODULE__, [absence], on_conflict: :nothing)
    :ok
  end

  @doc "Ends the claim's absence from the network, and says whether there was one."
  @spec delete(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def delete(claim_id, network_id) do
    {deleted, _rows} =
      Repo.delete_all(
        from(absence in __MODULE__,
          where: absence.claim_id == ^claim_id and absence.organization_id == ^network_id
        )
      )

    deleted == 1
  end
end
