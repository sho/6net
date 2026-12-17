import Config

# TLS ends at the proxy in front of this service, so the app itself redirects
# nothing.

config :logger, level: :info

config :sixnet_accounts, SixnetAccounts.Mailer, adapter: Swoosh.Adapters.SMTP

# Runtime configuration, including reading of environment variables, is done
# in config/runtime.exs.
