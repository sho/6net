defmodule Sixnet.Overlay.CAKey do
  @moduledoc """
  One root of the internal CA: a certificate and, while the root is live, the
  key that signed it.

  **This is not a ledger and not a projection.** It is key material, like
  `Sixnet.Overlay.EnrollmentMaterial`, and it sits outside every stream and
  every rebuild for the reason design §9 gives: a private key in an append-only
  table is a private key that can be read back out of it forever, so replacing
  one would not be a rotation. The row is the fact. `mix ledger.rebuild` has
  nothing to say about this table and the ledger ratchet should not go looking
  for a `*_events` table behind it. What happened to a root, and when, is on
  its own row: `inserted_at`, `activated_at`, `last_issued_at`, `retired_at`.

  ## The states a root moves through

    * `staged` — nodes are told to trust it and nothing is signed with it yet.
    * `issuing` — the gateway's certificates are signed with it. Exactly one
      row, guaranteed by a partial unique index on `label` where the state is
      `issuing`.
    * `superseded` — it issued, another root does now, and nodes still trust
      it. It still has its key, so issuance can be moved back to it.
    * `retired` — no node is told to trust it. `retired_at` is stamped and
      **the key is erased**: a root that some node offline since before the
      retirement still trusts must not be a root anything can sign with.

  Never an update of a certificate in place: a leaf a node has verified goes
  on verifying against the root that signed it. `Sixnet.Overlay.CA` is the
  only writer, and `Sixnet.Overlay.CARotation` is what an operator runs.

  Every row is labelled `root`. At most two are live — not `retired` — at
  once, which `Sixnet.Overlay.CA` holds under its lock.

  `certificate_pem` is public by construction: it is part of what every node's
  config document carries as `gateway.ca_pem`. `encrypted_private_key` is
  Cloak-encrypted at rest, `redact: true`, and excluded from `Inspect`, so
  neither a changeset error, a logged struct nor a crash report can carry it.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  @derive {Inspect, except: [:encrypted_private_key]}

  @states [:staged, :issuing, :superseded, :retired]

  schema "overlay_ca_keys" do
    field :label, :string
    field :state, Ecto.Enum, values: @states
    field :certificate_pem, :string
    field :encrypted_private_key, Sixnet.EncryptedString, redact: true
    field :not_before, :utc_datetime_usec
    field :not_after, :utc_datetime_usec
    field :activated_at, :utc_datetime_usec
    field :last_issued_at, :utc_datetime_usec
    field :retired_at, :utc_datetime_usec

    timestamps()
  end

  @doc false
  def changeset(ca_key, attrs) do
    ca_key
    |> cast(attrs, [
      :label,
      :state,
      :certificate_pem,
      :encrypted_private_key,
      :not_before,
      :not_after,
      :activated_at,
      :retired_at
    ])
    |> validate_required([
      :label,
      :state,
      :certificate_pem,
      :not_before,
      :not_after
    ])
    |> unique_constraint(:label, name: :overlay_ca_keys_label_index)
  end
end
