defmodule Sixnet.Ledger.ParityCase do
  @moduledoc """
  Assertions for a ledger's central claim: the projection is disposable.

  A projection row is a cache of its stream. If replaying the stream does not
  reproduce the row, the row is wrong — and a test that says so is the only
  thing keeping that true. Import this into any ledger's test:

      import Sixnet.Ledger.ParityCase

      register_parity!(:tasks)

      assert_parity(Ledger.replay(spec, task.id), Repo.get!(Task, task.id), [:status, :title])
      assert_dense_seq(spec, task.id)
      assert_append_only(TaskEvent, event.id)

  ## Saying which ledger a module covers

  `register_parity!/1` is how a test module claims a registry key. It tags the
  module `:ledger_parity` — so `mix test --only ledger_parity` runs every
  parity suite and nothing else — and records the claim where
  `Sixnet.Architecture.LedgerTest` can read it back, which is what turns
  "every ledger with a reducer has a parity test" from a convention into a
  check. The key must be one `Sixnet.Ledger.Registry` knows; a typo is a
  claim nothing satisfies, so it raises at compile time rather than leaving
  the ledger silently uncovered.
  """

  import ExUnit.Assertions
  import Ecto.Query

  alias Sixnet.Ledger
  alias Sixnet.Ledger.Registry
  alias Sixnet.Ledger.Spec
  alias Sixnet.Repo

  # Test modules are compiled before any of them runs, so every claim is in
  # place by the time the architecture test reads them — within ONE run. A run
  # that loads only some test files sees only those claims, which is why the
  # architecture test treats a missing claim as "not loaded here" and goes to
  # the source before it fails anybody.
  @claims_key {__MODULE__, :parity_claims}

  @doc """
  Declares that this test module is `key`'s parity suite.

  Call it in the module body, under the `use` and the imports.
  """
  defmacro register_parity!(key) do
    quote do
      @moduletag :ledger_parity
      Sixnet.Ledger.ParityCase.__register__(unquote(key), __MODULE__)
    end
  end

  @doc false
  @spec __register__(atom(), module()) :: :ok
  def __register__(key, module) when is_atom(key) and is_atom(module) do
    known = Registry.keys()

    if key not in known do
      raise ArgumentError,
            "#{inspect(module)} registers parity for #{inspect(key)}, which is not a " <>
              "ledger. Registered: #{Enum.map_join(known, ", ", &inspect/1)}."
    end

    :persistent_term.put(@claims_key, Map.put(claims(), key, module))

    :ok
  end

  @doc "Every registry key claimed by a parity module loaded in this run."
  @spec claims() :: %{atom() => module()}
  def claims, do: :persistent_term.get(@claims_key, %{})

  @doc """
  Asserts the replayed state and the stored projection agree on `fields`.

  Compared field by field rather than whole-struct: a projection row carries
  `updated_at` and other bookkeeping the stream has no opinion about.
  """
  @spec assert_parity(map(), map() | struct(), [atom()]) :: map()
  def assert_parity(replayed, projection, fields) when is_list(fields) do
    refute is_nil(replayed), "the stream replayed to nil; there is nothing to compare"

    for field <- fields do
      assert Map.fetch!(replayed, field) == Map.fetch!(projection, field),
             "#{field}: stream says #{inspect(Map.fetch!(replayed, field))}, " <>
               "projection says #{inspect(Map.fetch!(projection, field))}"
    end

    replayed
  end

  @doc "Asserts one subject's `seq` values are dense and 1-based."
  @spec assert_dense_seq(Spec.t(), term()) :: :ok
  def assert_dense_seq(%Spec{} = spec, subject) do
    seqs = spec |> Ledger.stream(subject) |> Enum.map(&Map.fetch!(&1, spec.seq_column))

    # `[] == 1..0//1` holds, so an empty stream would sail through the
    # assertion below and prove nothing. A subject with no events is a test
    # pointed at the wrong subject.
    refute seqs == [], "no events for #{inspect(subject)}: nothing to check density over"

    assert seqs == Enum.to_list(1..length(seqs)//1),
           "seq is not dense for #{inspect(subject)}: #{inspect(seqs)}"

    :ok
  end

  @doc "Asserts the ledger's table refuses UPDATE and DELETE at the database."
  @spec assert_append_only(module(), Ecto.UUID.t()) :: :ok
  def assert_append_only(schema, id) do
    # Two probes in one sandbox transaction are fine: the SQL sandbox runs each
    # statement in a savepoint, so the UPDATE's trigger error rolls back to it
    # and the DELETE still reaches the trigger (verified by probe, 2026-08-23).
    assert_raise Postgrex.Error, ~r/append-only/, fn ->
      Repo.update_all(from(row in schema, where: row.id == ^id),
        set: [inserted_at: DateTime.utc_now()]
      )
    end

    assert_raise Postgrex.Error, ~r/append-only/, fn ->
      Repo.delete_all(from(row in schema, where: row.id == ^id))
    end

    :ok
  end
end
