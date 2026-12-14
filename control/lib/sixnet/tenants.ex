defmodule Sixnet.Tenants do
  @moduledoc """
  Tenants and their credentials.

  A credential is `sixnet_<tenant id>_<secret>`. The id finds the tenant; the
  secret is compared, as a hash, with the one stored. Only the hash is kept,
  so a credential is shown once, when it is made, and replaced by rotating.
  """

  alias Sixnet.Repo
  alias Sixnet.Tenants.Tenant

  @prefix "sixnet_"

  @doc "Makes a tenant. Returns it with its credential, which is not stored."
  @spec create(String.t()) :: {:ok, Tenant.t(), String.t()} | {:error, Ecto.Changeset.t()}
  def create(name) when is_binary(name) do
    secret = new_secret()

    %Tenant{}
    |> Ecto.Changeset.change(name: String.trim(name), secret_hash: hash(secret))
    |> Ecto.Changeset.validate_length(:name, min: 1, max: 100)
    |> Ecto.Changeset.unique_constraint(:name)
    |> Repo.insert()
    |> case do
      {:ok, tenant} -> {:ok, tenant, credential(tenant, secret)}
      {:error, changeset} -> {:error, changeset}
    end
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
