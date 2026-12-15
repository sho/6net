defmodule Sixnet.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  @app :sixnet

  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Makes a tenant and prints its credential, which is shown this once:

      bin/sixnet eval 'Sixnet.Release.create_tenant("name")'

  `max_networks:` limits how many networks it may ever make, closed ones
  included. Without it there is no limit:

      bin/sixnet eval 'Sixnet.Release.create_tenant("name", max_networks: 20_000)'
  """
  def create_tenant(name, opts \\ []) do
    case with_repo(fn -> Tenants.create(name, opts) end) do
      {:ok, tenant, credential} ->
        IO.puts("tenant #{tenant.id} (#{tenant.name})\ncredential #{credential}")

      {:error, changeset} ->
        IO.puts("not created: #{inspect(changeset.errors)}")
    end
  end

  @doc """
  Changes how many networks a tenant may ever make, closed ones included.
  `nil` is no limit:

      bin/sixnet eval 'Sixnet.Release.set_max_networks("<tenant id>", 20_000)'
  """
  def set_max_networks(tenant_id, max) do
    with_repo(fn ->
      with {:ok, id} <- Ecto.UUID.cast(tenant_id),
           %Tenant{} = tenant <- Repo.get(Tenant, id) do
        Tenants.set_max_networks(tenant, max)
      else
        _none -> raise "There is no tenant #{inspect(tenant_id)}."
      end
    end)
    |> case do
      {:ok, tenant} ->
        IO.puts(
          "tenant #{tenant.id} (#{tenant.name}) max_networks #{tenant.max_networks || "none"}"
        )

      {:error, changeset} ->
        raise "The limit was not changed: #{inspect(changeset.errors)}"
    end
  end

  defp with_repo(fun) do
    load_app()
    {:ok, result, _started} = Ecto.Migrator.with_repo(Repo, fn _repo -> fun.() end)
    result
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
