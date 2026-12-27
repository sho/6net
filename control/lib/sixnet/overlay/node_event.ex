defmodule Sixnet.Overlay.NodeEvent do
  @moduledoc """
  Everything that has happened to one node, append-only.

  Writes every column of `nodes`, `node_keys`, `runtime_tokens` and
  `node_claims` — four tables, one aggregate, one stream (design §3).

  **Presence is not a fact.** `last_seen_at`, the current endpoint and the
  direct/relayed state live in the ephemeral `node_presence` row, never here: a
  heartbeat is a measurement, and a ledger that records measurements stops
  being replayable.

  `payload` is the event's own evidence — the deliberate exception to "no
  `metadata` grab-bags" — and every field the projection reads out of it is
  named by this module's changeset and by `Sixnet.Overlay.NodeReducer`.

  ## No org column

  This is the one ledger in the overlay with `org_column: nil` and
  `org_seq: false`. A node is not org-scoped — a laptop holds a grant in every
  organization its owner belongs to — so there is no organization the events
  could be sequenced under. `node_grant_events` is where an organization's view
  of a node is sequenced, and it has both.

  The practical consequence: `mix ledger.rebuild --ledger overlay_nodes --org
  <slug>` needs a `subjects:` function, supplied below, that reaches through
  `node_grants` to find the org's nodes.

  ## The deferred foreign key

  `node_events.node_id` references `nodes(id)` `DEFERRABLE INITIALLY DEFERRED`,
  because the `enrolled` event is inserted before the row its own projection
  writes. The consequence for a caller: a bad `node_id` is not an
  `{:error, changeset}` out of the append — it is a `Postgrex.Error` **raised
  at COMMIT**, after `Sixnet.AfterCommit.transact/2`'s body has
  already returned `{:ok, _}`. Nothing between the insert and the commit can
  see it. `test/sixnet/overlay/node_ledger_test.exs` brings the check
  forward with `SET CONSTRAINTS ALL IMMEDIATE` to prove the constraint is real.
  """

  use Sixnet.Schema

  import Ecto.Changeset
  import Ecto.Query

  alias Sixnet.Ledger.Spec
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeReducer
  alias Sixnet.Overlay.Nodes

  @kinds ~w(enrolled credential_issued token_issued renamed key_rotated
            key_expired updated update_failed revoked claimed claim_ended
            claim_expiry_set claim_lapsed)

  @doc """
  Every valid event kind: master plan §2.6, and the four that say whose the
  node is. `claimed` gives a tenant's person, machine or runtime the node, and
  `claim_ended` takes it back. `revoked` ends every claim with the node.
  `claim_expiry_set` says when a claim lapses and `claim_lapsed` that it has
  (`Sixnet.Overlay.ClaimExpiry`).
  """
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
      subject: {:node_id},
      org_column: nil,
      org_seq: false,
      broadcast: false,
      actor: %{kind: :actor_kind, subject_id: :actor_subject_id, blob: :actor_principal},
      causality: %{correlation_id: :correlation_id, causation_id: :causation_id},
      projection: &__MODULE__.project/3,
      # The same function twice, deliberately: `project/3` re-derives from the
      # whole stream and ignores the rows it is handed, so it answers the
      # rebuild contract as well as the append one.
      rebuild: &__MODULE__.project/3,
      reducer: NodeReducer,
      subjects: &__MODULE__.subjects/2
    )
  end

  @doc """
  This ledger's key in `Sixnet.Ledger.Registry` — what an operator types.

  Derived it would be `:overlay`, and so would all five of the other overlay
  ledgers; the registry raises rather than pick a winner.
  """
  @spec ledger_key() :: atom()
  def ledger_key, do: :overlay_nodes

  @doc """
  The nodes holding a grant in `org_id`, for `Sixnet.Ledger.rebuild_org/3`.

  `node_events` has no organization column, so the default `SELECT DISTINCT`
  over the ledger's own table cannot answer this, and a spec with neither
  raises. `node_grants` is what puts a node in an organization, so that is the
  table this reaches through — including grants that have been deactivated,
  because the events of a node that has left are still that organization's to
  rebuild.

  A live caller as well as a rebuild path: `Sixnet.Logs.causality_coverage/2`
  folds every orgless ledger through it.
  """
  @spec subjects(Ecto.Repo.t(), String.t()) :: [Ecto.UUID.t()]
  def subjects(repo, org_id) do
    repo.all(
      from(grant in NodeGrant,
        where: grant.organization_id == ^org_id,
        distinct: true,
        select: grant.node_id
      )
    )
  end

  schema "node_events" do
    field :kind, :string
    field :seq, :integer
    field :occurred_at, :utc_datetime_usec
    field :payload, :map, default: %{}

    field :actor_principal, :map
    field :actor_kind, :string
    field :actor_subject_id, :string

    field :correlation_id, Ecto.UUID
    field :causation_id, Ecto.UUID

    belongs_to :node, Node

    timestamps(updated_at: false)
  end

  @doc false
  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :node_id,
      :kind,
      :seq,
      :occurred_at,
      :payload,
      :actor_principal,
      :actor_kind,
      :actor_subject_id,
      :correlation_id,
      :causation_id
    ])
    |> validate_required([:node_id, :kind, :seq])
    |> validate_inclusion(:kind, @kinds)
    |> unique_constraint([:node_id, :seq])
    |> put_occurred_at()
  end

  defp put_occurred_at(changeset) do
    case get_field(changeset, :occurred_at) do
      nil -> put_change(changeset, :occurred_at, DateTime.utc_now())
      _occurred_at -> changeset
    end
  end

  @doc false
  # The spec's projection AND its rebuild: re-derives the node, its keys and
  # its tokens from the whole stream, so both contracts are answered by one
  # function. `runtime_tokens` is written from Task 3 onward; until that table
  # exists the token half is a no-op.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), [t()]) :: {:ok, Node.t()} | {:error, term()}
  def project(repo, node_id, _appended) do
    Nodes.project(repo, node_id)
  end
end
