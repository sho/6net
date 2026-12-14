defmodule Sixnet.Overlay.EnrollmentEvent do
  @moduledoc """
  Everything that has happened to one enrollment, append-only.

  Writes every column of `enrollments` and nothing else — one aggregate, one
  stream (design §3). The state walk is minting → issued → registered →
  exchanged, with `expired`, `refused` and `compromised` as the three ways it
  ends early; `Sixnet.Overlay.EnrollmentReducer` is where each of them
  means something.

  **Secret material is not here** (design §9). The runtime token and the node
  credential go, encrypted, to `Sixnet.Overlay.EnrollmentMaterial`, which is
  outside every ledger and outside rebuild. `registered` carries the node's
  PUBLIC keys and the head's node id, which is a binding rather than a secret;
  `compromised` carries the key that was presented instead, which is evidence.

  `payload` is the event's own evidence — the deliberate exception to "no
  `metadata` grab-bags" — and every field the projection reads out of it is
  named by this module's changeset and by the reducer.

  ## The deferred foreign key

  `enrollment_events.enrollment_id` references `enrollments(id)` `DEFERRABLE
  INITIALLY DEFERRED`, because the `minting` event is inserted before the row
  its own projection writes. The consequence for a caller: a bad
  `enrollment_id` is not an `{:error, changeset}` out of the append — it is a
  `Postgrex.Error` **raised at COMMIT**, after
  `Sixnet.AfterCommit.transact/2`'s body has already returned
  `{:ok, _}`. `test/sixnet/overlay/enrollment_ledger_test.exs` brings the
  check forward with `SET CONSTRAINTS ALL IMMEDIATE` to prove the constraint is
  real. `node_events.node_id` is deferred for the same reason.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Ledger.Spec
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentReducer
  alias Sixnet.Overlay.Enrollments

  @kinds ~w(minting issued registered exchanged expired refused compromised)

  @doc "Every valid event kind — master plan §2.6, exact."
  def kinds, do: @kinds

  @doc """
  This ledger's `Sixnet.Ledger.Spec`.

  `broadcast: false`: no page subscribes to overlay tables in Phase 1, and an
  unclaimed table falls through `useOrgResourceInvalidation` to a blanket
  reload of every open page in the organization — the cost
  `Sixnet.CloudLoop.LooperEvent`'s moduledoc describes. S9's console claims
  these tables and turns the hints on.
  """
  @spec ledger_spec() :: Spec.t()
  def ledger_spec do
    Spec.new(
      schema: __MODULE__,
      subject: {:enrollment_id},
      org_column: :organization_id,
      org_seq: true,
      broadcast: false,
      actor: %{kind: :actor_kind, subject_id: :actor_subject_id, blob: :actor_principal},
      causality: %{correlation_id: :correlation_id, causation_id: :causation_id},
      projection: &__MODULE__.project/3,
      # The same function twice, deliberately: `project/3` re-derives from the
      # whole stream and ignores the rows it is handed, so it answers the
      # rebuild contract as well as the append one.
      rebuild: &__MODULE__.project/3,
      reducer: EnrollmentReducer
    )
  end

  @doc """
  This ledger's key in `Sixnet.Ledger.Registry` — what an operator types.

  Derived it would be `:overlay`, and so would all five of the other overlay
  ledgers; the registry raises rather than pick a winner.
  """
  @spec ledger_key() :: atom()
  def ledger_key, do: :overlay_enrollments

  schema "enrollment_events" do
    field :kind, :string
    field :seq, :integer
    field :org_seq, :integer
    field :occurred_at, :utc_datetime_usec
    field :payload, :map, default: %{}

    field :actor_principal, :map
    field :actor_kind, :string
    field :actor_subject_id, :string

    field :correlation_id, Ecto.UUID
    field :causation_id, Ecto.UUID

    belongs_to :enrollment, Enrollment
    belongs_to :organization, Network

    timestamps(updated_at: false)
  end

  @doc false
  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :enrollment_id,
      :organization_id,
      :kind,
      :seq,
      :org_seq,
      :occurred_at,
      :payload,
      :actor_principal,
      :actor_kind,
      :actor_subject_id,
      :correlation_id,
      :causation_id
    ])
    |> validate_required([:enrollment_id, :organization_id, :kind, :seq, :org_seq])
    |> validate_inclusion(:kind, @kinds)
    |> unique_constraint([:enrollment_id, :seq])
    |> unique_constraint([:organization_id, :org_seq])
    |> put_occurred_at()
  end

  defp put_occurred_at(changeset) do
    case get_field(changeset, :occurred_at) do
      nil -> put_change(changeset, :occurred_at, DateTime.utc_now())
      _occurred_at -> changeset
    end
  end

  @doc false
  # The spec's projection AND its rebuild: re-derives the enrollment from the
  # whole stream, so both contracts are answered by one function.
  # `enrollment_material` is touched by neither — it is not a projection.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), [t()]) ::
          {:ok, Enrollment.t()} | {:error, term()}
  def project(repo, enrollment_id, _appended) do
    Enrollments.project(repo, enrollment_id)
  end
end
