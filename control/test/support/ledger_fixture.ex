defmodule Sixnet.LedgerFixture do
  @moduledoc """
  A small aggregate with a ledger, for testing `Sixnet.Ledger` on its own.

  A counter is the sum of the `amount` of its events. The projection writes
  that sum to `test_counters`.
  """

  defmodule Counter do
    @moduledoc false
    use Sixnet.Schema

    schema "test_counters" do
      field :organization_id, Ecto.UUID
      field :total, :integer, default: 0
    end
  end

  defmodule Reducer do
    @moduledoc false
    @behaviour Sixnet.Ledger.Reducer

    @impl true
    def reduce(events), do: Enum.sum_by(events, & &1.amount)
  end

  defmodule Event do
    @moduledoc false
    use Sixnet.Schema

    import Ecto.Changeset
    import Ecto.Query

    alias Sixnet.Ledger.Spec
    alias Sixnet.LedgerFixture.Counter
    alias Sixnet.LedgerFixture.Reducer

    schema "test_counter_events" do
      field :counter_id, Ecto.UUID
      field :organization_id, Ecto.UUID
      field :seq, :integer
      field :org_seq, :integer
      field :kind, :string
      field :amount, :integer, default: 0
      field :actor_kind, :string
      field :actor_subject_id, :string
      field :actor_display, :string
      field :actor_principal, :map
      field :correlation_id, Ecto.UUID
      field :causation_id, Ecto.UUID

      timestamps(updated_at: false)
    end

    def changeset(event, attrs) do
      event
      |> cast(attrs, __schema__(:fields) -- [:id, :inserted_at])
      |> validate_required([:counter_id, :organization_id, :seq, :org_seq, :kind])
      |> validate_inclusion(:kind, ~w(added refused))
    end

    def ledger_key, do: :test_counters

    def ledger_spec do
      Spec.new(
        schema: __MODULE__,
        subject: {:counter_id},
        org_column: :organization_id,
        org_seq: true,
        actor: %{
          kind: :actor_kind,
          subject_id: :actor_subject_id,
          display: :actor_display,
          blob: :actor_principal
        },
        causality: %{correlation_id: :correlation_id, causation_id: :causation_id},
        projection: &__MODULE__.project/3,
        rebuild: &__MODULE__.project/3,
        subjects: &__MODULE__.subjects/2,
        reducer: Reducer
      )
    end

    def subjects(repo, organization_id) do
      repo.all(
        from e in __MODULE__,
          where: e.organization_id == ^organization_id,
          distinct: true,
          select: e.counter_id
      )
    end

    def project(repo, counter_id, appended) do
      if Enum.any?(appended, &(&1.kind == "refused")) do
        {:error, :refused}
      else
        events =
          repo.all(from e in __MODULE__, where: e.counter_id == ^counter_id, order_by: e.seq)

        total = Reducer.reduce(events)
        organization_id = hd(events).organization_id

        repo.insert(
          %Counter{id: counter_id, organization_id: organization_id, total: total},
          on_conflict: [set: [total: total]],
          conflict_target: :id
        )
      end
    end
  end
end
