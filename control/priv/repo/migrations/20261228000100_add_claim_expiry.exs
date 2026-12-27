defmodule Sixnet.Repo.Migrations.AddClaimExpiry do
  @moduledoc """
  A tenant's claim on a person's device may have an expiry
  (`Sixnet.Overlay.ClaimExpiry`).

  `node_claims.expires_at` is when the claim lapses, and null for one that
  never does, which is what every claim made before this has. `lapsed_at` is
  when the sweep recorded that it had. `enrollments.claim_expires_in` is the
  seconds a claim made by that enrolment is given.

  All three are projections of events, and nothing is filled in here: a
  stream written before this folds to null in each.
  """

  use Ecto.Migration

  def change do
    alter table(:node_claims) do
      add :expires_at, :utc_datetime_usec
      add :lapsed_at, :utc_datetime_usec
    end

    # What the sweep reads: live claims with an expiry it has not recorded.
    create index(:node_claims, [:expires_at],
             where: "expires_at IS NOT NULL AND ended_at IS NULL AND lapsed_at IS NULL",
             name: :node_claims_due_index
           )

    alter table(:enrollments) do
      add :claim_expires_in, :integer
    end

    create constraint(:enrollments, :enrollments_claim_expiry_positive,
             check: "claim_expires_in IS NULL OR claim_expires_in > 0"
           )
  end
end
