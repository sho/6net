defmodule Sixnet.Overlay.Network do
  @moduledoc """
  One network: a client's organisation, as 6net knows it.

  The client chooses the id, so it can use its own organisation id and never
  keep a mapping. 6net adds the address prefix, a `/80` that every node in
  the network draws its address from.
  """

  use Sixnet.Schema

  import Ecto.Query

  @primary_key {:id, Ecto.UUID, autogenerate: false}

  schema "networks" do
    field :name, :string
    field :slug, :string
    field :overlay_prefix, EctoNetwork.INET
    field :closed_at, :utc_datetime_usec
    # The client that made it. Nil on the platform's own network.
    field :tenant_id, :binary_id

    timestamps()
  end

  @typedoc "Anything that names a network by id: a `%Network{}` or a plain map."
  @type ref :: %{required(:id) => Ecto.UUID.t(), optional(atom()) => term()}

  @platform_id "00000000-0000-7000-8000-000000000000"

  @doc """
  The id of the platform's own network, which holds shared infrastructure
  such as exit nodes that several networks may use.
  """
  @spec platform_id() :: Ecto.UUID.t()
  def platform_id, do: @platform_id

  @doc "Narrows a query rooted at networks to the open ones."
  @spec open(Ecto.Queryable.t()) :: Ecto.Query.t()
  def open(queryable \\ __MODULE__) do
    where(queryable, [n], is_nil(n.closed_at))
  end

  @doc """
  Whether a background job for this network should still run.

  `nil` is `:ok`: the job names no network, and its own lookup says what to do
  about that. A network that is closed, or gone, cancels the job.
  """
  @spec check_open(Ecto.UUID.t() | nil) :: :ok | {:cancel, :organization_closed}
  def check_open(nil), do: :ok

  def check_open(id) when is_binary(id) do
    if Sixnet.Repo.exists?(from(n in open(), where: n.id == ^id)),
      do: :ok,
      else: {:cancel, :organization_closed}
  end

  @doc "Whether this loaded row was closed when it was read."
  @spec closed?(ref()) :: boolean()
  def closed?(%{closed_at: closed_at}), do: not is_nil(closed_at)
end
