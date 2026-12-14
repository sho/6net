defmodule Sixnet.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """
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
  """
  def create_tenant(name) do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(Sixnet.Repo, fn _repo -> Sixnet.Tenants.create(name) end)

    case result do
      {:ok, tenant, credential} ->
        IO.puts("tenant #{tenant.id} (#{tenant.name})\ncredential #{credential}")

      {:error, changeset} ->
        IO.puts("not created: #{inspect(changeset.errors)}")
    end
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
