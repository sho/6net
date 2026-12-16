import Config

config :sixnet_accounts, SixnetAccounts.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "sixnet_accounts_dev",
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: 10

config :sixnet_accounts, SixnetAccountsWeb.Endpoint,
  url: [host: "localhost", port: 4010],
  http: [ip: {127, 0, 0, 1}],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base: "rXx6cBzVYH2pIh9kq0Cw3mTn5JtLrE8sAoUg7DfQy1ZvWbNdMeKaPiSjRlGuOxFh",
  watchers: []

# Mail is written to the log, sign-in link and all.
config :sixnet_accounts, SixnetAccounts.Mailer,
  adapter: Swoosh.Adapters.Logger,
  log_full_email: true

config :logger, :default_formatter, format: "[$level] $message\n"

config :phoenix, :stacktrace_depth, 20
config :phoenix, :plug_init_mode, :runtime
