defmodule Sixnet.Overlay.NodeGrantEvent do
  @moduledoc """
  Everything that has happened to one node grant, append-only.

  Writes every column of `node_grants` and nothing else — one aggregate, one
  stream (design §3). `granted`, `deactivated`, `reactivated` (the same grant
  back, when a membership that ended returns), `relabeled` (a new name) and
  `tags_set`, and the whole of an organization's view of a node is between them.

  This is where a node's tenancy is sequenced. `node_events` has no
  organization column, because a node belongs to none; this ledger has both an
  `organization_id` and an `org_seq`, so an operator rebuilding one tenant's
  overlay has a stream to walk and `Sixnet.Overlay.NodeEvent.subjects/2` has
  a table to read.

  `payload` is the event's own evidence — the deliberate exception to "no
  `metadata` grab-bags" — and every field the projection reads out of it is
  named by this module's changeset and by
  `Sixnet.Overlay.NodeGrantReducer`.

  ## The deferred foreign key

  `node_grant_events.node_grant_id` references `node_grants(id)` `DEFERRABLE
  INITIALLY DEFERRED`, because the `granted` event is inserted before the row
  its own projection writes. The consequence for a caller: a bad
  `node_grant_id` is not an `{:error, changeset}` out of the append — it is a
  `Postgrex.Error` **raised at COMMIT**, after
  `Sixnet.AfterCommit.transact/2`'s body has already returned
  `{:ok, _}`. `test/sixnet/overlay/node_grant_ledger_test.exs` brings the
  check forward with `SET CONSTRAINTS ALL IMMEDIATE` to prove the constraint is
  real. `node_events.node_id` and `enrollment_events.enrollment_id` are
  deferred for the same reason.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Ledger.Spec
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantReducer

  @kinds ~w(granted deactivated reactivated relabeled tags_set)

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
      subject: {:node_grant_id},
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
      reducer: NodeGrantReducer
    )
  end

  @doc """
  This ledger's key in `Sixnet.Ledger.Registry` — what an operator types.

  Derived it would be `:overlay`, and so would all five of the other overlay
  ledgers; the registry raises rather than pick a winner.
  """
  @spec ledger_key() :: atom()
  def ledger_key, do: :overlay_node_grants

  schema "node_grant_events" do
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

    belongs_to :node_grant, NodeGrant
    belongs_to :organization, Network

    timestamps(updated_at: false)
  end

  @doc false
  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :node_grant_id,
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
    |> validate_required([:node_grant_id, :organization_id, :kind, :seq, :org_seq])
    |> validate_inclusion(:kind, @kinds)
    |> unique_constraint([:node_grant_id, :seq])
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
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), [t()]) :: {:ok, NodeGrant.t()} | {:error, term()}
  def project(repo, node_grant_id, [%__MODULE__{organization_id: org_id} | _rest]) do
    Grants.project(repo, node_grant_id, org_id)
  end
end
