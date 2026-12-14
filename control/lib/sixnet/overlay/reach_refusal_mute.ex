defmodule Sixnet.Overlay.ReachRefusalMute do
  @moduledoc """
  One person's "stop telling me about this edge" in one organization. A
  preference and not a fact: `Sixnet.Overlay.Refusals.mute/2` inserts it
  idempotently and `unmute/2` deletes it.
  """

  use Sixnet.Schema

  alias Sixnet.Overlay.Network
  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.Node

  schema "reach_refusal_mutes" do
    field :protocol, Ecto.Enum, values: [:tcp]
    field :port, :integer

    belongs_to :user, Subject
    belongs_to :organization, Network
    belongs_to :source_node, Node
    belongs_to :destination_node, Node

    timestamps(updated_at: false)
  end
end
