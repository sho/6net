import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :sixnet, Sixnet.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "sixnet_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :sixnet, SixnetWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "9Lx3NUpLsQzC0D5dUXTgue9dBkoWaT4N97y+UkH5zElP9HaQPrjMWrEvootMdXKZ",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# A fixed key for tests only.
config :sixnet, Sixnet.Vault, key: "uJSy9vr2kJCOgTaI8VQPRYCIT+VqwQZXRBtgerZXNAA="

config :sixnet, Oban, testing: :manual

# On for the tests, so every one of them runs where a tenant may define kinds
# of service; a deployment has it off unless `SERVICE_KINDS` says otherwise,
# and `SERVICE_KINDS=false mix test` runs them that way.
config :sixnet, :service_kinds, true

config :sixnet, Sixnet.Overlay.Traffic.Coverage, autoflush: false

config :sixnet, Sixnet.Overlay,
  head_shared_secret: "test-overlay-head-secret",
  derp: [
    host: "derp.test",
    derp_port: 443,
    stun_port: 3478,
    region_id: 900,
    region_code: "sixnet",
    region_name: "6net"
  ],
  derp_signing_key: {"sixnet-test", :binary.copy(<<0x10>>, 32)}

config :sixnet, Sixnet.Overlay.Head,
  base_url: "http://head.test",
  api_key: "hs-key",
  user_id: "1",
  plug: {Req.Test, Sixnet.Overlay.Head.Client}

# One runner, for the tests that place a computer. Nothing runs on its node.
config :sixnet, Sixnet.Overlay.ComputerRunners,
  runners: ~s([{"id": "test-runner", "node_id": "00000000-0000-7000-8000-000000000001"}]),
  retired: ""

config :sixnet, Sixnet.Overlay.DerpMetricsWorker,
  token: "test-derp-operations-token",
  plug: {Req.Test, Sixnet.Overlay.DerpMetricsWorker}

config :sixnet, Sixnet.Overlay.Gateway,
  lease_url: "http://gateway.test",
  plug: {Req.Test, Sixnet.Overlay.Gateway.Lease}

config :sixnet, Sixnet.Overlay.Ingress,
  insecure_loopback: true,
  ingress_secret: "test-overlay-ingress-secret"

config :sixnet, :deploy_destination, "test"

# The node listener: the one test that binds a socket starts it itself on a
# free port, so the application supervisor leaves it off.
config :sixnet, :overlay, enabled: false, port: 0
