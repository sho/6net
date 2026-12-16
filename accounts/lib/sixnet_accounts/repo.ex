defmodule SixnetAccounts.Repo do
  use Ecto.Repo,
    otp_app: :sixnet_accounts,
    adapter: Ecto.Adapters.Postgres
end
