# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :sixnet,
  ecto_repos: [Sixnet.Repo],
  generators: [timestamp_type: :utc_datetime, binary_id: true]

config :elixir, :time_zone_database, Tz.TimeZoneDatabase

# The head's change stream is served as `text/event-stream`.
config :mime, :types, %{"text/event-stream" => ["event-stream"]}

# Configure the endpoint
config :sixnet, SixnetWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: SixnetWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Sixnet.PubSub,
  live_view: [signing_salt: "DNvNrJFd"]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Never written to a log: a node's credential, which a tenant sends to be
# checked (`POST /api/v1/nodes/:node_id/verify-credential` and
# `verify-released`).
config :phoenix, :filter_parameters, ["password", "credential"]

# Background jobs. Every network job runs on `overlay`; `maintenance` takes
# the one sweep that is not urgent.
config :sixnet, Oban,
  repo: Sixnet.Repo,
  engine: Oban.Engines.Basic,
  queues: [overlay: 5, maintenance: 1],
  plugins: [
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
    # Returns jobs left `executing` by a node that died. No job here runs
    # for minutes, and the probe worker's unique key depends on this.
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(10)},
    {Oban.Plugins.Cron,
     crontab: [
       {"* * * * *", Sixnet.Overlay.ReconcileWorker},
       {"* * * * *", Sixnet.Overlay.LinkSweepWorker},
       {"* * * * *", Sixnet.Overlay.DerpMetricsWorker},
       {"*/10 * * * *", Sixnet.Overlay.NodeUpdate.Reconciler},
       {"*/5 * * * *", Sixnet.Overlay.Gateway.ProbeWorker},
       {"* * * * *", Sixnet.Overlay.EnrollmentSweeper},
       {"* * * * *", Sixnet.Overlay.ReachGrantSweeper},
       {"* * * * *", Sixnet.Overlay.ClaimExpirySweeper},
       {"* * * * *", Sixnet.Overlay.RunnerDoorWorker},
       {"* * * * *", Sixnet.Overlay.GatewayPlacementWorker},
       {"17 4 * * *", Sixnet.Overlay.ReachRefusalSweeper},
       {"7 * * * *", Sixnet.Overlay.Traffic.RollupWorker},
       {"29 4 * * *", Sixnet.Overlay.Traffic.PruneWorker},
       {"41 4 * * *", Sixnet.Idempotency.PruneWorker}
     ]}
  ]

# Which deployment this is. A relay lease names it, so a lease from staging is
# not honoured in production.
config :sixnet, :deploy_destination, "development"

# The network. Hosts and secrets are set per deployment in runtime.exs.
config :sixnet, Sixnet.Overlay,
  wake_runtime: nil,
  platform_hostname: "sixnet.internal",
  overlay_base_domain: "overlay.internal",
  public_records: [],
  derp: [
    host: nil,
    derp_port: 443,
    stun_port: 3478,
    region_id: 900,
    region_code: "sixnet",
    region_name: "6net"
  ],
  reconcile_slack_seconds: 300,
  reconcile_batch: 500,
  probe_batch: 200

# The listener nodes reach over the network itself. Off unless a deployment
# turns it on and says which address to bind.
config :sixnet, :overlay,
  enabled: false,
  port: 24081,
  ip: "127.0.0.1",
  plug: SixnetWeb.OverlayRouter,
  # Each connected node holds one socket open for the whole config poll, so
  # acceptors times connections is the ceiling on connected nodes.
  num_acceptors: 100,
  num_connections: 16_384

config :sixnet, Sixnet.Overlay.Ingress,
  peer_verifier: Sixnet.Overlay.Ingress.InsecureLoopback,
  insecure_loopback: false,
  ingress_secret: nil

config :sixnet, Sixnet.Overlay.Gateway, lease_url: nil

# The runners computers are placed on, and the retired ones, each as the
# text a deployment supplies. Empty here: no runners.
config :sixnet, Sixnet.Overlay.ComputerRunners, runners: "", retired: ""

# Rate limits, each a token bucket per caller.

# Refused control API calls, per address.
config :sixnet, SixnetWeb.ApiRateLimiter, capacity: 30, refill_window_ms: 60_000

# A node withdrawing itself with a credential that failed, per address. One
# with its credential is not counted.
config :sixnet, SixnetWeb.NodeRevokeRateLimiter, capacity: 30, refill_window_ms: 60_000

# The head on `/overlay/head/*`, after its bearer: one bucket for every head on
# the secret. It has to stay above what all the heads on the secret may ask
# together by their own settings, `registry.read_burst` and
# `registry.read_rate`. A refusal is logged
# (SixnetWeb.Plugs.OverlayHeadRateLimit).
config :sixnet, SixnetWeb.OverlayHeadRateLimiter, capacity: 6_000, refill_window_ms: 60_000

# Refused calls to `/overlay/head/*`, per address. Bounds the warnings that are
# written of them.
config :sixnet, SixnetWeb.OverlayHeadRefusalRateLimiter, capacity: 30, refill_window_ms: 60_000

# Refused calls to `/overlay/derp/*`, per address. Bounds the log a stranger
# can write.
config :sixnet, SixnetWeb.OverlayDerpRefusalRateLimiter, capacity: 30, refill_window_ms: 60_000

# Per relay, after its bearer: 500 a second sustained, a minute of burst.
config :sixnet, SixnetWeb.OverlayDerpRateLimiter, capacity: 30_000, refill_window_ms: 60_000

# One refusal report a minute per node, and one that arrives a little early.
config :sixnet, SixnetWeb.OverlayRefusalsRateLimiter, capacity: 2, refill_window_ms: 120_000

# One traffic batch per 900 ms per node, and a resend right behind it.
config :sixnet, SixnetWeb.OverlayTrafficRateLimiter, capacity: 2, refill_window_ms: 1_800

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
