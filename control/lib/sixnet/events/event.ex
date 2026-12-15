defmodule Sixnet.Events.Event do
  @moduledoc """
  One row of a tenant's events feed: which record changed, in which network.
  Written and read by `Sixnet.Events.Feed` alone.
  """

  use Ecto.Schema

  @type t :: %__MODULE__{}

  schema "events" do
    field :tenant_id, :binary_id
    field :network_id, :binary_id
    field :position, :integer
    field :resource, :string
    field :record_id, :binary_id
    field :occurred_at, :utc_datetime_usec
  end
end
