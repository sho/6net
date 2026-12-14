defmodule Sixnet.Overlay.CAKey do
  @moduledoc """
  The internal CA's root: one certificate and the key that signed it.

  **This is not a ledger and not a projection.** It is key material, like
  `Sixnet.Overlay.EnrollmentMaterial`, and it sits outside every stream and
  every rebuild for the reason design §9 gives: a private key in an append-only
  table is a private key that can be read back out of it forever, so replacing
  one would not be a rotation. The row is the fact. `mix ledger.rebuild` has
  nothing to say about this table and the ledger ratchet should not go looking
  for a `*_events` table behind it.

  One live row, `label: "root"`, guaranteed by a partial unique index on
  `label` where `retired_at IS NULL`. A rotation **will** write a second row
  and stamp `retired_at` on the first — never an update in place, because a
  leaf a node has already pinned goes on verifying against the root that signed
  it — and will append an overlay change with it, so that every node
  re-renders its config document and pins the successor. Will, not does:
  nothing writes `retired_at` yet. Until something does, this installation has
  no way to retire a root or to disown a leaf signed under it, and
  `Sixnet.Overlay.CA` refuses to issue rather than serve a root past its
  `not_after`.

  `certificate_pem` is public by construction: it is exactly what every node's
  config document carries as `gateway.ca_pem`. `encrypted_private_key` is
  Cloak-encrypted at rest, `redact: true`, and excluded from `Inspect`, so
  neither a changeset error, a logged struct nor a crash report can carry it.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  @derive {Inspect, except: [:encrypted_private_key]}

  schema "overlay_ca_keys" do
    field :label, :string
    field :certificate_pem, :string
    field :encrypted_private_key, Sixnet.EncryptedString, redact: true
    field :not_before, :utc_datetime_usec
    field :not_after, :utc_datetime_usec
    field :retired_at, :utc_datetime_usec

    timestamps()
  end

  @doc false
  def changeset(ca_key, attrs) do
    ca_key
    |> cast(attrs, [
      :label,
      :certificate_pem,
      :encrypted_private_key,
      :not_before,
      :not_after,
      :retired_at
    ])
    |> validate_required([
      :label,
      :certificate_pem,
      :encrypted_private_key,
      :not_before,
      :not_after
    ])
    |> unique_constraint(:label, name: :overlay_ca_keys_label_index)
  end
end
