defmodule SixnetAccounts.Accounts.Passkey do
  @moduledoc """
  One WebAuthn discoverable credential belonging to one account.

  `public_key` holds the credential's CBOR-encoded COSE public key.
  `counter_failure_ats` tracks sign-count regressions within the last 24 hours;
  a third refusal in 24 hours sets `suspended_at`.
  """

  use SixnetAccounts.Schema

  alias SixnetAccounts.Accounts.Account

  schema "passkeys" do
    belongs_to :account, Account
    field :credential_id, :binary
    field :public_key, :binary
    field :sign_count, :integer, default: 0
    field :name, :string
    field :counter_failures, :integer, default: 0
    field :counter_failure_ats, {:array, :utc_datetime_usec}, default: []
    field :suspended_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec

    timestamps()
  end
end
