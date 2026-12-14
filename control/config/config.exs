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
       {"* * * * *", Sixnet.Overlay.DerpMetricsWorker},
       {"*/10 * * * *", Sixnet.Overlay.NodeUpdate.Reconciler},
       {"*/5 * * * *", Sixnet.Overlay.Gateway.ProbeWorker},
       {"* * * * *", Sixnet.Overlay.EnrollmentSweeper},
       {"* * * * *", Sixnet.Overlay.ReachGrantSweeper},
       {"* * * * *", Sixnet.Overlay.RunnerDoorWorker},
       {"17 4 * * *", Sixnet.Overlay.ReachRefusalSweeper},
       {"7 * * * *", Sixnet.Overlay.Traffic.RollupWorker},
       {"29 4 * * *", Sixnet.Overlay.Traffic.PruneWorker}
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
  num_acceptors: 100,
  num_connections: 16_384

config :sixnet, Sixnet.Overlay.Ingress,
  peer_verifier: Sixnet.Overlay.Ingress.InsecureLoopback,
  insecure_loopback: false,
  ingress_secret: nil

config :sixnet, Sixnet.Overlay.Gateway, lease_url: nil

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
