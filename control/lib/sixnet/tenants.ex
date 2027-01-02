defmodule Sixnet.Tenants do
  @moduledoc """
  Tenants and their credentials.

  A credential is `sixnet_<tenant id>_<secret>`. The id finds the tenant; the
  secret is compared, as a hash, with the one stored. Only the hash is kept,
  so a credential is shown once, when it is made, and replaced by rotating.

  ## How many networks a tenant may make

  Every network takes one of about two billion address prefixes that the whole
  installation shares and never gives back (`Sixnet.Overlay.Prefix`). A tenant
  whose own users make networks is given a limit, so that it cannot spend the
  rest of them. The limit is on networks ever made: closing one returns
  nothing, because its prefix stays spent.

  ## Where a tenant's people sign in

  A node's config names the address its owner signs in at. That is the
  installation's `LOGIN_ORIGIN`, unless the tenant has one of its own
  (`login_origin/1`).
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Tenants.Tenant
  alias Sixnet.Urls

  @prefix "sixnet_"

  @doc """
  Makes a tenant. Returns it with its credential, which is not stored.

  `:max_networks` limits how many networks it may ever make. Without it there
  is no limit. `:login_origin` is where its people sign in. Without it that is
  the installation's own.
  """
  @spec create(String.t(),
          max_networks: non_neg_integer() | nil,
          login_origin: String.t() | nil
        ) :: {:ok, Tenant.t(), String.t()} | {:error, Ecto.Changeset.t()}
  def create(name, opts \\ []) when is_binary(name) do
    opts = Keyword.validate!(opts, max_networks: nil, login_origin: nil)
    secret = new_secret()

    %Tenant{}
    |> Ecto.Changeset.change(name: String.trim(name), secret_hash: hash(secret))
    |> Ecto.Changeset.validate_length(:name, min: 1, max: 100)
    |> put_max_networks(opts[:max_networks])
    |> put_login_origin(opts[:login_origin])
    |> Ecto.Changeset.unique_constraint(:name)
    |> Repo.insert()
    |> case do
      {:ok, tenant} -> {:ok, tenant, credential(tenant, secret)}
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc """
  Changes how many networks a tenant may ever make; `nil` is no limit. One
  below what it has made already stops it making more and takes none away.
  """
  @spec set_max_networks(Tenant.t(), non_neg_integer() | nil) ::
          {:ok, Tenant.t()} | {:error, Ecto.Changeset.t()}
  def set_max_networks(%Tenant{} = tenant, max),
    do:
      tenant
      |> Repo.reload!()
      |> Ecto.Changeset.change()
      |> put_max_networks(max)
      |> Repo.update()

  defp put_max_networks(changeset, max) do
    changeset
    |> Ecto.Changeset.cast(%{max_networks: max}, [:max_networks])
    |> Ecto.Changeset.validate_number(:max_networks,
      greater_than_or_equal_to: 0,
      # What the column holds. More than there are prefixes is no limit.
      less_than_or_equal_to: 2_147_483_647
    )
  end

  @doc """
  Changes where a tenant's people sign in; `nil` is the installation's own.
  Must be https, or http on a loopback host, and is kept as scheme, host and
  port alone.

  **Set it before the tenant's first device enrols.** A device keeps the first
  address it is given and refuses a config that names another, so it stops
  taking updates when this changes under it. Devices are told when their config
  is next rendered, and not by this.
  """
  @spec set_login_origin(Tenant.t(), String.t() | nil) ::
          {:ok, Tenant.t()} | {:error, Ecto.Changeset.t()}
  def set_login_origin(%Tenant{} = tenant, origin),
    do:
      tenant
      |> Repo.reload!()
      |> Ecto.Changeset.change()
      |> put_login_origin(origin)
      |> Repo.update()

  defp put_login_origin(changeset, nil),
    do: Ecto.Changeset.put_change(changeset, :login_origin, nil)

  defp put_login_origin(changeset, origin) do
    with true <- is_binary(origin) and byte_size(origin) <= 255,
         {:ok, origin} <- Urls.normalize_login_origin(origin) do
      Ecto.Changeset.put_change(changeset, :login_origin, origin)
    else
      _refused -> Ecto.Changeset.add_error(changeset, :login_origin, "is not a login origin")
    end
  end

  @doc """
  Where a tenant's people sign in: its own address, or the installation's when
  it has none. `nil` is the platform, whose address is the installation's.
  """
  @spec login_origin(Ecto.UUID.t() | nil) ::
          {:ok, String.t()} | {:error, :missing_login_origin | :invalid_login_origin}
  def login_origin(tenant_id), do: tenant_id |> login_origin_from() |> elem(1)

  @doc """
  `login_origin/1`, and whose setting it is. Both come of one read, so they
  are of the same moment.
  """
  @spec login_origin_from(Ecto.UUID.t() | nil) ::
          {:tenant | :installation,
           {:ok, String.t()} | {:error, :missing_login_origin | :invalid_login_origin}}
  def login_origin_from(nil), do: {:installation, Urls.login_origin()}

  def login_origin_from(tenant_id) do
    case Repo.one(from(t in Tenant, where: t.id == ^tenant_id, select: t.login_origin)) do
      nil -> {:installation, Urls.login_origin()}
      origin -> {:tenant, {:ok, origin}}
    end
  end

  @doc """
  Holds the tenant's row until the caller's transaction ends, so that its new
  networks are made one at a time. Take it before counting them.
  """
  @spec lock_networks(Tenant.t()) :: :ok | {:error, :not_found}
  def lock_networks(%Tenant{id: id}) do
    true = Repo.in_transaction?()
    query = from(t in Tenant, where: t.id == ^id, select: t.id, lock: "FOR NO KEY UPDATE")

    if Repo.all(query) == [id], do: :ok, else: {:error, :not_found}
  end

  @doc """
  Whether the tenant may make one more network, counting every one it has
  made, open or closed. Only certain while `lock_networks/1` is held. The limit
  is read here and not from the struct, which may be older than the last change
  to it.
  """
  @spec network_room(Tenant.t()) :: :ok | {:error, :network_limit}
  def network_room(%Tenant{id: id}) do
    made = from(n in Network, where: n.tenant_id == ^id, select: count())

    full? =
      Repo.exists?(from(t in Tenant, where: t.id == ^id and t.max_networks <= subquery(made)))

    if full?, do: {:error, :network_limit}, else: :ok
  end

  @doc "Replaces a tenant's credential. The old one stops working at once."
  @spec rotate(Tenant.t()) :: {:ok, Tenant.t(), String.t()}
  def rotate(%Tenant{} = tenant) do
    secret = new_secret()
    {:ok, tenant} = tenant |> Ecto.Changeset.change(secret_hash: hash(secret)) |> Repo.update()
    {:ok, tenant, credential(tenant, secret)}
  end

  @doc "The tenant a credential belongs to, if it is valid and not disabled."
  @spec authenticate(String.t()) :: {:ok, Tenant.t()} | :error
  def authenticate(@prefix <> rest) do
    with [id, secret] <- String.split(rest, "_", parts: 2),
         {:ok, id} <- Ecto.UUID.cast(id),
         %Tenant{disabled_at: nil} = tenant <- Repo.get(Tenant, id),
         true <- Plug.Crypto.secure_compare(hash(secret), tenant.secret_hash) do
      {:ok, tenant}
    else
      _refused -> :error
    end
  end

  def authenticate(_other), do: :error

  defp credential(%Tenant{id: id}, secret), do: @prefix <> id <> "_" <> secret
  defp new_secret, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  defp hash(secret), do: :crypto.hash(:sha256, secret)
end
