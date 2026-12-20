defmodule Sixnet.Import.Gentility do
  @moduledoc """
  Moves Gentility's network into this service, once.

  6net's network was built inside Gentility, and the two have the same thirty
  tables. `run/2` copies them, with the organizations, people and machines they
  name, from Gentility's database into one tenant's. `docs/phase-d-cutover.md`
  is the procedure; `Sixnet.Release.import_gentility/2` is how it is run, and
  `Sixnet.Import.Gentility.Verify` is how it is checked.

  Nothing a node can see changes. Ids, prefixes, addresses, node keys,
  credential hashes, certificates and revision numbers are the source's own, so
  a device that is connected goes on with what it holds.

  ## What is not copied as it is

    * **Ownership.** An organization becomes a network of the tenant, and a
      user, machine, computer or run a subject
      (`Sixnet.Import.Gentility.Accounts`).
    * **Claims.** Every node is given the claim its owner's tenant has on it.
      Gentility has no such table.
    * **Secrets.** The CA's private key and enrolment material are opened with
      `SOURCE_CLOAK_KEY` and encrypted again with this service's own key.
    * **Addresses people write to.** 6net holds none. People are known by name
      or by a label made from their id, an event's actor is cut down to who
      acted, and an address in free text is blanked
      (`Sixnet.Import.Gentility.Scrub`). One anywhere else stops the import.

  ## The platform's organization

  Both sides keep shared infrastructure in one network with the same fixed id,
  `Sixnet.Overlay.Network.platform_id/0`, and every reader asks for it by that
  id: the gateway is an approved `gateway` service on a machine of that network,
  whichever network it serves.

  **`include_platform_gateway: true`, the default, brings it.** The row the
  migrations seeded takes the source's name, slug and prefix, because the slug
  is in its nodes' names and the prefix in their addresses. It and everything in
  it keep no tenant: a client must not be able to read or end the gateway every
  other client uses. Its nodes are claimed by nobody's tenant, which is how the
  gateway is recognised. Every document then renders as it did.

  **`false` leaves it behind**, for an installation that is to have a gateway of
  its own. The platform's network, its machines and their nodes are not copied,
  nor any row that hangs from them, and no node is given a document until
  `Sixnet.Release.bootstrap_gateway/1` has placed one. The numbers that were
  spent stay spent: its prefix and its nodes' places in other networks are not
  given out again, and its revoked keys stay revoked.

  **`infra_network_id`** names one of the tenant's own organizations to move the
  computer runners' hosts into (`Sixnet.Import.Gentility.Runners`). It is the
  one thing here that changes a node's address.

  ## It happens once, or not at all

  It runs only on an installation nothing has been made in
  (`Sixnet.Import.Gentility.Target`), in one transaction that nothing else can
  write beside. Every row is read and checked before the first is written. A dry
  run is that reading, with this side's transaction read-only.
  """

  alias Sixnet.Import.Gentility.Error
  alias Sixnet.Import.Gentility.Rows
  alias Sixnet.Import.Gentility.Runners
  alias Sixnet.Import.Gentility.Source
  alias Sixnet.Import.Gentility.Tables
  alias Sixnet.Import.Gentility.Target
  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Tenants

  @defaults [dry_run: false, include_platform_gateway: true, infra_network_id: nil]

  @type report :: %{
          dry_run: boolean(),
          tables: [{String.t(), read :: non_neg_integer(), written :: non_neg_integer()}],
          claims: non_neg_integer(),
          sequences: %{String.t() => pos_integer()},
          moved_hosts: [Ecto.UUID.t()],
          notes: [String.t()]
        }

  @doc """
  Imports into a tenant, or with `dry_run: true` says what an import would do.

  `{:error, problems}` is every reason found, and nothing written. It raises
  `Sixnet.Import.Gentility.Error` where it could not finish looking.
  """
  @spec run(String.t(), keyword()) :: {:ok, report()} | {:error, [String.t()]}
  def run(tenant_id, opts \\ []) do
    with {:ok, options} <- options(tenant_id, opts, @defaults) do
      Error.redacting("the import stopped", fn ->
        Source.snapshot(fn source ->
          if options.dry_run,
            do: Target.read(fn -> plan(source, options) end),
            else: Target.write(fn -> import_all(source, options) end)
        end)
      end)
    end
  end

  @doc false
  def options(tenant_id, opts, defaults) do
    options = opts |> Keyword.validate!(defaults) |> Map.new()

    with {:tenant, {:ok, tenant_id}} <- {:tenant, Ecto.UUID.cast(tenant_id)},
         {:infra, {:ok, infra}} <- {:infra, cast_infra(options.infra_network_id)},
         {:gateway, true} <- {:gateway, is_nil(infra) or options.include_platform_gateway} do
      {:ok,
       Map.merge(options, %{
         tenant: tenant_id,
         tenant_id: Ecto.UUID.dump!(tenant_id),
         infra_network_id: infra
       })}
    else
      {:tenant, :error} ->
        {:error, ["the tenant's id is not a UUID"]}

      {:infra, :error} ->
        {:error, ["infra_network_id is not a UUID"]}

      {:gateway, false} ->
        {:error,
         ["infra_network_id needs the platform's gateway: the runners' hosts are its neighbours"]}
    end
  end

  defp cast_infra(nil), do: {:ok, nil}
  defp cast_infra(id), do: Ecto.UUID.cast(id)

  # ── Reading it all ────────────────────────────────────────────────────────

  defp plan(source, options) do
    with {:ok, plan} <- examine(source, options), do: {:ok, report(plan, options)}
  end

  defp examine(source, options) do
    with {:ok, tenant} <- Target.tenant(options.tenant),
         :ok <- Target.fresh(),
         {:ok, opened} <- Rows.open(source, options) do
      {moving, misplaced} = Runners.plan(opened, options.infra_network_id)

      read =
        Enum.reduce(Tables.all(), opened, fn table, rows ->
          {nil, rows} = Rows.reduce(rows, table, nil, fn _rows, nil -> nil end)
          rows
        end)

      case Enum.sort(MapSet.to_list(read.problems)) ++ misplaced do
        [] ->
          notes = notes(tenant, opened) ++ placed(moving)
          {:ok, %{opened: opened, read: read, hosts: moving.hosts, notes: notes}}

        problems ->
          {:error, problems}
      end
    end
  end

  defp notes(tenant, rows) do
    networks = Enum.count(rows.accounts.networks, & &1.tenant_id)

    over =
      if tenant.max_networks && tenant.max_networks <= networks,
        do: [
          "the tenant may have #{tenant.max_networks} networks and this brings #{networks}, so " <>
            "it can make no more until Sixnet.Release.set_max_networks/2"
        ],
        else: []

    unsigned =
      case Tenants.login_origin(tenant.id) do
        {:ok, _origin} -> []
        {:error, _none} -> ["the tenant has no login origin, so its nodes would lose theirs"]
      end

    rows.accounts.notes ++ over ++ unsigned
  end

  # ── Writing it all ────────────────────────────────────────────────────────

  defp import_all(source, options) do
    with {:ok, plan} <- examine(source, options) do
      write_accounts(plan.opened.accounts)

      written =
        Enum.reduce(Tables.all(), plan.opened, fn table, rows ->
          columns = Enum.map(rows.columns[table.name], &elem(&1, 0))
          {:ok, rows} = Rows.reduce(rows, table, :ok, &write_rows(table, columns, &1, &2))
          rows
        end)

      with {:ok, claims, by_hand} <- settle(plan.hosts, options) do
        Target.check_constraints()
        sequences = Target.advance_sequences(source)
        plan = %{plan | read: written, notes: plan.notes ++ ended(by_hand)}
        {:ok, %{report(plan, options) | claims: claims, sequences: sequences}}
      end
    end
  end

  defp write_rows(table, columns, rows, :ok), do: Target.insert(table.name, columns, rows)

  defp write_accounts(accounts) do
    platform = Ecto.UUID.dump!(Network.platform_id())
    {own, networks} = Enum.split_with(accounts.networks, &(&1.id == platform))

    Enum.each(own, &Target.replace_platform/1)
    Target.insert_records("networks", networks)
    Target.insert_records("subjects", accounts.subjects)
    Target.insert_records("memberships", accounts.memberships)
  end

  # The hosts' machines change networks first, so the claims say whose they are
  # now. Their addresses change after, because only a claimed node may have one.
  defp settle([], _options), do: {:ok, Target.claim_nodes(), 0}

  defp settle(hosts, options) do
    network = Repo.get!(Network, options.infra_network_id)
    :ok = Runners.rehome(hosts, network)
    claims = Target.claim_nodes()

    case Runners.replace(hosts, network) do
      {:ok, by_hand} -> {:ok, claims, by_hand}
      {:error, reason} -> {:error, ["a runner's host could not be moved: #{said(reason)}"]}
    end
  end

  defp said(%Ecto.Changeset{errors: errors}), do: inspect(Keyword.keys(errors))
  defp said(reason), do: inspect(reason)

  defp placed(%{places_gateway?: false}), do: []

  defp placed(%{places_gateway?: true}),
    do: ["the infra network has no gateway, so the platform's is placed there for the hosts"]

  defp ended(0), do: []

  defp ended(paths),
    do: ["#{paths} paths to the runners' hosts were given by a decision and ended with the move"]

  defp report(plan, options) do
    accounts = plan.read.accounts

    records =
      for {from, kept} <- [
            {"organizations", accounts.networks},
            {"users", Enum.filter(accounts.subjects, &(&1.kind == "user"))},
            {"machines", Enum.filter(accounts.subjects, &(&1.kind == "machine"))},
            {"computers", Enum.filter(accounts.subjects, &(&1.kind == "computer"))},
            {"agent_runs (in the network)",
             Enum.filter(accounts.subjects, &(&1.kind == "runtime"))},
            {"organization_memberships", accounts.memberships}
          ],
          do: {from, accounts.source_counts[from], length(kept)}

    copied =
      for %{name: name} <- Tables.all(),
          %{read: read, kept: kept} = plan.read.counts[name],
          do: {name, read, kept}

    %{
      dry_run: options.dry_run,
      tables: records ++ copied,
      claims: plan.read.counts["nodes"].kept,
      sequences: %{},
      moved_hosts: plan.hosts,
      notes: plan.notes
    }
  end
end
