defmodule Sixnet.Overlay.NetworkPolicyEvent do
  @moduledoc """
  Everything an organization has decided about its JSON access control policy,
  append-only.

  Writes every column of `network_policies` and nothing else — one aggregate,
  one stream. The subject is the organization itself (`organization_id`), as
  in `Sixnet.Overlay.OrgEgressEvent`.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Ledger.Spec
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.NetworkPolicyReducer
  alias Sixnet.Overlay.Policies

  @kinds ~w(policy_set policy_cleared)

  @doc "Every valid event kind."
  def kinds, do: @kinds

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
      rebuild: &__MODULE__.project/3,
      reducer: NetworkPolicyReducer
    )
  end

  @spec ledger_key() :: atom()
  def ledger_key, do: :overlay_network_policies

  schema "network_policy_events" do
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
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), [t()]) ::
          {:ok, NetworkPolicy.t()} | {:error, term()}
  def project(repo, org_id, _events), do: Policies.project(repo, org_id)
end
