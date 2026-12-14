defmodule Sixnet.Overlay.OrgEgressEvent do
  @moduledoc """
  Everything an organization has decided about its egress, append-only.

  Writes every column of `org_egress` and nothing else — one aggregate, one
  stream (design §3). Two kinds — `allowlist_changed`, `service_selected` — and
  they are independent: changing where traffic leaves says nothing about where
  it may go, and the reducer folds each without touching the other.

  ## The subject is the organization

  The other five overlay ledgers have an aggregate row of their own and a
  tenant beside it. This one's aggregate IS the tenant, so `organization_id` is
  the subject column and the org column at once. `Sixnet.Ledger.Spec`'s
  `owned_keys/1` is a `MapSet` and de-duplicates them, and the two advisory
  locks `append/5` takes collapse onto the same key — advisory transaction
  locks are re-entrant, so the second is free.

  It is also why this table's foreign key is not deferred, unlike the other
  five: the row it references is the organization, which existed long before
  the first event.

  `payload` is the event's own evidence — the deliberate exception to "no
  `metadata` grab-bags". Its shape is **named by the reducer**, not by this
  module: `Sixnet.Overlay.OrgEgressReducer` is the only reader of
  `service_id` and `allowed_hosts`, and the changeset below validates the
  event's own columns rather than what is inside the blob. A new payload field
  is a change to the reducer and to `Sixnet.Overlay.EgressSelection`, and to
  nothing here.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Ledger.Spec
  alias Sixnet.Overlay.EgressSelection
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.OrgEgressReducer

  @kinds ~w(allowlist_changed service_selected)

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
      subject: {:organization_id},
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
      reducer: OrgEgressReducer
    )
  end

  @doc """
  This ledger's key in `Sixnet.Ledger.Registry` — what an operator types.

  Derived it would be `:overlay`, and so would all five of the other overlay
  ledgers; the registry raises rather than pick a winner.
  """
  @spec ledger_key() :: atom()
  def ledger_key, do: :overlay_org_egress

  schema "org_egress_events" do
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

    belongs_to :organization, Network

    timestamps(updated_at: false)
  end

  @doc false
  def changeset(event, attrs) do
    event
    |> cast(attrs, [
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
    |> validate_required([:organization_id, :kind, :seq, :org_seq])
    |> validate_inclusion(:kind, @kinds)
    |> unique_constraint([:organization_id, :seq])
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
  # The spec's projection AND its rebuild: re-derives the organization's egress
  # row from the whole stream, so both contracts are answered by one function.
  #
  # The rows this is handed are ignored outright, where the other five ledgers
  # read the organization off them: here the subject already IS the
  # organization, so there is nothing to look up.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), [t()]) :: {:ok, OrgEgress.t()} | {:error, term()}
  def project(repo, org_id, _events), do: EgressSelection.project(repo, org_id)
end
