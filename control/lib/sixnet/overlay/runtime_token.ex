defmodule Sixnet.Overlay.RuntimeToken do
  @moduledoc """
  One runtime token — **identity only** (design §9).

  `jti`, the node it was issued to, the enrollment that produced it and the
  case runtime it names. No scope, no repositories, no database grants, no
  budget and no model defaults: every one of those is resolved server-side on
  each call, so a token cannot go stale because it carries nothing that can.

  ## The acceptance rule

  S3's ingress enforces it, and it is written here because this is the row it
  reads: a token is accepted only when `runtime_tokens.node_id` equals the node
  the overlay ingress resolved from the **attributed address**, and
  `revoked_at IS NULL`. Off-net there is no attributed address, so the token is
  inert — a leaked `jti` on its own buys nothing.

  Every column here is a projection of `Sixnet.Overlay.NodeEvent`:
  `token_issued` opens the row and `revoked` closes every token the node holds,
  because revocation is per node. Nothing else writes them, and
  `mix ledger.rebuild --ledger overlay_nodes` rewrites all of them from the
  stream.

  `enrollment_id` and `case_runtime_id` nilify when their row goes, but the
  STREAM still names it — so a rebuild describes a row the database will
  refuse. Both carry a `foreign_key_constraint`, which is what turns that
  refusal into the `{:error, changeset}` a projection's contract promises
  rather than a `Postgrex.Error` raised out of the middle of one.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Node
  alias Sixnet.Subjects.Subject

  schema "runtime_tokens" do
    field :jti, :string
    field :issued_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    belongs_to :node, Node
    belongs_to :enrollment, Enrollment
    belongs_to :case_runtime, Subject

    timestamps()
  end

  @doc false
  def changeset(runtime_token, attrs) do
    runtime_token
    |> cast(attrs, [:node_id, :enrollment_id, :case_runtime_id, :jti, :issued_at, :revoked_at])
    |> validate_required([:node_id, :jti, :issued_at])
    |> unique_constraint(:jti)
    |> foreign_key_constraint(:enrollment_id)
    |> foreign_key_constraint(:case_runtime_id)
  end
end
