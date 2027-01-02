defmodule Sixnet.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """
  alias Sixnet.Import.Gentility
  alias Sixnet.MigrationLocks
  alias Sixnet.Overlay.CARotation
  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.ConfigFloor
  alias Sixnet.Overlay.DerpConvergence
  alias Sixnet.Overlay.GatewayBootstrap
  alias Sixnet.Overlay.GatewayMove
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.ServiceKinds
  alias Sixnet.Overlay.TenantRevisions
  alias Sixnet.Repo
  alias Sixnet.StartSettings
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  @app :sixnet

  @doc """
  Says whether the settings this release is given are ones to deploy, for a
  deployer to ask before anything is stopped:

      bin/check_settings

  It reads the settings as a start does and runs the checks a start makes of
  them (`Sixnet.StartSettings`). It prints that they pass, or raises with each
  that is refused, so the command fails. A setting `config/runtime.exs` itself
  refuses fails it too, before this is reached. It also refuses what a start
  only logs: `Sixnet.StartSettings.gone_on_with/0`.

  It starts nothing, opens no connection to the database and migrates nothing.
  So it does not say what only the database can: whether `migrate/0` would go
  through, and whether a tenant's kind of service bears one of this release's
  names.
  """
  @spec check_settings() :: :ok
  def check_settings do
    Application.ensure_loaded(@app)

    case StartSettings.refusals() do
      [] ->
        IO.puts("the settings pass")

      refusals ->
        raise "these settings are refused:\n" <> Enum.map_join(refusals, "\n", &"  - #{&1}")
    end
  end

  @doc """
  Runs the migrations this database has not had, and then asks whether a
  tenant's kind of service bears one of this release's names. This is
  `bin/migrate`.

  It is done only where it ends with status 0. A migration that has waited two
  seconds for a lock gives up, and the command says which and ends with status
  75 (`Sixnet.MigrationLocks`), as it does where the database ended one for a
  deadlock. It ends with another status where anything else fails. Each time the
  migrations that are done stay done, and running it again goes on from there.
  """
  def migrate do
    load_app()
    :ok = StartSettings.log_gone_on_with()

    for repo <- repos() do
      {:ok, _, _} =
        MigrationLocks.with_repo(repo, :up, fn repo ->
          Ecto.Migrator.run(repo, :up, all: true)
          # After the migrations, and failing the step: this release does not
          # serve a database where a tenant's kind bears one of its own names.
          ServiceKinds.refuse_clashes!(repo)
        end)
    end
  end

  @doc """
  Takes back every migration from the last one down to `version`, that one
  included:

      bin/sixnet eval 'Sixnet.Release.rollback(Sixnet.Repo, 20261231000100)'

  It gives up on a lock, or is ended for a deadlock, as `migrate/0` is, with the
  same status.
  """
  def rollback(repo, version) do
    load_app()

    {:ok, _, _} =
      MigrationLocks.with_repo(repo, :down, &Ecto.Migrator.run(&1, :down, to: version))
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
  Mints the key another node joins with to take the gateway over: the first
  step of moving the gateway to another node. `docs/gateway-move.md` is the
  whole procedure.

      bin/sixnet eval 'Sixnet.Release.gateway_move_key("/run/gateway.env")'

  The file is the same as `bootstrap_gateway/1` writes, and as much a secret:
  only its owner can read it, and the key is never printed. The key joins one
  node as the gateway's machine, once, within ten minutes. The node that
  joins is given nothing until `gateway_move_begin/1` names it the gateway.

  It refuses where there has been no gateway (`bootstrap_gateway/1` stands the
  first one up), where a node has already joined for the move
  (`gateway_move_discard/1` ends one that is not the node you started), and
  where the file exists. A key minted before and not used is ended when another
  is minted, so one key is good at a time. Where the gateway was revoked, or its
  listener removed, it mints one: another node is then the way to a gateway.
  """
  def gateway_move_key(path) when is_binary(path) do
    case with_services(fn -> GatewayBootstrap.another(path) end) do
      {:ok, {:minted, %{enrollment_id: id, expires_at: expires_at}}} ->
        IO.puts("""
        wrote #{path} (enrollment #{id})
        Its key joins one node as the gateway's machine, once, before #{DateTime.to_iso8601(expires_at)}.
        Start the new gateway with it, then run gateway_move_begin(dry_run: true).
        """)

      {:error, :no_gateway} ->
        raise "There is no gateway to move. bootstrap_gateway/1 stands the first one up."

      {:error, {:joined, node}} ->
        raise "Node #{node.id} (#{node.name}, head node #{node.head_node_id}) has joined to " <>
                "take the gateway already. Go on with gateway_move_begin/1. If it is not " <>
                "the node you started, end it with gateway_move_discard(\"#{node.id}\") " <>
                "and mint another key. To delete it at the head changes nothing here."

      {:error, :file_exists} ->
        raise "#{path} exists. If its key is still good, start the new gateway with it. " <>
                "If not, delete the file first: the key in it is ended when another is minted."

      {:error, :key_outstanding} ->
        raise "A key minted before for the gateway's machine could not be ended, so no " <>
                "other was minted. Run this again."

      {:error, :minted_beside} ->
        raise "Another key was minted at the same time, and this one is ended. " <>
                "Delete #{path}, and run this again, once."

      {:error, reason} ->
        raise "No key was minted: #{inspect(reason)}"
    end
  end

  @doc """
  Ends a node that joined with `gateway_move_key/1`'s key and is not the one
  you started, before `gateway_move_begin/1` names it:

      bin/sixnet eval 'Sixnet.Release.gateway_move_discard("<node id>")'

  The id is the one `gateway_move_begin(dry_run: true)` and
  `gateway_move_key/1` print, and not the head's. The node is revoked, here and
  at the head, and cannot be brought back. After it `gateway_move_key/1` mints
  another key.

  It refuses the installation's gateway, a node that is the gateway of any
  network, the node a move came from, and a node that did not join as the
  gateway's machine. Nothing is changed then.
  """
  def gateway_move_discard(node_id) when is_binary(node_id) do
    case with_services(fn -> GatewayMove.discard(node_id) end) do
      {:ok, {:revoked, node}} ->
        IO.puts("""
        revoked node #{node.id} (#{node.name}, head node #{node.head_node_id}): no move goes to it
        No network's gateway was changed. Stop that gateway and delete the key's file, then mint another key with gateway_move_key/1.
        """)

      {:ok, {:already_revoked, node}} ->
        IO.puts("node #{node.id} (#{node.name}) is revoked already. Nothing was changed.")

      {:error, reason} ->
        raise "Node #{node_id} was not discarded, and nothing was changed: " <>
                kept_node(reason)
    end
  end

  defp kept_node(:not_found),
    do:
      "there is no such node. The id is the one " <>
        "gateway_move_begin(dry_run: true) prints, and not the head's."

  defp kept_node(:not_the_gateways),
    do: "it did not join as the gateway's machine, so no move goes to it."

  defp kept_node(:gateway),
    do: "it is the installation's gateway. Another move takes the gateway from it."

  defp kept_node({:gateway_of, networks}) do
    "it is the gateway of #{length(networks)} network(s), " <>
      "#{hd(networks).id} (#{hd(networks).slug}) among them."
  end

  defp kept_node(:was_gateway),
    do:
      "it was the gateway before, and a move came from it. gateway_move_end/2 ends such a " <>
        "node, once another is the gateway."

  defp kept_node(reason), do: refusal(reason)

  @doc """
  Names the node that joined with `gateway_move_key/1`'s key the installation's
  gateway: takes the old node's listener out of the platform's own network and
  places the new node there, in one transaction. Run it with `dry_run: true`
  first, which says which node it would name and writes nothing:

      bin/sixnet eval 'Sixnet.Release.gateway_move_begin(dry_run: true)'
      bin/sixnet eval 'Sixnet.Release.gateway_move_begin()'

  Until a node has joined after the gateway's it removes nothing and says so,
  and so does a second run. Every other network keeps the old node's listener
  until `gateway_move_out_of/2`.
  """
  def gateway_move_begin(opts \\ []) do
    case with_services(fn -> GatewayMove.begin(opts) end) do
      {:ok, {:nothing, gateway}} ->
        IO.puts(
          "the gateway is node #{gateway.id} (#{gateway.name}), and no node has joined " <>
            "after it. Nothing was removed."
        )

      {:ok, {done, %{from: from, to: to}}} ->
        {removes, places} =
          if done == :moved, do: {"removed", "placed"}, else: {"would remove", "would place"}

        IO.puts(
          Enum.join(
            [
              if(from,
                do:
                  "#{removes} the gateway listener of node #{from.id} (#{from.name}) " <>
                    "in the platform's own network",
                else: "the old node's listener was removed from the platform's own network before"
              ),
              "#{places} node #{to.id} (#{to.name}, head node #{to.head_node_id}, " <>
                "joined #{DateTime.to_iso8601(to.inserted_at)}) there as the gateway"
            ] ++ if(done == :moved, do: [], else: ["Nothing was changed."]),
            "\n"
          )
        )

      {:error, :no_gateway} ->
        raise "There is no gateway to move. bootstrap_gateway/1 stands the first one up."

      {:error, :no_successor} ->
        raise "The old node's listener is removed from the platform's own network, and no " <>
                "node that joined after it is there to place. Mint a key with " <>
                "gateway_move_key/1 and start the new gateway with it."

      {:error, reason} ->
        raise "The gateway was not moved, and the installation's gateway is as it was: " <>
                refusal(reason)
    end
  end

  @doc """
  Moves one network to the new gateway, or every network with `:all`: in each
  it removes the old node's gateway listener and places the new gateway, in
  one transaction, so that no network is left without a gateway between the
  two. `dry_run: true` lists what it would do and writes nothing:

      bin/sixnet eval 'Sixnet.Release.gateway_move_out_of(:all, dry_run: true)'
      bin/sixnet eval 'Sixnet.Release.gateway_move_out_of("<network id>")'
      bin/sixnet eval 'Sixnet.Release.gateway_move_out_of(:all)'

  It prints a line for each listener, by network and node. It removes only the
  listener of a node that is not the installation's gateway, so before
  `gateway_move_begin/1`, and run a second time, it removes nothing and says
  so. The old node keeps its place and its address in the network. A network
  where the gateway cannot be placed is left as it was and printed as
  `FAILED` with the reason; the others are moved, and the command ends with
  an error that says how many were not.
  """
  def gateway_move_out_of(target, opts \\ []) when target == :all or is_binary(target) do
    case with_services(fn -> GatewayMove.out_of(target, opts) end) do
      {:ok, %{gateway: gateway, steps: steps}} ->
        count = fn result -> Enum.count(steps, &(&1.result == result)) end
        failed = Enum.count(steps, &match?(%{result: {:error, _reason}}, &1))
        kept = Enum.count(steps, &match?(%{result: {:kept, _reason}}, &1))
        gone = count.(:gone)

        IO.puts(
          Enum.join(
            Enum.map(steps, &move_step/1) ++
              [
                "the gateway is node #{gateway.id} (#{gateway.name}): " <>
                  "#{count.(:removed)} listeners removed, #{count.(:would_remove)} would be" <>
                  if(kept > 0, do: ", #{kept} kept", else: "") <>
                  if(gone > 0, do: ", #{gone} removed by another run", else: "") <>
                  if(failed > 0, do: ", #{failed} FAILED", else: "") <>
                  if(steps == [], do: ". There is no other node's listener to remove.", else: "")
              ],
            "\n"
          )
        )

        if failed > 0 do
          raise "#{failed} networks were not moved, and are as they were. Each is named " <>
                  "above with its reason."
        end

      {:error, :no_gateway} ->
        raise "The installation has no gateway, so nothing was removed. " <>
                "gateway_move_begin/1 names the new node first."

      {:error, :not_found} ->
        raise "There is no network #{inspect(target)}."
    end
  end

  @doc """
  Ends a move: the node the gateway was moved from leaves every network and is
  revoked, once it is the gateway of none. Run it with `dry_run: true` first,
  which names the node and each network its place would end in, and writes
  nothing:

      bin/sixnet eval 'Sixnet.Release.gateway_move_end("<old node id>", dry_run: true)'
      bin/sixnet eval 'Sixnet.Release.gateway_move_end("<old node id>")'

  The id is the one `gateway_move_begin/1` and `gateway_move_out_of/2` print
  for the old node, and not the head's. The node is revoked, here and at the
  head, and cannot be brought back. Nothing of its state directory is needed.

  Its places end one after another, and the revocation comes last. An enrolment
  waits while that step runs, so run it at a quiet time. Stopped part way, it
  leaves the node active with the places that are left. Run again, it ends
  those, and once the node is revoked it changes nothing and says so.

  It refuses the installation's gateway, a node that is the gateway of any
  network still, each of which it names, a node that never was a gateway, and
  any node while the installation has no gateway.
  """
  def gateway_move_end(node_id, opts \\ []) when is_binary(node_id) do
    case with_services(fn -> GatewayMove.finish(node_id, opts) end) do
      {:ok, {:would_revoke, node, ended}} ->
        IO.puts(
          Enum.join(
            [
              "would end the place of node #{node.id} (#{node.name}, head node " <>
                "#{node.head_node_id}, joined #{DateTime.to_iso8601(node.inserted_at)}) in " <>
                places_ended(ended) <> ", and revoke it:"
            ] ++
              Enum.map(ended.networks, &place_line/1) ++
              runner_lines(node) ++ ["Nothing was changed."],
            "\n"
          )
        )

      {:ok, {:revoked, node, ended}} ->
        IO.puts(
          "ended the place of node #{node.id} (#{node.name}, head node #{node.head_node_id}) " <>
            "in #{places_ended(ended)}, and revoked it. The move is over."
        )

      {:ok, {:already_revoked, node, ended}} ->
        IO.puts(
          "ended the place of node #{node.id} (#{node.name}) in #{places_ended(ended)}. " <>
            "It was revoked meanwhile, and not by this run. The move is over."
        )

      {:ok, {:already_revoked, node}} ->
        IO.puts("node #{node.id} (#{node.name}) is revoked already. Nothing was changed.")

      {:error, {:part_way, error, ended}} when is_exception(error) ->
        raise "The database failed while node #{node_id} was being ended. Its place was ended " <>
                "in #{places_ended(ended)}, which stays so, and then this stopped. Run it " <>
                "again: it ends what is left, or says that the node is revoked. " <>
                "The error: " <> Exception.message(error)

      {:error, {:part_way, reason, ended}} ->
        raise "Node #{node_id} was not revoked. Its place was ended in " <>
                places_ended(ended) <>
                ", which stays so, and then this stopped. The next run, once the reason is " <>
                "put right, ends the places that are left: " <> not_over(reason)

      {:error, reason} ->
        raise "Node #{node_id} was not revoked, and nothing was changed: " <> not_over(reason)
    end
  end

  defp places_ended(%{networks: networks, before: 0}), do: "#{length(networks)} network(s)"

  defp places_ended(%{networks: networks, before: before}),
    do: "#{length(networks)} network(s), beside #{before} where it had ended before"

  defp not_over(:not_found),
    do:
      "there is no such node. The id is the one gateway_move_out_of/2 prints for the old " <>
        "node, and not the head's."

  defp not_over({:gateway_of, networks}) do
    "it is the gateway of #{length(networks)} network(s) still. gateway_move_out_of/2 moves " <>
      "them, or says why it does not:\n" <> Enum.map_join(networks, "\n", &place_line/1)
  end

  defp not_over(:never_gateway),
    do:
      "it never was a gateway, so no move came from it. gateway_move_discard/1 ends a node " <>
        "that joined for a move and is not the one you started."

  defp not_over(:no_gateway),
    do:
      "the installation has no gateway. A move is ended only once another node is the " <>
        "installation's gateway: gateway_move_begin/1 names the one that joined for it, and " <>
        "says so where none has."

  defp not_over(:placement_busy),
    do:
      "another placement of the gateway held the lock of the network this had come to for " <>
        "five seconds. Run it again."

  defp not_over(reason), do: kept_node(reason)

  # What goes with the node and is no network's place.
  defp runner_lines(node) do
    for %{id: id, node_id: host} <- ComputerRunners.runners(), host == node.id do
      "It is the host of the computer runner #{id} too, whose door ends with it."
    end
  end

  defp place_line(network), do: "  network #{network.id} (#{network.slug})"

  defp move_step(%{network: network, node_id: node_id, result: result}) do
    did =
      case result do
        :removed ->
          "removed the gateway listener of node #{node_id}, and placed the gateway here"

        :would_remove ->
          "would remove the gateway listener of node #{node_id}, and place the gateway here"

        :gone ->
          "nothing removed: the gateway listener of node #{node_id} was removed while " <>
            "this ran"

        {:kept, :gateway_removed} ->
          "kept the gateway listener of node #{node_id}: " <>
            "the gateway's own listener here was removed before, and would not be placed again"

        {:error, reason} ->
          "FAILED: the gateway listener of node #{node_id} stands as it did, and the " <>
            "gateway was not placed here: " <> refusal(reason)
      end

    "network #{network.id} (#{network.slug}): #{did}"
  end

  # A changeset is printed by what it refused, and not with the row it was of.
  defp refusal(%Ecto.Changeset{errors: errors}), do: inspect(errors)
  defp refusal(reason), do: inspect(reason)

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
  Numbers every device more than one tenant has claimed whose numbers are not
  complete (`Sixnet.Overlay.TenantRevisions`). Run it once when the release
  that first has the tables is deployed, and before that release takes
  writes where that can be done:

      bin/sixnet eval 'Sixnet.Release.fill_tenant_revisions()'

  It prints counts, and for a device it could not fill the node's id and
  the error. It is safe to run again, and while the service runs: a device
  that is complete is left as it is, and each device is filled in a
  transaction of its own under the render lock, so every render waits for
  that one device. A device has thirty minutes. One that fails is rolled
  back and the rest are still filled.

  A device being given to a second tenant waits for that lock too, five
  seconds, and its attach is then answered 503 `retry` with nothing written.
  So run this when no device is being attached.

  A device it has not reached is read from its stored revisions meanwhile,
  to the same answer, and the first render that writes for it fills both its
  documents then. That render reads the device's whole stored history under
  the render lock, which every other render waits on. Running this first is
  what keeps that out of the renders.

  A render does not fill a document with more than
  `Sixnet.Overlay.TenantRevisions.fill_limit/0` stored revisions (5,000): it
  would not be sure to finish in the fifteen seconds a query gets. Such a
  device stays read from its whole history, which is slow and right, and
  each write to it logs a warning that names this command. Only this command
  fills it.
  """
  def fill_tenant_revisions do
    {:ok, %{devices: devices, filled: filled, rows: rows, failed: failed}} =
      with_services(fn -> {:ok, TenantRevisions.fill_all()} end)

    IO.puts(
      "#{devices} devices are claimed by more than one tenant: filled #{filled} " <>
        "(#{rows} rows), #{devices - filled - length(failed)} were complete, " <>
        "#{length(failed)} could not be filled"
    )

    # A node's id and the database's own words, or the error's name. Nothing
    # of a document.
    for {node_id, why} <- failed, do: IO.puts("not filled: node #{node_id}: #{why}")
    :ok
  end

  @doc """
  Has configuration numbers continue past any given out before, after the
  database was restored from a backup (`Sixnet.Overlay.ConfigFloor`). It has to
  be run before the service starts: a configuration that is stored before it
  is run is not covered by it. Run it when the restore is done:

      bin/sixnet eval 'Sixnet.Release.restored()'

  It stores the time, as whole seconds since the start of 2026 by the
  database's clock, and every config stored from then on is numbered past it.
  It prints the number it stored. Every device is also asked again which roots
  it trusts, and counts as holding one, or as having dropped one, once it has
  said so (`Sixnet.Overlay.TrustReport`).

  The number is only ever raised. Run again in the same second, it is kept and
  the command says so.

  Fails, with nothing changed, where the clock gives less than the number that
  is stored, where it and this host's clock are more than five minutes apart,
  or where it gives a number no config could be numbered after. Where the
  clock is wrong, put it right and run the command again before the service
  starts.

  The number is only ever raised, so one that was stored while the clock was
  ahead stays, and the command fails until the clock has passed it. This
  release gives the command no way past that.
  """
  def restored do
    case with_repo(fn -> ConfigFloor.raise_to_clock(Repo) end) do
      {:ok, {:raised, number}} ->
        IO.puts("configurations are numbered past #{number} from now on")

      {:ok, {:kept, number}} ->
        IO.puts("configurations are numbered past #{number}, as they were")

      {:error, {:behind, number, clock}} ->
        raise "nothing was changed: configurations are numbered past #{number}, and the " <>
                "database's clock gives #{clock}, which is less. Either the clock is behind, " <>
                "or the number was stored while it was ahead"

      {:error, {:clocks_apart, database, host}} ->
        raise "nothing was changed: the database's clock says #{database} and this host's " <>
                "says #{host}. Put them right and run this again before the service starts"

      {:error, {:out_of_range, clock}} ->
        raise "nothing was changed: the database's clock gives #{clock}, " <>
                "which no configuration can be numbered after"
    end
  end

  @doc """
  Queues a render of every active node. Run it after the service has been
  rolled back to this release from a later one:

      bin/sixnet eval 'Sixnet.Release.rerender()'

  A node's World is rendered again when an event says something of its changed
  (`Sixnet.Overlay.Renders.stale_node_ids/1`), and a change of release is no
  event. So the Worlds a later release stored stay as it wrote them. A later
  release may have written a service of a kind this one has no row for
  (`Sixnet.Overlay.Kinds`), which this one lets nobody reach, and the stored
  Worlds may still open its port. This renders every node by this release's
  rules.

  The running service does the renders. A node whose World would not change
  gets no new revision. It is safe to run again. `ca_rerender/0` queues the
  same renders, for another reason.
  """
  def rerender do
    {:ok, %{queued: queued}} = with_services(fn -> CARotation.rerender() end)

    IO.puts("queued a render of #{queued} active nodes")
  end

  @doc """
  Says what the stored policies lose now that no policy opens anything at an
  organization's gateway. Run it with the release that carries the rule,
  before that release serves:

      bin/sixnet eval 'Sixnet.Release.policy_gateway_report()'

  It writes nothing, queues nothing and starts no listener, so it is safe
  beside the release that is serving. It compiles each open organization's
  stored policy twice, as releases before the rule did and as this one does,
  against the organization as it is rendered but with a device whose claim has
  lapsed counted as there, and prints, for each organization with anything to
  say:

      network <id> (<slug>), tenant <id>, policy revision <n>
        loses at the gateway: <n> paths (port 443 there stays open: it is the gateway's own listener)
          $.acls[0].dst[1] "fd06:6e7:0:1::1", which names nothing else
            fd06:6e7:0:1::2/128 -> fd06:6e7:0:1::1/128 tcp 9999
        names the gateway as a source, which is unchanged: <n> entries
          $.acls[1].src[0] "gateway"

  and one last line with the totals. At most five entries and five paths are
  shown under each heading, with how many more there are.

  An organization that loses a path has a policy that lets its devices reach
  the platform's gateway on a port of the policy's choosing. From the first
  render under this release the path is gone at both ends, and
  `GET …/check` answers that it is refused. Tell the tenant before the deploy.
  The gateway's own listener is a path the platform grants, and is untouched:
  a range that is lost with that port inside it is lost but for that port.

  A device whose claim has lapsed is reported on as if it had not. What it loses
  does not come back when the claim is renewed.

  Three lines are not losses. `the gateway's listener here is declared and not
  approved` is a network no node of which is rendered until it is: what is
  listed under it is what its first render would have opened, and nobody has
  it today. `UNREAD` is a stored policy the compiler could not take: the
  report says nothing of that organization, so read its policy by hand before
  the deploy, and report it. `FAULT` is a path the rule would open: it only
  takes away, so do not deploy, and report it.
  """
  def policy_gateway_report do
    report = with_services(fn -> Policies.gateway_report() end)
    IO.puts(Enum.join(policy_gateway_lines(report), "\n"))
  end

  @doc false
  # The report as lines, for `policy_gateway_report/0` and for the test that a
  # fault is printed: the rule only takes away, so no stored policy makes one.
  @spec policy_gateway_lines(map()) :: [String.t()]
  def policy_gateway_lines(%{read: read, organizations: organizations, unread: unread}) do
    losing = Enum.count(organizations, &(&1.closed != []))
    paths = organizations |> Enum.map(&length(&1.closed)) |> Enum.sum()
    sources = Enum.count(organizations, &(&1.sources != []))
    faults = organizations |> Enum.map(&length(&1.opened)) |> Enum.sum()

    totals =
      "#{read} policies read: #{losing} lose a path at the gateway (#{paths} paths), " <>
        "#{sources} name the gateway as a source" <>
        if(unread != [], do: ", #{length(unread)} UNREAD", else: "") <>
        if(faults > 0, do: ", #{faults} FAULTS", else: "")

    Enum.flat_map(organizations, &organization_lines/1) ++
      Enum.map(unread, &unread_line/1) ++ [totals]
  end

  @shown 5

  defp organization_lines(%{network: network} = report) do
    [heading(network, report.revision)] ++
      waiting(report.listener) ++
      losses(report) ++
      sources(report.sources) ++
      Enum.map(report.opened, &("  FAULT: the rule would open " <> edge(&1)))
  end

  defp heading(network, revision) do
    "network #{network.id} (#{network.slug}), tenant #{network.tenant_id}, " <>
      "policy revision #{revision}"
  end

  defp unread_line(%{network: network, revision: revision, error: error}) do
    "UNREAD: " <> heading(network, revision) <> ": the compiler could not take it: " <> error
  end

  defp waiting(%{declared?: true}) do
    [
      "  the gateway's listener here is declared and not approved: no node in this network " <>
        "is rendered until it is, so nobody has these paths today"
    ]
  end

  defp waiting(_listener), do: []

  defp losses(%{closed: [], destinations: []}), do: []

  defp losses(%{closed: closed, destinations: destinations, listener: listener}) do
    by_entry = Enum.flat_map(destinations, & &1.at_gateway)

    ["  loses at the gateway: #{length(closed)} paths" <> kept(listener)] ++
      shown(
        destinations,
        fn entry ->
          ["    #{entry.path} #{inspect(entry.selector)}, #{beside(entry.others)}"] ++
            shown(entry.at_gateway, &["      " <> edge(&1)], "      ")
        end,
        "    "
      ) ++
      shown(
        closed -- by_entry,
        &["    " <> edge(&1) <> ", by no entry that names the gateway"],
        "    "
      )
  end

  # The listener's own port is not a policy's to open or close. A range that
  # is lost with it inside is printed whole, and this says what stays.
  defp kept(%{port: port}),
    do: " (port #{port} there stays open: it is the gateway's own listener)"

  defp kept(nil), do: ""

  defp sources([]), do: []

  defp sources(entries) do
    ["  names the gateway as a source, which is unchanged: #{length(entries)} entries"] ++
      shown(entries, &["    #{&1.path} #{inspect(&1.selector)}"], "    ")
  end

  defp shown(items, lines, indent) do
    more = length(items) - @shown

    Enum.flat_map(Enum.take(items, @shown), lines) ++
      if(more > 0, do: ["#{indent}and #{more} more"], else: [])
  end

  defp beside(0), do: "which names nothing else"
  defp beside(1), do: "which names 1 other node too"
  defp beside(others), do: "which names #{others} other nodes too"

  defp edge({src, dst, proto, {first, last}}) do
    ports = if first == last, do: "#{first}", else: "#{first}-#{last}"
    "#{src} -> #{dst} #{protocol(proto)} #{ports}"
  end

  defp protocol(nil), do: "any protocol"
  defp protocol(6), do: "tcp"
  defp protocol(17), do: "udp"
  defp protocol(58), do: "icmpv6"
  defp protocol(number), do: "protocol #{number}"

  @doc """
  Says what the stored policies lose now that a policy gives nothing to a
  machine of the platform's that has a place in the organization and is not
  its gateway. That is the gateway's old node part way through a move, so with
  no move part done it prints the last line and no other. Run it with the
  release that carries the rule, before that release serves:

      bin/sixnet eval 'Sixnet.Release.policy_platform_machine_report()'

  It writes nothing, queues nothing and starts no listener, so it is safe
  beside the release that is serving. It compiles each open organization's
  stored policy twice, once without the rule that gives nothing to a machine
  of the platform's that is not the gateway and once with it, and prints, for
  each organization with anything to say:

      network <id> (<slug>), tenant <id>, policy revision <n>
        the platform's machine here that is not the gateway: gateway (fd06:6e7:0:1::1/128)
        loses at such a machine: <n> paths
          $.acls[0].dst[1] "fd06:6e7:0:1::1", which names nothing else
          fd06:6e7:0:1::2/128 -> fd06:6e7:0:1::1/128 tcp 9999
        loses from such a machine: <n> paths
          $.acls[1].src[0] "gateway", which names nothing else
          fd06:6e7:0:1::1/128 -> fd06:6e7:0:1::2/128 tcp 22

  and one last line with the totals. Under each heading are the entries that
  name the machine, then the paths, at most five of each with how many more
  there are. A path with no entry above it is one `*` or an autogroup opened.

  An organization that loses a path has a policy that names the node its
  gateway moved away from, by itself or with others. This release draws the
  path at neither end. Tell the tenant before the deploy: a rule written for
  its gateway should name the gateway the network has now.

  A device whose claim has lapsed is reported on as if it had not. What it loses
  does not come back when the claim is renewed.

  `UNREAD` is a stored policy the compiler could not take: the report says
  nothing of that organization, so read its policy by hand before the deploy,
  and report it. `FAULT` is a path the rule would open, or one it would close
  that is neither at such a machine nor from one: it does neither, so do not
  deploy, and report it.

  After the policies it prints a line for each of the platform's default paths
  to a service that a node holds which is not the organization's gateway, and
  where there is one counts them at the end of the last line:

      network <id> (<slug>), tenant <id>: the default path fd06:6e7:0:1::1/128 ->
        fd06:6e7:0:1::2/128 api 8443 is held by node <id>, which is not the gateway
        here, and is not drawn

  The way to an approved service is the gateway's alone, and is drawn only for
  the node that is the gateway there. A network that has a gateway has given
  it a path of its own to each such service. In one that has none, every such
  path is listed, and none is drawn until a gateway is placed there.
  """
  def policy_platform_machine_report do
    {report, default_paths} =
      with_services(fn ->
        {Policies.platform_machine_report(), Grants.default_paths_beside_the_gateway()}
      end)

    IO.puts(Enum.join(policy_platform_machine_lines(report, default_paths), "\n"))
  end

  @doc """
  Says what the stored policies would lose if the gateway were moved to
  another node now: the question to ask before the old node's listener is
  removed in any network (see `docs/gateway-move.md`).

      bin/sixnet eval 'Sixnet.Release.gateway_move_report()'

  It writes nothing, queues nothing and starts no listener. It compiles each
  open organization's stored policy twice, as the organization is rendered
  today but with a device whose claim has lapsed counted as there, and the same
  with its gateway's listener removed, and prints, for each organization whose
  policy names its gateway or would lose a path:

      network <id> (<slug>), tenant <id>, policy revision <n>
        the gateway's node here: gateway (fd06:6e7:0:1::1/128)
        would lose at the gateway's node: 0 paths
          $.acls[0].dst[1] "fd06:6e7:0:1::1", which names nothing else
        would lose from the gateway's node: <n> paths
          $.acls[1].src[0] "gateway", which names nothing else
          fd06:6e7:0:1::1/128 -> fd06:6e7:0:1::2/128 tcp 22

  and one last line with the totals. No policy opens anything at the gateway,
  so nothing is lost there: an entry under that heading opens nothing today
  and goes on naming the old node. A path lost from the gateway's node is one
  a rule from the gateway gives it, which the node it moves to is not given
  until the rule names it. A device whose claim has lapsed, and `UNREAD` and
  `FAULT`, are as in `policy_platform_machine_report/0`.
  """
  def gateway_move_report do
    report = with_services(fn -> Policies.platform_machine_report(moved: true) end)
    IO.puts(Enum.join(policy_platform_machine_lines(report, [], true), "\n"))
  end

  @doc false
  # The report as lines, for `policy_platform_machine_report/0`, for
  # `gateway_move_report/0` (`moved?`), and for the test that a fault is
  # printed, which no stored policy makes.
  @spec policy_platform_machine_lines(map(), [map()], boolean()) :: [String.t()]
  def policy_platform_machine_lines(report, default_paths \\ [], moved? \\ false)

  def policy_platform_machine_lines(
        %{read: read, organizations: organizations, unread: unread},
        default_paths,
        moved?
      ) do
    count = fn key -> Enum.count(organizations, &(Map.fetch!(&1, key) != [])) end
    paths = fn key -> organizations |> Enum.map(&length(Map.fetch!(&1, key))) |> Enum.sum() end
    faults = paths.(:opened) + paths.(:elsewhere)

    {at, from} =
      {{count.(:at_machine), paths.(:at_machine)}, {count.(:from_machine), paths.(:from_machine)}}

    totals =
      "#{read} policies read: " <>
        machine_totals(moved?, at, from) <>
        if(unread != [], do: ", #{length(unread)} UNREAD", else: "") <>
        if(faults > 0, do: ", #{faults} FAULTS", else: "") <>
        default_paths_counted(length(default_paths))

    Enum.flat_map(organizations, &machine_lines(&1, moved?)) ++
      Enum.map(unread, &unread_line/1) ++
      Enum.map(default_paths, &default_path_line/1) ++ [totals]
  end

  defp default_paths_counted(0), do: ""

  defp default_paths_counted(count) do
    paths =
      if count == 1,
        do: "1 default path to a service is",
        else: "#{count} default paths to a service are"

    "; #{paths} held by a node that is not the gateway there"
  end

  defp default_path_line(%{network: network, node_id: node, service: service, from: from, to: to}) do
    "network #{network.id} (#{network.slug}), tenant #{network.tenant_id}: the default path " <>
      "#{from} -> #{to} #{Sixnet.Overlay.Kinds.to_word(service.kind)} #{service.port} is held by " <>
      "node #{node}, which is not the gateway here, and is not drawn"
  end

  defp machine_totals(false, {at, at_paths}, {from, from_paths}) do
    "#{at} lose a path at a machine of the platform's that is not their gateway " <>
      "(#{at_paths} paths), #{from} lose a path from one (#{from_paths} paths)"
  end

  defp machine_totals(true, {at, at_paths}, {from, from_paths}) do
    "#{at} would lose a path at their gateway's node if the gateway moved from it " <>
      "(#{at_paths} paths), #{from} would lose a path from it (#{from_paths} paths)"
  end

  defp machine_lines(%{network: network} = report, moved?) do
    {machine, loses, it, would} =
      if moved? do
        {"the gateway's node here", "would lose", "the gateway's node", "the move"}
      else
        {"the platform's machine here that is not the gateway", "loses", "such a machine",
         "the rule"}
      end

    [heading(network, report.revision)] ++
      Enum.map(report.machines, &"  #{machine}: #{&1.dns_label} (#{&1.cidr})") ++
      lost_at_end("#{loses} at #{it}", report.destinations, report.at_machine) ++
      lost_at_end("#{loses} from #{it}", report.sources, report.from_machine) ++
      Enum.map(
        report.elsewhere,
        &("  FAULT: #{would} would close " <>
            edge(&1) <> ", which is neither at #{it} nor from " <> one(moved?))
      ) ++
      Enum.map(report.opened, &("  FAULT: #{would} would open " <> edge(&1)))
  end

  defp one(false), do: "one"
  defp one(true), do: "it"

  defp lost_at_end(_which, [], []), do: []

  defp lost_at_end(which, entries, paths) do
    ["  #{which}: #{length(paths)} paths"] ++
      shown(entries, &["    #{&1.path} #{inspect(&1.selector)}, #{beside(&1.others)}"], "    ") ++
      shown(paths, &["    " <> edge(&1)], "    ")
  end

  @doc """
  Lists what a device holds in a network it is in by a link: every service
  that stands on it there, with the paths to it, and every path it holds
  there. A device that is there by a link takes no service there and is given
  no path there (docs/policy.md, "Links between organisations"), and from
  this release none of these is rendered. Run it with the release that
  carries the rule, before that release serves:

      bin/sixnet eval 'Sixnet.Release.link_guest_services_report()'

  It writes nothing, queues nothing and starts no listener, so it is safe
  beside the release that is serving. It prints two lists, each under its
  heading and each ending in a line of totals. The first, for each network
  with such a service:

      Services on devices that are there by a link:
      network <id> (<slug>), tenant <id>
        <label> (node <id>), there by a link from <provider slug>, its place there active
          api 8080, approved (service <id>): 2 paths, 1 drawn today
            explicit from <label> (node <id>), until 2026-12-30T10:00:00Z, drawn today
            platform_default from <label> (node <id>), no expiry

  The second, for each network where such a device holds a path to a service
  on a device whose place there is its own:

      Paths held by devices that are there by a link:
      network <id> (<slug>), tenant <id>
        <label> (node <id>), there by a link from <provider slug>, its place there active: 2 paths, 1 drawn today
          platform_default to gateway 443 on <label> (node <id>, service <id>), no expiry, path <id>, drawn today
          db_grant to db 5432 on <label> (node <id>, service <id>), until 2026-12-30T10:00:00Z, path <id>, basis_ref <id>

  At most five paths are shown under a service, with how many more there are.
  Every path a device holds is shown, since each is ended by its own id.

  `drawn today` is a path the releases before this one could draw an edge for:
  the service approved, both places active and the path not lapsed. The report
  reads those facts and no others, so `drawn today` is the most that goes and
  may count an edge that is not there: none is drawn, for one, where a
  tenant's claim on the node at either end has lapsed, or while the network
  has no gateway. From the first render under this release each such edge is gone
  at both ends, the device is no longer told of a service on it there, the
  gateway does not list such a service to lease, and `GET …/check` answers by
  the policy and the provider's export alone. What the consumer's policy and
  the provider's export allow is untouched. Tell the tenant before the deploy.

  A relay that a network's exit is set to says so on its line:

          egress 8443, approved, the network's selected exit (service <id>): 1 path, 1 drawn today

  From the first render under this release no device leaves through it, so
  that network has no exit until it selects another relay or clears the
  selection. The selection itself stays as it was made, and the line of totals
  counts such relays.

  Nothing here is ended or deleted: the rows stay as they are and render
  nothing. The consumer's network can remove each service by its id and
  revoke each path by its own, but for a `platform_default`, which ends with
  the device's node or when the place becomes the device's own. A stored World
  changes when its node is next rendered, so follow the deploy with
  `rerender/0`. `control/README.md` has the steps.
  """
  def link_guest_services_report do
    {services, held} =
      with_services(fn -> {OrgLinks.guest_services(), OrgLinks.guest_held_paths()} end)

    IO.puts(Enum.join(link_guest_services_lines(services, held), "\n"))
  end

  @doc false
  # The report as lines, for `link_guest_services_report/0` and its test.
  @spec link_guest_services_lines([OrgLinks.guest_service()], [OrgLinks.guest_held_path()]) ::
          [String.t()]
  def link_guest_services_lines(services, held) do
    ["Services on devices that are there by a link:"] ++
      guest_services_lines(services) ++
      ["", "Paths held by devices that are there by a link:"] ++
      guest_held_lines(held)
  end

  defp guest_services_lines(services) do
    paths = Enum.flat_map(services, & &1.paths)

    totals =
      "#{length(services)} services on devices that are there by a link " <>
        "(#{Enum.count(services, &(&1.status == :approved))} approved" <>
        selected_exits(Enum.count(services, & &1.selected_exit?)) <>
        "), in " <>
        "#{services |> Enum.uniq_by(& &1.network.id) |> length()} networks: " <>
        "#{length(paths)} paths to them, #{Enum.count(paths, & &1.open?)} drawn today"

    lines =
      for {network, in_network} <- chunk_by(services, & &1.network),
          line <-
            [network_line(network)] ++
              for(
                {device, on_device} <- chunk_by(in_network, &guest_device/1),
                line <- [device | Enum.flat_map(on_device, &guest_service_lines/1)],
                do: line
              ),
          do: line

    lines ++ [totals]
  end

  defp guest_held_lines(held) do
    totals =
      "#{length(held)} paths held by devices that are there by a link, in " <>
        "#{held |> Enum.uniq_by(& &1.network.id) |> length()} networks: " <>
        "#{Enum.count(held, & &1.open?)} drawn today"

    lines =
      for {network, in_network} <- chunk_by(held, & &1.network),
          line <-
            [network_line(network)] ++
              for(
                {device, paths} <- chunk_by(in_network, &guest_device/1),
                line <-
                  ["#{device}: #{counted(paths)}" | Enum.map(paths, &guest_held_line/1)],
                do: line
              ),
          do: line

    lines ++ [totals]
  end

  defp network_line(network),
    do: "network #{network.id} (#{network.slug}), tenant #{network.tenant_id}"

  # Runs of neighbours with one key, in the order given: the list is sorted.
  defp chunk_by(items, key) do
    items
    |> Enum.chunk_by(key)
    |> Enum.map(fn [first | _rest] = run -> {key.(first), run} end)
  end

  defp guest_device(held) do
    "  #{held.label} (node #{held.node_id}), there by a link from " <>
      "#{held.provider_slug || "a link that is gone"}, its place there " <>
      if(held.place == :active, do: "active", else: "ended")
  end

  defp counted(paths) do
    open = Enum.count(paths, & &1.open?)

    case paths do
      [] -> "no paths"
      [_one] -> "1 path, #{open} drawn today"
      _several -> "#{length(paths)} paths, #{open} drawn today"
    end
  end

  defp guest_service_lines(%{paths: paths} = service) do
    [
      "    #{service.kind} #{service.port}, #{service.status}" <>
        if(service.selected_exit?, do: ", the network's selected exit", else: "") <>
        " (service #{service.service_id}): #{counted(paths)}"
    ] ++ shown(paths, &[guest_path_line(&1)], "      ")
  end

  # Said only where there is one, so the line reads as it did where there is none.
  defp selected_exits(0), do: ""
  defp selected_exits(1), do: ", 1 a network's selected exit"
  defp selected_exits(count), do: ", #{count} networks' selected exits"

  defp guest_path_line(path) do
    "      #{path.basis} from #{path.grantee_label} (node #{path.grantee_node_id}), " <>
      until(path) <> if(path.open?, do: ", drawn today", else: "")
  end

  defp guest_held_line(path) do
    "    #{path.basis} to #{path.kind} #{path.port} on #{path.host_label} " <>
      "(node #{path.host_node_id}, service #{path.service_id}), " <>
      until(path) <>
      ", path #{path.path_id}" <>
      if(path.basis_ref, do: ", basis_ref #{path.basis_ref}", else: "") <>
      if(path.open?, do: ", drawn today", else: "")
  end

  defp until(%{expires_at: nil}), do: "no expiry"
  defp until(%{expires_at: %DateTime{} = at}), do: "until #{DateTime.to_iso8601(at)}"

  @doc """
  Lists the devices whose tags were set before their present claim. A tag
  belongs to the claim it was set under and goes with it (docs/policy.md,
  "Tags"). Run it with the release that carries the rule, before that release
  serves:

      bin/sixnet eval 'Sixnet.Release.earlier_claim_tags_report()'

  It writes nothing, queues nothing and starts no listener, so it is safe
  beside the release that is serving. A line for each such device in each
  network, and then a line of totals, where a place is one device in one
  network:

      network <id> (<slug>), tenant <id>
        <label> (node <id>), claimed again 2026-12-30T10:00:00Z: tag:db, tag:web
      1 places of 1 devices carry tags set before their present claim, in 1 networks

  The network's owner clears the tags of each, or sets them again. Either makes
  them the present claim's, and that line is gone. `control/README.md` has the
  steps.
  """
  def earlier_claim_tags_report do
    tagged = with_services(&Grants.tagged_under_an_earlier_claim/0)
    IO.puts(Enum.join(earlier_claim_tags_lines(tagged), "\n"))
  end

  @doc false
  # The report as lines, for `earlier_claim_tags_report/0` and its test.
  @spec earlier_claim_tags_lines([Grants.tagged_earlier()]) :: [String.t()]
  def earlier_claim_tags_lines(tagged) do
    networks = chunk_by(tagged, & &1.network)

    lines =
      for {network, devices} <- networks,
          line <- [network_line(network) | Enum.map(devices, &earlier_claim_tags_line/1)],
          do: line

    devices = tagged |> Enum.uniq_by(& &1.node_id) |> length()

    lines ++
      [
        "#{length(tagged)} places of #{devices} devices carry tags set before " <>
          "their present claim, in #{length(networks)} networks"
      ]
  end

  defp earlier_claim_tags_line(device) do
    "  #{device.label} (node #{device.node_id}), claimed again " <>
      "#{DateTime.to_iso8601(device.claimed_at)}: #{Enum.join(device.tags, ", ")}"
  end

  @doc """
  Lists the networks whose slug has the form of an id, for each tenant. A new
  network may not have such a slug, and one that has it keeps it. Run it with
  the release that carries the rule, before that release serves:

      bin/sixnet eval 'Sixnet.Release.slugs_of_id_form_report()'

  It writes nothing, queues nothing and starts no listener, so it is safe
  beside the release that is serving. A line for each tenant that has one, a
  line for each of its networks, closed ones included, and then a line of
  totals:

      tenant <id>: 2 networks
        network <id> (<slug>)
        network <id> (<slug>), closed
      2 networks of 1 tenants have a slug of the form of an id

  `control/README.md` has the steps.
  """
  def slugs_of_id_form_report do
    with_services(&Network.with_slugs_of_id_form/0)
    |> slug_lines(&"#{&1.id} (#{&1.slug})", "a slug of the form of an id")
    |> IO.puts()
  end

  @doc """
  Lists the networks whose slug is not one DNS label, for each tenant: one that
  is empty, has a dot, or is longer than 63 bytes. A new network's is always
  one, and an import refuses one that is not.

      bin/sixnet eval 'Sixnet.Release.slugs_not_one_label_report()'

  It writes nothing, queues nothing and starts no listener, so it is safe
  beside the release that is serving. A line for each tenant that has one, a
  line for each of its networks, closed ones included, by id and never by its
  slug, and then a line of totals:

      tenant <id>: 2 networks
        network <id>
        network <id>, closed
      2 networks of 1 tenants have a slug that is not one DNS label

  `control/README.md` says what to do.
  """
  def slugs_not_one_label_report do
    with_services(&Network.with_slugs_not_one_label/0)
    |> slug_lines(& &1.id, "a slug that is not one DNS label")
    |> IO.puts()
  end

  # A report of networks by what their slug is, each written by `named`.
  defp slug_lines(networks, named, what) do
    tenants = chunk_by(networks, & &1.tenant_id)

    lines =
      for {tenant_id, held} <- tenants,
          line <- [
            "tenant #{tenant_id || "none"}: #{length(held)} networks"
            | Enum.map(held, &slug_line(&1, named))
          ],
          do: line

    total = "#{length(networks)} networks of #{length(tenants)} tenants have #{what}"
    Enum.join(lines ++ [total], "\n")
  end

  defp slug_line(network, named) do
    "  network #{named.(network)}" <> if(Network.closed?(network), do: ", closed", else: "")
  end

  @doc """
  Lists the places that change hands at the deploy that first has the rule: a
  person's device is in a network in its own right while the person is a member
  there, and by a link otherwise (docs/policy.md, "Links between
  organisations"). Run it with the release that carries the rule, before that
  release serves:

      bin/sixnet eval 'Sixnet.Release.link_place_report()'

  It writes nothing, queues nothing and starts no listener, so it is safe
  beside the release that is serving. Where nothing changes hands it prints
  that one line. Otherwise, under a heading for each of the three ways:

      Places by a link that become the device's own, as its owner is a member:
      network <id> (<slug>), tenant <id>
        phone.partner (node <id>), by a link from partner: 1 path by `link:` rules stops
          fd06:6e7:0:1::2/128 -> fd06:6e7:0:1::5/128 tcp 5432
      Places of a device's own that have ended and become a link's, as its owner is no member:
      network <id> (<slug>), tenant <id>
        tablet (node <id>), by a link from partner
      Places by a link that have ended and come back as the device's own, as its owner is a member:
      network <id> (<slug>), tenant <id>
        laptop.partner (node <id>)
      3 places change hands, in 1 networks

  The running service does all three by itself, from
  `Sixnet.Overlay.LinkSweepWorker`, which takes a minute for each 500 owners:
  there is nothing to run. Tell the tenant of the first list before the deploy.
  A `link:` rule opens nothing to a member's device, and the network's other
  rules are for it as for any other. A path is listed where the claim on either
  device has lapsed too: it does not come back when the claim is renewed.

  `UNREAD` is a link whose provider's exports could not be read, or a network
  whose policy could not be: the report says nothing of what they would add.
  """
  def link_place_report do
    IO.puts(Enum.join(link_place_lines(with_services(&OrgLinks.hand_overs/0)), "\n"))
  end

  @doc false
  # The report as lines, for `link_place_report/0` and its test.
  @spec link_place_lines(OrgLinks.hand_overs()) :: [String.t()]
  def link_place_lines(%{to_owners: [], to_links: [], back_to_owners: [], unread: []}),
    do: ["nothing changes hands"]

  def link_place_lines(%{unread: unread} = found) do
    to_owners = Enum.map(found.to_owners, &Map.merge(&1.place, Map.take(&1, [:from, :edges])))
    all = to_owners ++ found.to_links ++ found.back_to_owners

    places_under(
      "Places by a link that become the device's own, as its owner is a member:",
      to_owners,
      &to_owner_lines/1
    ) ++
      places_under(
        "Places of a device's own that have ended and become a link's, as its owner is no member:",
        found.to_links,
        &["  #{&1.label} (node #{&1.node_id}), by a link from #{&1.to}"]
      ) ++
      places_under(
        "Places by a link that have ended and come back as the device's own, as its owner is a member:",
        found.back_to_owners,
        &["  #{&1.label} (node #{&1.node_id})"]
      ) ++
      Enum.map(unread, &"UNREAD: link #{&1.link_id}: #{&1.error}") ++
      [
        "#{length(all)} places change hands, in " <>
          "#{all |> Enum.uniq_by(& &1.network.id) |> length()} networks"
      ]
  end

  defp places_under(_heading, [], _lines), do: []

  defp places_under(heading, places, lines) do
    [heading] ++
      for {network, in_network} <- chunk_by(places, & &1.network),
          line <- [network_line(network) | Enum.flat_map(in_network, lines)],
          do: line
  end

  @doc """
  Lists the places whose name is not the one their events give them, and with
  `rewrite: true` puts each right:

      bin/sixnet eval 'Sixnet.Release.misnamed_places()'
      bin/sixnet eval 'Sixnet.Release.misnamed_places(rewrite: true)'

  Run it only once this release alone serves. An instance of an earlier one
  writes a place it touches without reading the name in its later events.

  Without `rewrite: true` it writes nothing. It starts no listener, so it is
  safe beside the release that is serving, which does the renders. It prints,
  for each network, each place's name, its node and the name its events give it,
  with the node that has that name where another does:

      network <id> (<slug>), tenant <id>
        phone.partner (node <id>): phone by its events
        laptop.partner (node <id>): laptop by its events, which node <id> has
      2 places have another name than their events give them, in 1 networks

  With `rewrite: true` a place is written again from its events, which appends
  none. One whose name another device has is given a new name by a `relabeled`,
  and a line for each says so once it is committed. The last line has how many of
  each there were:

      RENAMED: node <id> in network <id>: laptop.partner is now laptop-2
      rewrote 1, renamed 1, refused 0

  A network's places are put right together or not at all. Where a write fails
  they are left as they are, with a `REFUSED` line that has the network and the
  kind of error, and the next network goes on. Each node whose documents have
  one of the names is queued a render.
  """
  def misnamed_places(opts \\ []) do
    with_services(fn ->
      places = Grants.misnamed()
      IO.puts(Enum.join(misnamed_lines(places), "\n"))

      if Keyword.get(opts, :rewrite, false) do
        done =
          for {network, listed} <- chunk_by(places, & &1.network),
              do: put_names_right(network, length(listed))

        [rewrote, renamed, refused] = Enum.zip_with([[0, 0, 0] | done], &Enum.sum/1)
        IO.puts("rewrote #{rewrote}, renamed #{renamed}, refused #{refused}")
      end
    end)

    :ok
  end

  # How many of a network's places were written again, renamed and refused.
  # Printed as each network is done, so that a new name is told though a later
  # network stops the command.
  defp put_names_right(network, listed) do
    case Grants.put_names_right(network) do
      {:ok, places} ->
        {renamed, rewritten} = Enum.split_with(places, & &1.holder)

        for place <- renamed do
          IO.puts(
            "RENAMED: node #{place.node_id} in network #{network.id}: " <>
              "#{place.label} is now #{place.now}"
          )
        end

        [length(rewritten), length(renamed), 0]

      {:error, reason} ->
        IO.puts(
          "REFUSED: network #{network.id} (#{network.slug}): #{Grants.refusal_kind(reason)}"
        )

        [0, 0, listed]
    end
  end

  defp misnamed_lines(places) do
    networks = chunk_by(places, & &1.network)

    lines =
      for {network, in_network} <- networks,
          line <- [network_line(network) | Enum.map(in_network, &misnamed_line/1)],
          do: line

    lines ++
      [
        "#{length(places)} places have another name than their events give them, " <>
          "in #{length(networks)} networks"
      ]
  end

  defp misnamed_line(%{holder: holder} = place) do
    "  #{place.label} (node #{place.node_id}): #{place.named} by its events" <>
      if(holder, do: ", which node #{holder} has", else: "")
  end

  defp to_owner_lines(%{edges: :unread} = place) do
    [
      "  #{place.label} (node #{place.node_id}), by a link from #{place.from}: " <>
        "UNREAD: the network's policy could not be read"
    ]
  end

  defp to_owner_lines(%{edges: edges} = place) do
    stops =
      case length(edges) do
        1 -> "1 path by `link:` rules stops"
        count -> "#{count} paths by `link:` rules stop"
      end

    ["  #{place.label} (node #{place.node_id}), by a link from #{place.from}: #{stops}"] ++
      shown(edges, &["    " <> edge(&1)], "    ")
  end

  @doc """
  Lists the machines and runtimes that are registered in an open network and
  have no place there, and with `queue: true` queues a grant for each:

      bin/sixnet eval 'Sixnet.Release.machines_without_a_place()'
      bin/sixnet eval 'Sixnet.Release.machines_without_a_place(queue: true)'

  Without `queue: true` it writes nothing. It starts no listener, so it is safe
  beside the release that is serving, which does the grants. It prints, for
  each network:

      network <id> (<slug>), tenant <id>
        <name> (node <id>)
      1 without a place, in 1 networks

  and with `queue: true` a last line that says how many grants it queued. A
  machine that registered a moment ago is listed until its own grant has run. A
  closed network is not listed: its reopening queues the grants. It is safe to
  run again: a machine that has its place by then is given nothing more.
  """
  def machines_without_a_place(opts \\ []) do
    {owed, queued} =
      with_services(fn ->
        owed = Enum.sort_by(GrantWorker.owed(), &{&1.network.slug, &1.name, &1.node_id})

        if Keyword.get(opts, :queue, false) do
          {:ok, jobs} = GrantWorker.enqueue_owed(owed)
          {owed, ["queued #{length(jobs)} grants"]}
        else
          {owed, []}
        end
      end)

    networks = chunk_by(owed, & &1.network)

    lines =
      for {network, nodes} <- networks,
          line <- [network_line(network) | Enum.map(nodes, &"  #{&1.name} (node #{&1.node_id})")],
          do: line

    totals = "#{length(owed)} without a place, in #{length(networks)} networks"
    IO.puts(Enum.join(lines ++ [totals] ++ queued, "\n"))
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

  @doc """
  Says where the certificate authority's roots stand, and writes nothing: each
  root with its state and the `sha256` it is named by; under each root nodes
  are told to trust, the nodes that do not hold it and why; and under each
  retired root, whether its retirement is finished, how many nodes were asked
  and how many were not, and the nodes that still trust it, the ones of which
  that is not known, and the ones accepted with `ca_accept/3`.

      bin/sixnet eval 'Sixnet.Release.ca_status()'

  A node holds a root when its client's last poll said the root is in the
  pool it verifies the gateway with, said so of a document that carries the
  root, and every document rendered for it since carries the root.
  `README.md` has the
  procedure this is read during.
  """
  def ca_status do
    status = with_services(fn -> CARotation.status() end)

    IO.puts(
      Enum.join(
        ["certificate authority roots, oldest first:"] ++
          Enum.map(status.roots, &("  " <> ca_root(&1))) ++
          ["active nodes that verify the gateway: #{status.nodes}"] ++
          Enum.flat_map(status.live, &ca_held(&1, status.nodes)) ++
          ca_retired(status.retired),
        "\n"
      )
    )
  end

  @doc """
  Mints a second root and has every node told to trust it beside the one that
  issues. Nothing is signed with it until `ca_activate/2`.

      bin/sixnet eval 'Sixnet.Release.ca_stage()'

  The running service does the renders. Follow it with `ca_status/0`.
  """
  def ca_stage do
    case with_services(fn -> CARotation.stage() end) do
      {:ok, %{root: root, queued: queued}} ->
        IO.puts("""
        staged #{ca_name(root)}, sha256 #{root.fingerprint}
        queued a render of #{queued} active nodes, so that each is told to trust it
        Nothing is signed with it yet. Run ca_status to see which nodes hold it.
        """)

      {:error, :rotation_in_progress} ->
        raise "Two roots are already live. Finish that rotation, or abandon it with " <>
                "ca_retire, before staging another. Nothing was changed."

      {:error, reason} ->
        raise "No root was staged: #{inspect(reason)}"
    end
  end

  @doc """
  Moves issuance to the staged root named by its `sha256`, as `ca_status/0`
  prints it. It refuses while any node does not hold that root, and names
  them, and for fifteen minutes after the root was staged:

      bin/sixnet eval 'Sixnet.Release.ca_activate("SHA256")'

  `force: true` moves it anyway, and is the only option: anything else is
  refused. Each node named then has to join again, unless its client takes the
  root on before the gateway changes certificate:

      bin/sixnet eval 'Sixnet.Release.ca_activate("SHA256", force: true)'

  A gateway is given a certificate under the new root the next time it asks
  for one. Restart each, so that it asks now.
  """
  def ca_activate(fingerprint, opts \\ []) do
    ca_moved(with_services(fn -> CARotation.activate(ca_fingerprint(fingerprint), opts) end))
  end

  @doc """
  Moves issuance back to the root it was moved from, named by its `sha256`:
  the way out of `ca_activate/2`, for as long as neither root is retired.

      bin/sixnet eval 'Sixnet.Release.ca_reverse("SHA256")'

  It asks what `ca_activate/2` asks and takes the same one option. Restart
  each gateway afterwards, as after `ca_activate/2`.
  """
  def ca_reverse(fingerprint, opts \\ []) do
    ca_moved(with_services(fn -> CARotation.reverse(ca_fingerprint(fingerprint), opts) end))
  end

  defp ca_moved({:ok, moved}) do
    IO.puts(
      Enum.join(
        [
          "#{ca_name(moved.issuing)} now issues. #{ca_name(moved.superseded)} is still trusted.",
          "Restart each gateway so that it asks for a certificate under it."
        ] ++ ca_stranded(moved.stranded) ++ ca_unredeemed(moved.unredeemed_until),
        "\n"
      )
    )
  end

  defp ca_moved({:error, {:not_converged, behind}}) do
    IO.puts(Enum.map_join(behind, "\n", &ca_behind/1))

    raise "#{length(behind)} active node(s) do not hold the root issuance would move to. " <>
            "Nothing was changed. Wait for them, or pass force: true: each one whose client " <>
            "has not taken the root on when the gateway changes certificate has to join again."
  end

  defp ca_moved({:error, {:staged_recently, until}}) do
    raise "That root was staged less than fifteen minutes ago. A device that is joining " <>
            "with material made before then holds only the other root. Nothing was changed. " <>
            "Run this again after #{ca_time(until)}, or pass force: true."
  end

  defp ca_moved({:error, {:invalid_options, options}}) do
    raise "The only option is force: true, and this was given #{inspect(options)}. " <>
            "Nothing was changed."
  end

  defp ca_moved({:error, :unknown_root}) do
    raise "No root has that sha256. Run ca_status and copy it from there. Nothing was changed."
  end

  defp ca_moved({:error, {:root_is, :issuing}}) do
    raise "That root already issues. Nothing was changed."
  end

  defp ca_moved({:error, {:root_is, :retired}}) do
    raise "That root is retired. Nothing was changed."
  end

  defp ca_moved({:error, {:root_is, :superseded}}) do
    raise "That root has issued before. Moving back to it is ca_reverse. Nothing was changed."
  end

  defp ca_moved({:error, {:root_is, :staged}}) do
    raise "That root has never issued. Moving to it is ca_activate. Nothing was changed."
  end

  defp ca_moved({:error, :expired}) do
    raise "That root is past its expiry. Nothing was changed."
  end

  @doc """
  Retires the root named by its `sha256`, erases its key, and has every node
  told to stop trusting it:

      bin/sixnet eval 'Sixnet.Release.ca_retire("SHA256")'

  After `ca_activate/2` that is the root that used to issue, and this refuses
  until the root that issues now has signed a certificate since. Check the
  certificate each gateway is serving first, as `README.md` says: this cannot.
  Before `ca_activate/2` it is the staged root, and this abandons the rotation.

  It is not finished when this returns. Run `ca_status/0` until it says the
  retirement is finished: every node has said it no longer trusts the root,
  or has been removed, or has been accepted by name with `ca_accept/3`.
  """
  def ca_retire(fingerprint) do
    case with_services(fn -> CARotation.retire(ca_fingerprint(fingerprint)) end) do
      {:ok, %{root: root, queued: queued}} ->
        IO.puts("""
        retired #{ca_name(root)}, sha256 #{root.fingerprint}; its key is erased
        queued a render of #{queued} active nodes, so that each stops being told to trust it
        Run ca_status until it says the retirement is finished.
        """)

      {:error, :gateway_not_reissued} ->
        raise "The root that issues has signed no certificate since issuance moved to it, so " <>
                "the gateway is still serving one the other root signed. Restart the gateway, " <>
                "check the certificate it serves, and run this again. Nothing was changed."

      {:error, :unknown_root} ->
        raise "No root has that sha256. Run ca_status and copy it from there. " <>
                "Nothing was changed."

      {:error, {:root_is, :issuing}} ->
        raise "That root issues, and the root that issues cannot be retired. Nothing was changed."

      {:error, {:root_is, :retired}} ->
        raise "That root is already retired. Nothing was changed."
    end
  end

  @doc """
  Records that a node will not say whether it dropped a retired root, and why
  it is safe to stop waiting for it. For a node `ca_status/0` lists under
  "not known" and for no other: one that says what it trusts is counted on
  what it says.

      bin/sixnet eval 'Sixnet.Release.ca_accept("SHA256", "NODE-ID", "why")'

  The reason is printed by `ca_status/0` from then on. Removing the node is
  the other way to settle it.
  """
  def ca_accept(fingerprint, node_id, reason) when is_binary(node_id) and is_binary(reason) do
    case with_services(fn -> CARotation.accept(ca_fingerprint(fingerprint), node_id, reason) end) do
      {:ok, node} ->
        IO.puts(
          "accepted node #{node.node_id} (#{node.name || "unnamed"}) without its saying " <>
            "whether it dropped that root: #{inspect(node.reason)}"
        )

      {:error, :unknown_root} ->
        raise "No root has that sha256. Run ca_status and copy it from there. " <>
                "Nothing was changed."

      {:error, {:root_is, state}} ->
        raise "That root is #{state}, not retired. Nothing was changed."

      {:error, :unknown_node} ->
        raise "No node with that id is asked about that root: it does not exist, was " <>
                "removed, is a gateway, or joined after the root was retired. Copy the id " <>
                "from ca_status. Nothing was changed."

      {:error, {:node_is, :done}} ->
        raise "That node says it does not trust that root. There is nothing to accept."

      {:error, {:node_is, :trusting}} ->
        raise "That node still trusts that root, or is still told to. It cannot be " <>
                "accepted: it has to drop the root, or be removed. Nothing was changed."

      {:error, :reason_required} ->
        raise "Give the reason, in words. Nothing was changed."
    end
  end

  def ca_accept(_fingerprint, _node_id, _reason) do
    raise "ca_accept takes the root's sha256, the node's id and a reason, each in quotes. " <>
            "Nothing was changed."
  end

  @doc """
  Prints the certificate of the root named by its `sha256`, for checking what
  a gateway serves against that root alone. A certificate is public.

      bin/sixnet eval 'Sixnet.Release.ca_certificate("SHA256")' > root.pem
  """
  def ca_certificate(fingerprint) do
    fingerprint = ca_fingerprint(fingerprint)
    roots = with_services(fn -> Sixnet.Overlay.CA.roots() end)

    case Enum.find(roots, &(&1.fingerprint == fingerprint)) do
      nil -> raise "No root has that sha256. Run ca_status and copy it from there."
      root -> IO.write(root.certificate_pem)
    end
  end

  @doc """
  Queues a render of every active node, for a node `ca_status/0` says has not
  been rendered with the roots as they are now. Safe to run again.

      bin/sixnet eval 'Sixnet.Release.ca_rerender()'
  """
  def ca_rerender do
    {:ok, %{queued: queued}} = with_services(fn -> CARotation.rerender() end)

    IO.puts("queued a render of #{queued} active nodes")
  end

  # A root is named by the sha256 of its certificate: sixty-four hex digits, as
  # `ca_status` prints it, or as `openssl x509 -fingerprint -sha256` does, in
  # capitals with colons. Anything else names nothing, and is refused here
  # rather than looked up.
  defp ca_fingerprint(fingerprint) when is_binary(fingerprint) do
    digits = fingerprint |> String.replace(":", "") |> String.downcase()

    if digits =~ ~r/\A[0-9a-f]{64}\z/ do
      digits
    else
      raise "Name the root by its sha256, sixty-four hex digits, as ca_status prints it. " <>
              "Nothing was changed."
    end
  end

  defp ca_fingerprint(_other) do
    raise "Name the root by its sha256, in quotes, as ca_status prints it. Nothing was changed."
  end

  defp ca_name(root), do: inspect(root.name)

  defp ca_root(root) do
    Enum.join(
      [
        String.pad_trailing(to_string(root.state), 10),
        ca_name(root),
        "sha256 #{root.fingerprint}",
        "expires #{Date.to_iso8601(DateTime.to_date(root.not_after))}",
        ca_signed(root)
      ],
      "  "
    )
  end

  defp ca_signed(%{state: :retired, retired_at: at}), do: "retired #{ca_time(at)}"
  defp ca_signed(%{last_issued_at: nil}), do: "has signed no certificate since this was recorded"
  defp ca_signed(%{last_issued_at: at}), do: "last signed a certificate #{ca_time(at)}"

  defp ca_time(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp ca_held(%{root: root, behind: behind}, nodes) do
    ["#{ca_name(root)} (#{root.state}): held by #{nodes - length(behind)} of #{nodes}"] ++
      Enum.map(behind, &ca_behind/1) ++ ca_warning(root, behind)
  end

  defp ca_warning(_root, []), do: []

  defp ca_warning(%{state: :issuing}, behind) do
    [
      "  These #{length(behind)} cannot be seen to trust the certificate the gateway serves. " <>
        "One that is running and reaching the service is waiting on its next poll, or runs " <>
        "a client that does not say what it trusts."
    ]
  end

  defp ca_warning(_root, behind) do
    [
      "  Moving issuance to this root with force: true would strand these #{length(behind)}: " <>
        "each has to join again unless its client takes the root on before the gateway " <>
        "changes certificate."
    ]
  end

  defp ca_retired(retired), do: Enum.flat_map(retired, &ca_retirement/1)

  defp ca_retirement(%{root: root} = retirement) do
    ["#{ca_name(root)} (retired): #{ca_finished(retirement)}", ca_counted(retirement)] ++
      ca_not_asked(retirement) ++
      ca_listed(
        "still trusted by #{length(retirement.trusted_by)}:",
        retirement.trusted_by,
        &ca_trusting/1
      ) ++
      ca_listed(
        "not known, #{length(retirement.unknown)}: each has to say so on its next poll " <>
          "(a client that says what it trusts, and of which document), or be removed, or " <>
          "be accepted by name with ca_accept:",
        retirement.unknown,
        &ca_unknown/1
      ) ++
      ca_listed(
        "accepted without its word, #{length(retirement.accepted)}:",
        retirement.accepted,
        &ca_accepted/1
      )
  end

  # The line a person reads first. "Every node" is said only of a fleet in
  # which every node was asked.
  defp ca_finished(%{asked: 0, not_asked: not_asked}) when not_asked > 0,
    do: "finished. No node was asked."

  defp ca_finished(%{trusted_by: [], unknown: []} = retirement) do
    who = if retirement.not_asked == 0, do: "Every node", else: "Every node that was asked"

    case length(retirement.accepted) do
      0 -> "finished. #{who} says it no longer trusts it."
      n -> "finished. #{who} says it no longer trusts it, but for #{n} accepted without its word."
    end
  end

  defp ca_finished(%{trusted_by: [], unknown: unknown}) do
    if Enum.all?(unknown, &(&1.reason == :not_kept)) do
      "NOT finished, though no node is known to trust it: what #{length(unknown)} node(s) " <>
        "last said can no longer be checked. Each said it does not trust the root, of a " <>
        "document that is no longer kept (a superseded document is kept thirty days). A " <>
        "retirement that had finished reads like this once a node has been away that long " <>
        "and its document has changed; whether this one had finished is not recorded. " <>
        "Each says again when it next polls."
    else
      "NOT finished"
    end
  end

  defp ca_finished(_retirement), do: "NOT finished"

  # These add up: the fleet is the asked and the not asked, and the asked are
  # the four that follow.
  defp ca_counted(retirement) do
    "  of #{retirement.nodes} active nodes that verify the gateway: #{retirement.asked} " <>
      "asked (#{retirement.done} no longer trust it, #{length(retirement.trusted_by)} still " <>
      "trust it, #{length(retirement.unknown)} not known, #{length(retirement.accepted)} " <>
      "accepted), #{retirement.not_asked} not asked"
  end

  defp ca_not_asked(%{not_asked: 0}), do: []

  defp ca_not_asked(%{not_asked: not_asked, joined_by: joined_by}) do
    [
      "  not asked, #{not_asked}: each joined after #{ca_time(joined_by)}, when nothing a " <>
        "device could join with still carried this root, and does not name it. A device " <>
        "enrolled from a kept copy of the old roots names it, and is asked."
    ]
  end

  defp ca_listed(_heading, [], _line), do: []
  defp ca_listed(heading, nodes, line), do: ["  " <> heading] ++ Enum.map(nodes, line)

  defp ca_unknown(node) do
    "  node #{node.node_id} (#{node.name || "unnamed"}) #{ca_unsettled(node)}: its " <>
      "client is #{node.version || "of a version it has not said"}; last heard " <>
      ca_heard(node.last_seen_at)
  end

  defp ca_unsettled(%{reason: :not_reported}), do: "does not say what it trusts"

  defp ca_unsettled(%{reason: :no_document_named}) do
    "says it does not trust it, but not which document its roots are from, so it may " <>
      "have been handed the root since (a client that has just started names no " <>
      "document until its first poll is answered, and says which on its next; one from " <>
      "before clients said which never does)"
  end

  defp ca_unsettled(%{reason: :handed_since, spoken_revision: revision}) do
    "said it does not trust it when its roots were from revision #{revision}, and that " <>
      "document or one rendered for it since carries the root"
  end

  defp ca_unsettled(%{reason: :not_kept, spoken_revision: revision}) do
    "said it does not trust it when its roots were from revision #{revision}, and that " <>
      "document or one since is no longer kept (a superseded document is kept thirty " <>
      "days), so what it was handed since cannot be read"
  end

  defp ca_accepted(node) do
    "  node #{node.node_id} (#{node.name || "unnamed"}): #{inspect(node.reason)}, recorded " <>
      "#{ca_time(node.at)}; last heard #{ca_heard(node.last_seen_at)}"
  end

  defp ca_trusting(%{reason: :reports_it} = node) do
    "  node #{node.node_id} (#{node.name || "unnamed"}) said it trusts it when it last " <>
      "polled#{ca_refused(node)}; last heard #{ca_heard(node.last_seen_at)}"
  end

  defp ca_trusting(%{reason: :rendered_with_it} = node) do
    "  node #{node.node_id} (#{node.name || "unnamed"}) is still told to trust it: its " <>
      "newest document carries it#{ca_unrendered(node)}; last heard " <>
      ca_heard(node.last_seen_at)
  end

  # Why a node that names the root is not going to say anything else yet.
  defp ca_refused(%{render: :closed, lapsed: true}) do
    ", and a tenant's claim on it has lapsed since: it is refused when it polls, and " <>
      "is not rendered, until the claim is renewed"
  end

  defp ca_refused(_node), do: ""

  # Why a node's newest document is not the one it would be rendered now.
  defp ca_unrendered(%{render: :closed, lapsed: true}) do
    ", and it is not being rendered because a tenant's claim on it has lapsed: it keeps " <>
      "that document and is refused when it polls, until the claim is renewed"
  end

  defp ca_unrendered(%{render: render}) when render in [:closed, :awaiting_gateway, :ungranted],
    do: ", and it is not being rendered (#{render}), so it keeps that document"

  defp ca_unrendered(_node), do: " (run ca_rerender)"

  defp ca_stranded([]), do: []

  defp ca_stranded(stranded) do
    ["Forced past #{length(stranded)} node(s) that do not hold it:"] ++
      Enum.map(stranded, &ca_behind/1)
  end

  defp ca_unredeemed(nil), do: []

  defp ca_unredeemed(%DateTime{} = until) do
    [
      "A device joining with material made before this root was staged holds only the " <>
        "other root, and its join fails once the gateway changes certificate. The last " <>
        "such material expires at #{ca_time(until)}."
    ]
  end

  defp ca_behind(node) do
    "  node #{node.node_id} (#{node.name || "unnamed"}) does not hold it: " <>
      ca_reason(node) <> "; last heard #{ca_heard(node.last_seen_at)}"
  end

  defp ca_heard(nil), do: "never"
  defp ca_heard(%DateTime{} = at), do: ca_time(at)

  defp ca_reason(%{reason: :no_document, render: :ungranted}),
    do: "it has no document, because it has no place in any network"

  defp ca_reason(%{reason: :no_document, render: :awaiting_gateway}),
    do: "it has no document, because a network of its has no gateway"

  defp ca_reason(%{reason: :no_document}), do: "it has no document"

  defp ca_reason(%{
         reason: :not_rendered,
         render: :closed,
         lapsed: true,
         rendered_revision: revision
       }) do
    "its newest document, revision #{revision}, does not carry it, and it is not being " <>
      "rendered because a tenant's claim on it has lapsed: it keeps that document and is " <>
      "refused when it polls, until the claim is renewed"
  end

  defp ca_reason(%{reason: :not_rendered, render: render, rendered_revision: revision})
       when render in [:closed, :awaiting_gateway, :ungranted] do
    "its newest document, revision #{revision}, does not carry it, and it is not being " <>
      "rendered (#{render}), so it keeps that document"
  end

  defp ca_reason(%{reason: :not_rendered, rendered_revision: revision}) do
    "its newest document, revision #{revision}, does not carry it; a render is queued, " <>
      "or failed (run ca_rerender)"
  end

  defp ca_reason(%{reason: :not_reported, version: version}) do
    "it has not said what it trusts: its client (#{version || "version unknown"}) is " <>
      "from before clients said, or has not polled"
  end

  defp ca_reason(%{reason: :not_installed, reported: reported, rendered_revision: revision}) do
    "it says it trusts #{ca_short(reported)}, and revision #{revision} carries this root"
  end

  defp ca_reason(%{reason: :not_confirmed, spoken_revision: nil}) do
    "it names this root, but not which document its roots are from, so whether it kept " <>
      "the root through what it was handed since is not known (a client that has just " <>
      "started names no document until its first poll is answered, and says which on " <>
      "its next; one from before clients said which never does)"
  end

  defp ca_reason(%{reason: :not_confirmed, spoken_revision: spoken}) do
    "it names this root, but says its roots are from revision #{spoken}, and that " <>
      "document or one rendered for it since does not carry it"
  end

  defp ca_reason(%{reason: :not_kept, spoken_revision: spoken}) do
    "it names this root, and says its roots are from revision #{spoken}, but that " <>
      "document or one since is no longer kept (a superseded document is kept thirty " <>
      "days), so whether it kept the root cannot be read; it says again on its next poll"
  end

  defp ca_short(fingerprints),
    do: Enum.map_join(fingerprints, " and ", &("sha256 " <> binary_part(&1, 0, 8) <> "…"))

  # What the network's writers need and no more: nothing listens, and jobs are
  # only queued, for the running service to do. On a service that is already
  # running, its own are used.
  defp with_services(fun) do
    if Process.whereis(Sixnet.Supervisor) do
      fun.()
    else
      load_app()
      # Raises on an address that cannot be read. From a child's start the same
      # refusal would come as that child's exit.
      _settings = Repo.config()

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
