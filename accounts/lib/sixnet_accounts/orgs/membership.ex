defmodule SixnetAccounts.Orgs.Membership do
  @moduledoc "A person's place in an organisation. One that ended is kept."

  use SixnetAccounts.Schema

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Orgs.Org

  schema "memberships" do
    belongs_to :org, Org
    belongs_to :account, Account
    field :role, Ecto.Enum, values: [:owner, :member]
    field :ended_at, :utc_datetime_usec

    timestamps()
  end
end
