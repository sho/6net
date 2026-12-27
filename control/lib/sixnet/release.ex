defmodule Sixnet.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """
  alias Sixnet.Import.Gentility
  alias Sixnet.Overlay.DerpConvergence
  alias Sixnet.Overlay.GatewayBootstrap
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

  `login_origin:` is where its people sign in. Without it that is the
  installation's `LOGIN_ORIGIN`:

      bin/sixnet eval 'Sixnet.Release.create_tenant("name", login_origin: "https://login.example")'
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
    case with_tenant(tenant_id, &Tenants.set_max_networks(&1, max)) do
      {:ok, tenant} ->
        IO.puts(
          "tenant #{tenant.id} (#{tenant.name}) max_networks #{tenant.max_networks || "none"}"
        )

      {:error, changeset} ->
        raise "The limit was not changed: #{inspect(changeset.errors)}"
    end
  end

  @doc """
  Changes where a tenant's people sign in. `nil` is the installation's
  `LOGIN_ORIGIN`:

      bin/sixnet eval 'Sixnet.Release.set_login_origin("<tenant id>", "https://login.example")'

  Set it before the tenant's first device enrols: a device that has been given
  one address refuses a config that names another.
  """
  def set_login_origin(tenant_id, origin) do
    case with_tenant(tenant_id, &Tenants.set_login_origin(&1, origin)) do
      {:ok, tenant} ->
        IO.puts(
          "tenant #{tenant.id} (#{tenant.name}) login_origin " <>
            (tenant.login_origin || "the installation's")
        )

      {:error, changeset} ->
        raise "The login origin was not changed: #{inspect(changeset.errors)}"
    end
  end

  defp with_tenant(tenant_id, fun) do
    with_repo(fn ->
      with {:ok, id} <- Ecto.UUID.cast(tenant_id),
           %Tenant{} = tenant <- Repo.get(Tenant, id) do
        fun.(tenant)
      else
        _none -> raise "There is no tenant #{inspect(tenant_id)}."
      end
    end)
  end

  @doc """
  Stands up the platform's gateway. Until it has one, every enrolment is
  refused `no_gateway`. Run it, start the gateway with the file it writes, and
  run it again once the gateway has joined:

      bin/sixnet eval 'Sixnet.Release.bootstrap_gateway("/run/gateway.env")'

  It does the next step that is due, so it can be run again after a failure and
  does nothing once the gateway is in place. The key goes to the file, which
  only its owner can read, and is never printed. `README.md` has the whole
  procedure; `Sixnet.Overlay.GatewayBootstrap` says what each step does.
  """
  def bootstrap_gateway(path) when is_binary(path) do
    case with_services(fn -> GatewayBootstrap.run(path) end) do
      {:ok, {:minted, %{enrollment_id: id, expires_at: expires_at}}} ->
        IO.puts("""
        wrote #{path} (enrollment #{id})
        Start the gateway with it before #{DateTime.to_iso8601(expires_at)}, then run this again.
        """)

      {:ok, {:placed, %{node_id: id, address: address}}} ->
        IO.puts("""
        gateway placed: node #{id}, address #{address}
        Delete the file it joined with. Networks get the gateway with their first enrolment.
        """)

      {:ok, {:already_placed, %{node_id: id, address: address}}} ->
        IO.puts("gateway already in place: node #{id}, address #{address}. Nothing was changed.")

      {:error, :file_exists} ->
        raise "#{path} exists and no gateway has joined. If its key is still good, start the " <>
                "gateway with it and run this again. If not, delete the file first."

      {:error, reason} ->
        raise "The gateway was not bootstrapped: #{inspect(reason)}"
    end
  end

  @doc """
  Moves Gentility's network into a tenant, once, on an installation nothing has
  been made in. `docs/phase-d-cutover.md` is the whole procedure.

  The database it reads and the key that opens what is encrypted there come
  from the environment, `SOURCE_DATABASE_URL` and `SOURCE_CLOAK_KEY`, and never
  from an argument, which anyone listing processes could read:

      bin/sixnet eval 'Sixnet.Release.import_gentility("<tenant id>", dry_run: true)'
      bin/sixnet eval 'Sixnet.Release.import_gentility("<tenant id>")'

    * `dry_run: true` reads and checks every row and writes none.
    * `include_platform_gateway: false` leaves the platform's network behind.
    * `infra_network_id: "<organization id>"` moves the computer runners' hosts
      into that organization.

  `Sixnet.Import.Gentility` says what each does. It raises, with every reason
  it found, when the import cannot happen, and nothing is then written.
  """
  def import_gentility(tenant_id, opts \\ []) do
    case with_services(fn -> Gentility.run(tenant_id, opts) end) do
      {:ok, report} ->
        {verb, done} =
          if report.dry_run,
            do: {"to write", "Nothing was written."},
            else: {"written", "Imported."}

        IO.puts(
          Enum.join(
            [line("", ["source", verb])] ++
              Enum.map(report.tables, fn {name, read, kept} -> line(name, [read, kept]) end) ++
              [line("node_claims", ["-", report.claims])] ++
              Enum.map(report.sequences, fn {name, at} -> "sequence #{name} at #{at}" end) ++
              Enum.map(report.moved_hosts, &"runner's host #{&1} moves to the infra network") ++
              Enum.map(report.notes, &"note: #{&1}") ++ [done],
            "\n"
          )
        )

      {:error, problems} ->
        raise "Nothing was imported:\n" <> Enum.map_join(problems, "\n", &"  * #{&1}")
    end
  end

  @doc """
  Checks an import against its source, before the service starts: every row of
  every table, and the World and config of every active node against the newest
  Gentility stored.

      bin/sixnet eval 'Sixnet.Release.verify_gentility_import("<tenant id>")'

  Give it the `include_platform_gateway` and `infra_network_id` the import had.
  It writes nothing. It prints each difference and raises if there is one, so
  the command fails. `Sixnet.Import.Gentility.Verify` says what is compared.
  """
  def verify_gentility_import(tenant_id, opts \\ []) do
    case with_services(fn -> Gentility.Verify.run(tenant_id, opts) end) do
      {:ok, report} ->
        IO.puts(verified(report))

        unless report.ok?,
          do: raise("The import does not match its source. The differences are above.")

      {:error, problems} ->
        raise "Nothing was checked:\n" <> Enum.map_join(problems, "\n", &"  * #{&1}")
    end
  end

  defp verified(%{nodes: nodes} = report) do
    columns = [:source, :target, :missing, :extra, :changed, :moved]

    different =
      for {id, differences} <- nodes.different, difference <- differences do
        "node #{id} #{difference.path}: source #{shown(difference.source)}, " <>
          "here #{shown(difference.target)}"
      end

    Enum.join(
      [line("", columns)] ++
        Enum.map(report.tables, fn table -> line(table.table, Enum.map(columns, &table[&1])) end) ++
        Enum.map(report.claims, &"claims: #{&1}") ++
        different ++
        Enum.map(nodes.without_documents, fn {id, why} -> "node #{id} has no document: #{why}" end) ++
        Enum.map(nodes.moved, &"node #{&1} is a moved runner's host and was not compared") ++
        Enum.map(
          nodes.served,
          &"node #{&1} was waiting for the infra network's gateway and was not compared"
        ) ++
        Enum.map(report.notes, &"note: #{&1}") ++
        [
          "#{nodes.same} nodes the same, #{map_size(nodes.different)} different, " <>
            "#{map_size(nodes.without_documents)} with no document, #{length(nodes.moved)} moved, " <>
            "#{length(nodes.served)} newly served"
        ],
      "\n"
    )
  end

  defp shown(value), do: inspect(value, limit: 20, printable_limit: 200)

  defp line(name, values) do
    String.pad_trailing(name, 28) <>
      Enum.map_join(values, &(&1 |> to_string() |> String.pad_leading(10)))
  end

  @doc """
  Queues a render of every active node. Run it after the relay settings
  (`OVERLAY_DERP_*`) change and the service has restarted with them, so that
  every node's World takes the new map:

      bin/sixnet eval 'Sixnet.Release.rerender_relay_map()'

  The running service does the renders. A node whose World would not change
  gets no new revision. It is safe to run again. Follow it with
  `relay_map_report/0`.
  """
  def rerender_relay_map do
    {:ok, %{nodes: nodes, already_queued: already}} =
      with_services(fn -> DerpConvergence.rerender() end)

    IO.puts("queued a render of #{nodes} active nodes (#{already} had one queued already)")
  end

  @doc """
  Says how far a change to the relay map has got: how many active nodes'
  newest World names each region, and which nodes do not have the map as it is
  configured now, each with why. A node waiting on a render will catch up. One
  whose network has no gateway, or that has no place in any, is not rendered
  and keeps the World it had until that changes: do not wait for it.

      bin/sixnet eval 'Sixnet.Release.relay_map_report()'

  It reads the settings of the release it runs in, so run it where the service
  runs. It writes nothing. Only the World carries the map: a node's config
  names no relay.
  """
  def relay_map_report do
    report = with_services(fn -> DerpConvergence.report() end)

    IO.puts(
      Enum.join(
        [
          "configured map: " <> regions(report.current),
          "active nodes: #{report.active}"
        ] ++
          Enum.map(Enum.sort(report.regions), fn {region, count} ->
            "region #{region}: named in #{count} nodes' World"
          end) ++
          Enum.map(report.behind, fn {node_id, reason} ->
            "node #{node_id} does not have the configured map: #{behind(reason)}"
          end) ++
          Enum.map(report.without_world, &"node #{&1} has no World") ++
          [
            "#{length(report.behind)} behind, #{length(report.without_world)} with no World, " <>
              "#{report.active - length(report.behind) - length(report.without_world)} current"
          ],
        "\n"
      )
    )
  end

  defp behind(:queued), do: "a render is queued"
  defp behind(:retrying), do: "its render failed and will be tried again"
  defp behind(:failed), do: "its render failed for the last time; see the job's errors"

  defp behind(:awaiting_gateway),
    do: "a network of its has no gateway, so it is not rendered until one is placed"

  defp behind(:ungranted),
    do: "it has no place in any network, so it is not rendered until it has one"

  defp behind(:not_queued), do: "no render is queued; run rerender_relay_map"

  defp regions([]), do: "no regions"
  defp regions(ids), do: "regions " <> Enum.join(ids, ", ")

  # What the network's writers need and no more: nothing listens, and jobs are
  # only queued, for the running service to do. On a service that is already
  # running, its own are used.
  defp with_services(fun) do
    if Process.whereis(Sixnet.Supervisor) do
      fun.()
    else
      load_app()

      for app <- Application.spec(@app, :applications),
          do: {:ok, _started} = Application.ensure_all_started(app)

      oban =
        @app
        |> Application.fetch_env!(Oban)
        |> Keyword.merge(queues: false, plugins: false, peer: false)

      children = [
        Sixnet.Vault,
        {Repo, pool_size: 2},
        {Phoenix.PubSub, name: Sixnet.PubSub},
        {Oban, oban}
      ]

      {:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

      try do
        fun.()
      after
        Supervisor.stop(supervisor)
      end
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
