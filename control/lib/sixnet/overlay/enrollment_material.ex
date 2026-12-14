defmodule Sixnet.Overlay.EnrollmentMaterial do
  @moduledoc """
  The runtime token and the node credential an exchange handed out, encrypted,
  for one hour.

  **This is not a projection.** It is outside every ledger and outside every
  rebuild, because secret material never enters an append-only stream
  (design §9): a ledger is kept forever and read by operators, and a secret
  that can be replayed out of one has not really been rotated. The row exists
  only so a lost exchange response can be retried, and it is swept at
  `expires_at` by `Sixnet.Overlay.Enrollments.sweep_material/1`.

  The consequence is stated and accepted: `mix ledger.rebuild --ledger
  overlay_enrollments` leaves this table exactly as it found it, so a rebuilt
  enrollment whose material has been swept answers an exchange retry with
  "refused, re-enroll" rather than with a token nobody can revoke.

  `ciphertext` is a `Sixnet.Encrypted.Map` — Cloak AES-256-GCM over the
  whole `%{"runtime_token" => …, "node_credential" => …}` map, so neither
  secret is a column anything can select in isolation.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Enrollment

  @derive {Inspect, except: [:ciphertext]}

  schema "enrollment_material" do
    field :ciphertext, Sixnet.Encrypted.Map, redact: true
    field :expires_at, :utc_datetime_usec

    belongs_to :enrollment, Enrollment

    timestamps()
  end

  @doc false
  def changeset(material, attrs) do
    material
    |> cast(attrs, [:enrollment_id, :ciphertext, :expires_at])
    |> validate_required([:enrollment_id, :ciphertext, :expires_at])
    |> unique_constraint(:enrollment_id)
  end
end
