defmodule Sixnet.Repo do
  use Ecto.Repo,
    otp_app: :sixnet,
    adapter: Ecto.Adapters.Postgres
end
