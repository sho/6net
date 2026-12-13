defmodule Sixnet.Ledger.Registry do
  @moduledoc """
  Every ledger in this application, found by asking the code rather than by
  guessing at table names.

  A module that exports `ledger_spec/0` owns a ledger. That is the whole
  membership rule: `all/0` scans the application's modules for it, so a new
  ledger is registered by the same line that declares it and cannot be
  forgotten. `mix ledger.rebuild`, the architecture test that probes every
  ledger's append-only trigger, and any operational report over ledgers read
  this list.

  ## Keys

  Each ledger has a short atom key — what an operator types. An owner may
  name its own with `ledger_key/0`; otherwise the key is the first namespace
  segment below `Sixnet`, underscored: `Sixnet.Billing.Event` would be
  `:billing`. The network ledgers each name their own, because all of them
  would otherwise derive `:overlay`.

  Two owners deriving the same key would make one of them unreachable, so
  `all/0` raises instead of picking a winner.

  ## Facades

  A context module that re-exports its ledger — `defdelegate ledger_spec(),
  to: Log` — exports `ledger_spec/0` too, and it is the same ledger, not a
  second one. Where several modules answer with a spec for the SAME table, the
  most specific module wins — `Sixnet.Billing.Log` over `Sixnet.Billing` —
  because the delegate goes down the namespace and the
  module that defines the spec is the one that owns it. Two unrelated modules
  claiming one table is an error, not a facade.
  """

  alias Sixnet.Ledger.Spec

  @type entry :: {atom(), module(), Spec.t()}

  @doc """
  Every registered ledger as `{key, owner_module, spec}`, sorted by key.

  Building the specs is the point — a spec that raises is a ledger that is
  broken now rather than the next time something appends to it.
  """
  @spec all() :: [entry()]
  def all do
    entries =
      owners()
      |> Enum.map(fn owner -> {owner, owner.ledger_spec()} end)
      |> resolve_facades()
      |> Enum.map(fn {owner, spec} -> {key(owner), owner, spec} end)
      |> Enum.sort_by(fn {key, _owner, _spec} -> key end)

    check_unique!(entries)

    entries
  end

  @doc "One registered ledger by key."
  @spec fetch(atom()) :: {:ok, entry()} | :error
  def fetch(key) when is_atom(key) do
    case Enum.find(all(), fn {entry_key, _owner, _spec} -> entry_key == key end) do
      nil -> :error
      entry -> {:ok, entry}
    end
  end

  @doc "Every registered ledger's key, sorted — for an operator's error message."
  @spec keys() :: [atom()]
  def keys, do: Enum.map(all(), fn {key, _owner, _spec} -> key end)

  # `:application.get_key/2` lists what the app declares, loaded or not; a
  # module never touched in this VM answers `function_exported?/3` with false
  # until it is loaded, which is how a lazily-loaded ledger would go missing
  # from a list whose whole job is to be complete.
  # The scan asks the code server about every module in the app — once. The
  # result is a property of the compiled release, so it lives in
  # `:persistent_term` after the first call; under a wide async test wave the
  # unmemoized scan queued behind every other one and timed out.
  @owners_key {__MODULE__, :owners}

  defp owners do
    case :persistent_term.get(@owners_key, :unset) do
      :unset ->
        found = scan_owners()
        :persistent_term.put(@owners_key, found)
        found

      found ->
        found
    end
  end

  defp scan_owners do
    {:ok, modules} = :application.get_key(:sixnet, :modules)

    Enum.filter(modules, fn module ->
      Code.ensure_loaded?(module) and function_exported?(module, :ledger_spec, 0)
    end)
  end

  defp resolve_facades(pairs) do
    pairs
    |> Enum.group_by(fn {_owner, spec} -> Spec.table(spec) end)
    |> Enum.map(fn {table, group} -> pick_owner!(table, group) end)
  end

  defp pick_owner!(_table, [single]), do: single

  defp pick_owner!(table, group) do
    owners = Enum.map(group, fn {owner, _spec} -> owner end)

    case Enum.reject(group, fn {owner, _spec} -> Enum.any?(owners, &below?(&1, owner)) end) do
      [owner] ->
        owner

      _ambiguous ->
        raise ArgumentError,
              "Sixnet.Ledger.Registry: #{table} is claimed by " <>
                "#{Enum.map_join(owners, ", ", &inspect/1)}, none of which is a facade " <>
                "for another. One table is one ledger with one owner."
    end
  end

  defp below?(candidate, owner) do
    candidate != owner and List.starts_with?(Module.split(candidate), Module.split(owner))
  end

  defp key(owner) do
    if function_exported?(owner, :ledger_key, 0) do
      owner.ledger_key()
    else
      derive_key(owner)
    end
  end

  defp derive_key(owner) do
    case Module.split(owner) do
      ["Sixnet", segment | _rest] -> segment |> Macro.underscore() |> String.to_atom()
      segments -> segments |> List.last() |> Macro.underscore() |> String.to_atom()
    end
  end

  defp check_unique!(entries) do
    duplicates =
      entries
      |> Enum.group_by(fn {key, _owner, _spec} -> key end)
      |> Enum.filter(fn {_key, group} -> length(group) > 1 end)

    for {key, group} <- duplicates do
      owners = Enum.map_join(group, ", ", fn {_key, owner, _spec} -> inspect(owner) end)

      raise ArgumentError,
            "Sixnet.Ledger.Registry: #{inspect(key)} is claimed by #{owners}. " <>
              "Two ledgers cannot share a key — one of them would be unreachable by " <>
              "name. Give one of them a `ledger_key/0`."
    end

    :ok
  end
end
