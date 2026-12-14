defmodule Sixnet.Overlay.NodeServiceEvent do
  @moduledoc """
  Everything that has happened to one declared service, append-only.

  Writes every column of `node_services` and nothing else — one aggregate, one
  stream (design §3). Three kinds — `declared`, `approved`, `removed` — and the
  whole of what an organization knows about a listener is between them.

  `payload` is the event's own evidence — the deliberate exception to "no
  `metadata` grab-bags". Its shape is **named by the reducer**, not by this
  module: `Sixnet.Overlay.NodeServiceReducer` is the only reader of
  `node_id`, `organization_id`, `kind`, `port`, `destination` and `reason`, and
  the changeset below validates the event's own columns rather than what is
  inside the blob. A new payload field is a change to the reducer and to
  `Sixnet.Overlay.Services`, and to nothing here.

  ## The deferred foreign key

  `node_service_events.node_service_id` references `node_services(id)`
  `DEFERRABLE INITIALLY DEFERRED`, because the `declared` event is inserted
  before the row its own projection writes. The consequence for a caller: a bad
  `node_service_id` is not an `{:error, changeset}` out of the append — it is a
  `Postgrex.Error` **raised at COMMIT**, after
  `Sixnet.AfterCommit.transact/2`'s body has already returned
  `{:ok, _}`. `test/sixnet/overlay/node_service_ledger_test.exs` brings the
  check forward with `SET CONSTRAINTS ALL IMMEDIATE` to prove the constraint is
  real. `node_grant_events.node_grant_id`, `node_events.node_id` and
  `enrollment_events.enrollment_id` are deferred for the same reason.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Ledger.Spec
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceReducer
  alias Sixnet.Overlay.Services

  @kinds ~w(declared approved removed)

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
      subject: {:node_service_id},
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
      reducer: NodeServiceReducer
    )
  end

  @doc """
  This ledger's key in `Sixnet.Ledger.Registry` — what an operator types.

  Derived it would be `:overlay`, and so would all five of the other overlay
  ledgers; the registry raises rather than pick a winner.
  """
  @spec ledger_key() :: atom()
  def ledger_key, do: :overlay_node_services

  schema "node_service_events" do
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

    belongs_to :node_service, NodeService
    belongs_to :organization, Network

    timestamps(updated_at: false)
  end

  @doc false
  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :node_service_id,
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
    |> validate_required([:node_service_id, :organization_id, :kind, :seq, :org_seq])
    |> validate_inclusion(:kind, @kinds)
    |> unique_constraint([:node_service_id, :seq])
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
  # The spec's projection AND its rebuild: re-derives the service from the whole
  # stream, so both contracts are answered by one function.
  #
  # The rows are read for one thing only — the organization, which the fold
  # narrows its stream by. Both contracts guarantee at least one: an append has
  # the events it just wrote, and `Sixnet.Ledger.rebuild/3` refuses an empty
  # stream before it calls this. A third caller with nothing to hand over is a
  # bug, and matches nothing here on purpose.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), [t()]) :: {:ok, NodeService.t()} | {:error, term()}
  def project(repo, node_service_id, [%__MODULE__{organization_id: org_id} | _rest]) do
    Services.project(repo, node_service_id, org_id)
  end
end
