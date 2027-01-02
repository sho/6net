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

  # The most bytes a DNS label may have.
  @label_bytes 63

  @doc """
  Whether a slug is one DNS label: not empty, without a dot, 63 bytes at most.

  A network's search domain and its devices' names are its slug before the
  installation's base domain, so a slug has to be one label of them. Each slug
  of `slug_format/0` is. `Sixnet.Import.Gentility` refuses one that is not,
  and `slug_not_one_label/0` is the same rule for the rows that are here.
  """
  @spec one_label?(String.t()) :: boolean()
  def one_label?(slug) when is_binary(slug),
    do: slug != "" and byte_size(slug) <= @label_bytes and not String.contains?(slug, ".")

  @doc """
  The networks whose slug is not one DNS label, closed ones included: those
  `one_label?/1` is false for.
  """
  @spec slug_not_one_label() :: Ecto.Query.t()
  def slug_not_one_label do
    from(n in __MODULE__,
      where:
        n.slug == "" or fragment("strpos(?, '.') > 0", n.slug) or
          fragment("octet_length(?) > ?", n.slug, @label_bytes)
    )
  end

  @doc """
  Those networks, in the order of the tenant and then the id. For
  `Sixnet.Release.slugs_not_one_label_report/0`. Reads only, in one statement.
  """
  @spec with_slugs_not_one_label() :: [%__MODULE__{}]
  def with_slugs_not_one_label,
    do: slug_not_one_label() |> order_by([n], [n.tenant_id, n.id]) |> Sixnet.Repo.all()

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
