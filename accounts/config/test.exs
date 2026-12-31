import Config

# MIX_TEST_PARTITION gives each partition of a split run its own database.
config :sixnet_accounts, SixnetAccounts.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  port: String.to_integer(System.get_env("PGPORT") || "5432"),
  database: "sixnet_accounts_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

config :sixnet_accounts, SixnetAccountsWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4012],
  secret_key_base: "Jw8nQe2ZrT5yUi7oPa4sDf6gHj9kLz1xCv3bNm0QwErTyUiOpAsDfGhJkLzXcVbN",
  server: false

config :logger, level: :warning

config :phoenix, :plug_init_mode, :runtime
config :phoenix, sort_verified_routes_query_params: true

config :sixnet_accounts, Oban, testing: :manual

# How long an enrolment waits for the person's lanes: ten seconds in use.
config :sixnet_accounts, SixnetAccounts.Cli.Enrolling, settle_ms: 1_000

config :sixnet_accounts, SixnetAccounts.Control,
  request_wait_ms: 3_000,
  check_at_start: false,
  events_consumer: false

# The tenant id inside this credential is SixnetAccounts.ControlStub.tenant_id/0.
config :sixnet_accounts, SixnetAccounts.Control.Client,
  base_url: "http://control.test",
  credential: "sixnet_0193a000-0000-7000-8000-000000000001_test-secret",
  timeout_ms: 15_000,
  plug: {Req.Test, SixnetAccounts.Control.Client}

config :sixnet_accounts, SixnetAccounts.Mailer,
  adapter: Swoosh.Adapters.Test,
  from: "6net <no-reply@6net.test>"

config :sixnet_accounts, SixnetAccounts.Accounts.GitHub.Client,
  client_id: nil,
  client_secret: nil,
  oauth_url: "https://github.test",
  api_url: "https://api.github.test",
  timeout_ms: 5_000,
  plug: {Req.Test, SixnetAccounts.Accounts.GitHub.Client}
