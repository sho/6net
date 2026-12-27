import Config

# Read when the system starts, in every environment and in a release.

text = fn name, default ->
  case System.get_env(name) do
    nil -> default
    "" -> default
    value -> value
  end
end

int = fn name, default ->
  case text.(name, nil) do
    nil -> default
    value -> String.to_integer(value)
  end
end

required = fn name, hint ->
  text.(name, nil) || raise "#{name} is missing. #{hint}"
end

if text.("PHX_SERVER", "false") in ~w(true 1) do
  config :sixnet_accounts, SixnetAccountsWeb.Endpoint, server: true
end

if config_env() != :test do
  config :sixnet_accounts, SixnetAccountsWeb.Endpoint, http: [port: int.("PORT", 4010)]

  config :sixnet_accounts, SixnetAccounts.Control.Client,
    base_url: text.("CONTROL_URL", "http://localhost:4000"),
    credential: text.("CONTROL_CREDENTIAL", nil)

  config :sixnet_accounts, SixnetAccounts.Orgs.NetworkBudget,
    new_networks_per_day: int.("NEW_NETWORKS_PER_DAY", 500),
    max_networks: int.("MAX_NETWORKS", 20_000)

  config :sixnet_accounts, SixnetAccounts.Cli.DeviceExpiry, days: int.("DEVICE_SIGN_IN_DAYS", 180)

  config :sixnet_accounts, SixnetAccountsWeb.ClientAddress,
    trusted_proxies: text.("TRUSTED_PROXY", "")

  config :sixnet_accounts, SixnetAccounts.Accounts.GitHub.Client,
    client_id: text.("GITHUB_CLIENT_ID", nil),
    client_secret: text.("GITHUB_CLIENT_SECRET", nil)

  config :sixnet_accounts, SixnetAccounts.Accounts.Passkeys,
    rp_id: text.("WEBAUTHN_RP_ID", nil),
    origin: text.("WEBAUTHN_ORIGIN", nil)
end

if config_env() == :prod do
  config :sixnet_accounts, SixnetAccounts.Repo,
    url: required.("DATABASE_URL", "For example: ecto://USER:PASS@HOST/DATABASE"),
    pool_size: int.("POOL_SIZE", 10),
    socket_options: if(text.("ECTO_IPV6", "false") in ~w(true 1), do: [:inet6], else: [])

  config :sixnet_accounts, SixnetAccountsWeb.Endpoint,
    url: [host: required.("PHX_HOST", "For example: login.6net.io"), port: 443, scheme: "https"],
    http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}],
    secret_key_base: required.("SECRET_KEY_BASE", "Make one with: mix phx.gen.secret")

  required.("CONTROL_URL", "The control API's address, such as https://control.6net.io")
  required.("CONTROL_CREDENTIAL", "This service's tenant credential for the control API")

  config :sixnet_accounts, SixnetAccounts.Mailer,
    smtp_url: required.("SMTP_URL", "For example: smtp://USER:PASS@HOST:587"),
    from: required.("MAIL_FROM", "For example: 6net <login@6net.io>")
end
