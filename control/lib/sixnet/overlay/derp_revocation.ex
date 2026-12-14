defmodule Sixnet.Overlay.DerpRevocation do
  @moduledoc """
  One closed node key, as the DERP relay is told about it.

  A projection of `node_events`: a row per `node_keys` interval that has
  closed, written by `Sixnet.Overlay.DerpRevocations.project/3` in the
  transaction of the event that closed it (`revoked`, `key_rotated` or
  `key_expired`). `mix ledger.rebuild --ledger overlay_nodes` refills it.

  `seq` is the revocation feed's cursor. It comes from the column's own
  sequence, taken under the `overlay:derp_revocations` advisory lock, and the
  row commits before that lock is released, so a reader walking `seq` never
  passes a row still in flight. The sequence is never reset: a rebuilt row
  takes a higher number than the one it replaces.

  `node_id` is historical and carries no foreign key, like every id a fact or
  projection names. `policy_revision` is the interval's `active_until` in
  microseconds: never earlier than the `active_from` every lease for the key
  was signed with, so this revocation covers each of them. A key has one
  interval ever (`node_keys`' unique index on `node_key`), so it has one row
  here ever.

  Stored unsigned. `Sixnet.Overlay.DerpContract` signs a row when it is
  served, and no key material reaches the database.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  @reasons ~w(node_revoked key_rotated key_expired)

  @doc "Every reason a revocation carries."
  def reasons, do: @reasons

  @primary_key {:seq, :id, autogenerate: true}

  schema "derp_revocations" do
    field :node_key, :string
    field :node_id, Ecto.UUID
    field :policy_revision, :integer
    field :revoked_at, :utc_datetime_usec
    field :reason, :string

    timestamps(updated_at: false)
  end

  @fields [:node_key, :node_id, :policy_revision, :revoked_at, :reason]

  @doc false
  def changeset(revocation, attrs) do
    revocation
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> validate_inclusion(:reason, @reasons)
    |> unique_constraint(:node_key)
  end
end
