defmodule Sixnet.Subjects.Membership do
  @moduledoc """
  A person's place in one network.

  `ended_at` is when the place ended. A membership that ended at the same
  instant its network closed was ended by the close, and still holds the
  person's place until the network reopens or the client ends it again.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Subjects.Subject

  schema "memberships" do
    field :ended_at, :utc_datetime_usec

    belongs_to :user, Subject
    belongs_to :organization, Network

    timestamps()
  end

  @doc false
  def changeset(membership, attrs) do
    membership
    |> cast(attrs, [:user_id, :organization_id, :ended_at])
    |> validate_required([:user_id, :organization_id])
    |> unique_constraint([:user_id, :organization_id])
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:organization_id)
  end
end
