import Config

# TLS ends at the proxy in front of this service. The head, the relay and
# the gateway call it over the private network in plain HTTP, so the app
# itself redirects nothing.

config :logger, level: :info

# Runtime production configuration, including reading
# of environment variables, is done on config/runtime.exs.
