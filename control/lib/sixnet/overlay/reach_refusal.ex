defmodule Sixnet.Overlay.ReachRefusal do
  @moduledoc """
  One refused 6net connection attempt between two machines of one
  organization, as the node that refused it reported it — or, when the
  sender had no path at all, as the sender reported it.

  **Not a ledger.** An attempt is not a state change (Tao 5); nothing
  projects from these rows and nothing replays them. They answer "who tried
  to reach what, how often, and why was it refused", which is what a person
  needs to decide whether to allow it (`Sixnet.Overlay.allow_refusal/3`).
  Unlike `Sixnet.Overlay.EgressFact` they expire: the trigger refuses
  UPDATE and `Sixnet.Overlay.ReachRefusalSweeper` deletes rows older than
  thirty days.

  `recorded/1` takes internal attrs only. Every foreign key is set from rows
  `Sixnet.Overlay.Refusals.record/2` has resolved; no request body reaches
  it.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node

  @reasons [:no_grant, :port_not_declared, :grant_expired, :stale_filter]

  schema "reach_refusals" do
    field :side, Ecto.Enum, values: [:destination, :source]
    field :source_address, EctoNetwork.INET
    field :destination_address, EctoNetwork.INET
    field :protocol, Ecto.Enum, values: [:tcp]
    field :port, :integer
    field :count, :integer
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    field :reason, Ecto.Enum, values: @reasons

    belongs_to :organization, Network
    belongs_to :reporter_node, Node
    belongs_to :source_node, Node
    belongs_to :destination_node, Node

    timestamps(updated_at: false)
  end

  @doc "Why a refusal was refused, as `Sixnet.Overlay.Inspection.check/4` explains it, and `stale_filter` for an edge the rules allow now."
  @spec reasons() :: [atom()]
  def reasons, do: @reasons

  @required ~w(organization_id reporter_node_id side source_node_id destination_node_id
               source_address destination_address protocol port count first_seen_at
               last_seen_at reason)a

  # `cast/3`, not `change/2`: a stamp off the wire parses at second precision,
  # and `:utc_datetime_usec` refuses to dump one it was not cast to.
  @doc false
  @spec recorded(map()) :: Ecto.Changeset.t()
  def recorded(attrs) do
    %__MODULE__{}
    |> cast(attrs, @required)
    |> validate_required(@required)
    |> check_constraint(:side, name: :reach_refusals_side)
    |> check_constraint(:protocol, name: :reach_refusals_protocol)
    |> check_constraint(:port, name: :reach_refusals_port)
    |> check_constraint(:count, name: :reach_refusals_count)
    |> check_constraint(:last_seen_at, name: :reach_refusals_seen_in_order)
    |> check_constraint(:reason, name: :reach_refusals_reason)
  end
end
