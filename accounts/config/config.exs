import Config

config :sixnet_accounts,
  ecto_repos: [SixnetAccounts.Repo],
  generators: [timestamp_type: :utc_datetime_usec, binary_id: true]

config :sixnet_accounts, SixnetAccountsWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: SixnetAccountsWeb.ErrorHTML, json: SixnetAccountsWeb.ErrorJSON],
    layout: false
  ]

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :phoenix, :json_library, Jason

# Never in a log: what signs somebody in or joins a device, and who they are.
config :phoenix, :filter_parameters, [
  "token",
  "email",
  "password",
  "secret",
  "device_code",
  "preauth_key",
  "credential",
  "nonce",
  "code",
  "state",
  "code_verifier",
  "access_token",
  "client_secret",
  "credentialId",
  "authenticatorData",
  "signature",
  "clientDataJSON",
  "attestationObject",
  "userHandle"
]

# Background jobs. `control` delivers commands, one job for each lane;
# `maintenance` is the sweep and the cleaning up; `sign_ins` tells the control
# API of a device's sign-in expiry after a login, two at a time, since each
# holds a database connection while the control API answers.
config :sixnet_accounts, Oban,
  repo: SixnetAccounts.Repo,
  engine: Oban.Engines.Basic,
  queues: [control: 10, maintenance: 1, sign_ins: 2],
  plugins: [
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(10)},
    {Oban.Plugins.Cron,
     crontab: [
       {"* * * * *", SixnetAccounts.Control.SweepWorker},
       {"* * * * *", SixnetAccounts.Cli.DeviceExpiryWorker},
       {"23 * * * *", SixnetAccounts.CleanupWorker}
     ]}
  ]

# The control API. CONTROL_URL and CONTROL_CREDENTIAL are read in runtime.exs.
# One call may take this long, start to finish.
config :sixnet_accounts, SixnetAccounts.Control.Client,
  base_url: nil,
  credential: nil,
  timeout_ms: 15_000

# How long a request waits for its own change to reach the control API before
# the page says that it is still taking effect. `events_consumer` reads the
# control API's events.
config :sixnet_accounts, SixnetAccounts.Control,
  request_wait_ms: 3_000,
  check_at_start: true,
  events_consumer: true

# Address prefixes are few and never given back, so making networks is limited.
config :sixnet_accounts, SixnetAccounts.Orgs.NetworkBudget,
  new_networks_per_day: 500,
  max_networks: 20_000

config :sixnet_accounts, SixnetAccounts.Mailer,
  adapter: Swoosh.Adapters.Logger,
  from: "6net <no-reply@localhost>"

config :swoosh, :api_client, false

# The proxies whose forwarded address is believed, as addresses or ranges.
config :sixnet_accounts, SixnetAccountsWeb.ClientAddress, trusted_proxies: ""

# GitHub OAuth. GITHUB_CLIENT_ID and GITHUB_CLIENT_SECRET are read in runtime.exs.
config :sixnet_accounts, SixnetAccounts.Accounts.GitHub.Client,
  client_id: nil,
  client_secret: nil,
  oauth_url: "https://github.com",
  api_url: "https://api.github.com",
  timeout_ms: 10_000

# WebAuthn passkeys default their origin and RP ID from the endpoint host.
config :sixnet_accounts, SixnetAccounts.Accounts.Passkeys, []

import_config "#{config_env()}.exs"
