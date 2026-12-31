defmodule Sixnet.Overlay.PlaceDecision do
  @moduledoc """
  A decision somebody made about people's devices in a network, and who made it.

    * `let_in`: a person's device was given a place of its own there
      (`Sixnet.Overlay.UserGrants.put_place/4`);
    * `taken_out`: that place was ended (`Sixnet.Overlay.UserGrants.end_place/4`);
    * `approval_on`, `approval_off`: the network asks for approval from then, or no
      longer does (`Sixnet.Overlay.DeviceApproval.put/3`). These name no device. The
      ones that waited are let in by the second, and none has a `let_in` for it.

  A decision about a device is written with the place it gives or ends, in the same
  transaction and at that time. One that gives or ends none is not written, and one
  to let in a device that its person keeps out is written once that ends and the
  place is made (`Sixnet.Overlay.Grants`). One about the setting is written where it
  changes that. A row is never changed.

  ## Why the place's own events do not say it

  `Sixnet.Overlay.NodeGrantEvent` has what happened to a place, by whoever did it, a
  membership or a job among them. It does not say that somebody decided about this
  device, and the setting is of no device. For each decision about a device there is a
  row here and an event there, the row's time the earlier.

  ## What reads it

  `Sixnet.Overlay.Inspection.timeline/2`, and nothing that decides anything: what a
  network has for a device is what its place and its standing say
  (`Sixnet.Overlay.PlaceStanding`). It is no ledger: nothing is projected from it,
  its rows have no `seq`, and `GET /events` is told of none.
  """

  use Sixnet.Schema

  alias Sixnet.Actor
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Repo

  # As the ledgers name the same, for `Sixnet.Overlay.Inspection`.
  schema "place_decisions" do
    belongs_to :organization, Network
    belongs_to :node, Node
    belongs_to :claim, NodeClaim
    field :kind, :string
    field :actor_principal, :map
    field :actor_kind, :string
    field :actor_subject_id, :string
    field :correlation_id, Ecto.UUID
    field :causation_id, Ecto.UUID
    field :occurred_at, :utc_datetime_usec
  end

  @doc """
  Writes down that the device of this claim was let in to the network, or taken
  out, `at` a time read before anything was done about it.
  """
  @spec about_device(Actor.t(), :let_in | :taken_out, NodeClaim.t(), Ecto.UUID.t(), DateTime.t()) ::
          :ok
  def about_device(%Actor{} = actor, kind, %NodeClaim{} = claim, network_id, at)
      when kind in [:let_in, :taken_out],
      do: insert(actor, kind, network_id, at, %{node_id: claim.node_id, claim_id: claim.id})

  @doc "Writes down that the network was made to ask for approval, or to stop."
  @spec about_approval(Actor.t(), Ecto.UUID.t(), boolean()) :: :ok
  def about_approval(%Actor{} = actor, network_id, asks?) when is_boolean(asks?) do
    kind = if asks?, do: :approval_on, else: :approval_off
    insert(actor, kind, network_id, DateTime.utc_now(), %{})
  end

  defp insert(actor, kind, network_id, at, about) do
    %__MODULE__{
      organization_id: network_id,
      kind: to_string(kind),
      actor_principal: Actor.to_map(actor),
      actor_kind: actor.kind,
      actor_subject_id: actor.id,
      correlation_id: actor.correlation_id,
      causation_id: actor.causation_id,
      occurred_at: at
    }
    |> struct!(about)
    |> Repo.insert!()

    :ok
  end
end
