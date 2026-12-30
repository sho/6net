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
    # Whether a person's device waits for approval (`DeviceApproval`).
    field :device_approval, :boolean, default: false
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

  @doc """
  The format a new network's slug has to have: the text of a DNS label. A
  network that was imported may have a slug that is not of it.
  """
  @spec slug_format() :: Regex.t()
  def slug_format, do: ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/

  # Thirty-two lower-case hexadecimal digits in groups of 8, 4, 4, 4 and 12:
  # every text a device reads as an id, whatever its version bits say
  # (`idWord` in the client's forwarder).
  @id_form ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  @doc """
  Whether a slug has the form of an id, which a new network's may not
  (`Sixnet.Api.put_network/3`). The one place that says what the form is.
  """
  @spec slug_of_id_form?(String.t()) :: boolean()
  def slug_of_id_form?(slug) when is_binary(slug), do: slug =~ @id_form

  @typedoc "A network whose slug has the form of an id."
  @type of_id_form :: %{
          id: Ecto.UUID.t(),
          slug: String.t(),
          tenant_id: Ecto.UUID.t() | nil,
          closed_at: DateTime.t() | nil
        }

  @doc """
  Every network, closed ones included, whose slug has the form of an id, in
  the order of the tenant and then the slug. For
  `Sixnet.Release.slugs_of_id_form_report/0`. Reads only, in one statement,
  and asks each slug `slug_of_id_form?/1` here and not in the statement.
  """
  @spec with_slugs_of_id_form() :: [of_id_form()]
  def with_slugs_of_id_form do
    from(n in __MODULE__,
      order_by: [n.tenant_id, n.slug],
      select: map(n, [:id, :slug, :tenant_id, :closed_at])
    )
    |> Sixnet.Repo.all()
    |> Enum.filter(&slug_of_id_form?(&1.slug))
  end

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
