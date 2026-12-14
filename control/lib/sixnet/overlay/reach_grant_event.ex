defmodule Sixnet.Overlay.ReachGrantEvent do
  @moduledoc """
  Everything that has happened to one reach grant, append-only.

  Writes every column of `reach_grants` and nothing else — one aggregate, one
  stream (design §3). Three kinds — `granted`, `revoked`, `expired` — and the
  whole life of a rendered path is between them.

  This is the ledger an operator reads when a path is not where they expected
  it. `causation_id` is what makes that answerable: a grant is created by a
  product DECISION, and the event that decision appended is the causation of
  the `granted` here.

  `payload` is the event's own evidence — the deliberate exception to "no
  `metadata` grab-bags". Its shape is **named by the reducer**, not by this
  module: `Sixnet.Overlay.ReachGrantReducer` is the only reader of
  `grantee_node_id`, `service_id`, `organization_id`, `basis`, `basis_ref`,
  `expires_at` and `reason`, and the changeset below validates the event's own
  columns rather than what is inside the blob. A new payload field is a change
  to the reducer and to `Sixnet.Overlay.ReachGrants`, and to nothing here.

  ## The deferred foreign key

  `reach_grant_events.reach_grant_id` references `reach_grants(id)` `DEFERRABLE
  INITIALLY DEFERRED`, because the `granted` event is inserted before the row
  its own projection writes. The consequence for a caller: a bad
  `reach_grant_id` is not an `{:error, changeset}` out of the append — it is a
  `Postgrex.Error` **raised at COMMIT**, after
  `Sixnet.AfterCommit.transact/2`'s body has already returned
  `{:ok, _}`. `test/sixnet/overlay/reach_grant_ledger_test.exs` brings the
  check forward with `SET CONSTRAINTS ALL IMMEDIATE` to prove the constraint is
  real. `node_service_events.node_service_id` and
  `node_grant_events.node_grant_id` are deferred for the same reason.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Ledger.Spec
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantReducer
  alias Sixnet.Overlay.ReachGrants

  @kinds ~w(granted revoked expired)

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
      subject: {:reach_grant_id},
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
      reducer: ReachGrantReducer
    )
  end

  @doc """
  This ledger's key in `Sixnet.Ledger.Registry` — what an operator types.

  Derived it would be `:overlay`, and so would all five of the other overlay
  ledgers; the registry raises rather than pick a winner.
  """
  @spec ledger_key() :: atom()
  def ledger_key, do: :overlay_reach_grants

  schema "reach_grant_events" do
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

    belongs_to :reach_grant, ReachGrant
    belongs_to :organization, Network

    timestamps(updated_at: false)
  end

  @doc false
  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :reach_grant_id,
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
    |> validate_required([:reach_grant_id, :organization_id, :kind, :seq, :org_seq])
    |> validate_inclusion(:kind, @kinds)
    |> unique_constraint([:reach_grant_id, :seq])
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
  # The spec's projection AND its rebuild: re-derives the grant from the whole
  # stream, so both contracts are answered by one function.
  #
  # The rows are read for one thing only — the organization, which the fold
  # narrows its stream by. Both contracts guarantee at least one: an append has
  # the events it just wrote, and `Sixnet.Ledger.rebuild/3` refuses an empty
  # stream before it calls this. A third caller with nothing to hand over is a
  # bug, and matches nothing here on purpose.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), [t()]) :: {:ok, ReachGrant.t()} | {:error, term()}
  def project(repo, reach_grant_id, [%__MODULE__{organization_id: org_id} | _rest]) do
    ReachGrants.project(repo, reach_grant_id, org_id)
  end
end
