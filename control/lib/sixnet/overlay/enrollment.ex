defmodule Sixnet.Overlay.Enrollment do
  @moduledoc """
  One attempt to put one subject on the overlay — **a record, not a key**
  (design §9).

  It exists before any node: it is what a pre-auth key id resolves to, and it
  is the aggregate under whose lock the "somebody else presented this key"
  decision is made. `preauth_key_id` and `nonce_hash` are each unique, so that
  decision is a lookup rather than a scan, and "two enrollments, one key id" is
  impossible rather than unlikely.

  Exactly one subject — a machine, a user or a case runtime — enforced by the
  `enrollments_exactly_one_subject` CHECK. Nullable foreign keys, never a
  `subject_type` column.

  Every column here is a projection of `Sixnet.Overlay.EnrollmentEvent`.
  Nothing else writes them, and `mix ledger.rebuild --ledger overlay_enrollments`
  rewrites all of them from the stream.

  S2 lands `Sixnet.Overlay.EnrollmentFlow.register/1` and `rotate/1`, the
  head's synchronous registration callbacks; they write `node_key`,
  `machine_key` and `head_node_id` through this ledger and by these names.

  Secret material is **not** here and not in the stream: the runtime token and
  the node credential live encrypted in `Sixnet.Overlay.EnrollmentMaterial`
  for an hour and then nowhere.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node

  @states [:minting, :issued, :registered, :exchanged, :expired, :refused, :compromised]

  @doc "Every state an enrollment can hold — master plan §2.6, exact."
  def states, do: @states

  schema "enrollments" do
    field :nonce_hash, :string
    field :state, Ecto.Enum, values: @states, default: :minting
    field :reason, :string

    # The word a person's client gave for the machine it enrolled from;
    # nil for machine and case enrollments, named from their own rows.
    field :machine_label, :string

    # The computer whose join trade minted this enrollment, set only by
    # `Sixnet.Overlay.EnrollmentFlow.begin_for_computer/3` (T-642 J5): a
    # historical UUID, no foreign key. `Sixnet.Overlay.ComputerNodes`
    # reads it. Nil for every other enrollment.
    field :computer_id, Ecto.UUID

    # For a person's enrollment whose tenant wants the claim it makes to
    # lapse: how many seconds after the claim (`Sixnet.Overlay.ClaimExpiry`).
    # Nil for a claim that never does.
    field :claim_expires_in, :integer

    field :preauth_key_id, :string
    field :preauth_expires_at, :utc_datetime_usec

    # The registration binding the head's synchronous callback supplies.
    field :node_key, :string
    field :machine_key, :string
    field :head_node_id, :string

    belongs_to :organization, Network
    belongs_to :machine, Subject
    belongs_to :user, Subject
    belongs_to :case_runtime, Subject
    belongs_to :node, Node

    timestamps()
  end

  @doc false
  def changeset(enrollment, attrs) do
    enrollment
    |> cast(attrs, [
      :organization_id,
      :machine_id,
      :user_id,
      :case_runtime_id,
      :machine_label,
      :computer_id,
      :claim_expires_in,
      :nonce_hash,
      :state,
      :reason,
      :preauth_key_id,
      :preauth_expires_at,
      :node_id,
      :node_key,
      :machine_key,
      :head_node_id
    ])
    |> validate_required([:organization_id, :nonce_hash, :state])
    |> check_constraint(:claim_expires_in, name: :enrollments_claim_expiry_positive)
    |> unique_constraint(:preauth_key_id)
    |> unique_constraint(:nonce_hash)
    # At most one LIVE enrollment per case runtime — `minting` or `issued`.
    # `Sixnet.Overlay.EnrollmentFlow.create_for_runtime/2` ends the previous
    # one before it mints; this is what makes that true under concurrency
    # rather than usually, and naming it here is what turns the race into an
    # `{:error, changeset}` instead of a raised `Postgrex.Error` out of the
    # middle of a projection.
    |> unique_constraint(:case_runtime_id, name: :enrollments_one_live_per_runtime)
    |> check_constraint(:user_id,
      name: :enrollments_exactly_one_subject,
      message: "an enrollment is for exactly one machine, user or case runtime"
    )
  end
end
