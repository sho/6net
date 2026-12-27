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

  # Where people reach this service. Every link it writes begins with it: in a
  # mail, in what `6net login` prints, and on the way back from GitHub. It is
  # BASE_URL, or https://PHX_HOST. One that no browser could open stops the
  # start.
  url =
    case text.("BASE_URL", nil) do
      nil ->
        [
          scheme: "https",
          host: required.("PHX_HOST", "For example: login.6net.io. Or set BASE_URL"),
          port: 443
        ]

      base_url ->
        loopback? = fn host ->
          host in ["localhost", "127.0.0.1", "::1"] or String.ends_with?(host, ".localhost")
        end

        with {:ok, %URI{host: host, userinfo: nil, query: nil, fragment: nil} = uri}
             when is_binary(host) and host != "" <- URI.new(String.trim(base_url)),
             true <- uri.path in [nil, "", "/"],
             true <- uri.scheme == "https" or (uri.scheme == "http" and loopback?.(host)) do
          [scheme: uri.scheme, host: host, port: uri.port]
        else
          _invalid ->
            raise "BASE_URL must be an https address, or http on a loopback host, " <>
                    "with no credentials, path, query or fragment"
        end
    end

  # The address it listens on. Every interface, IPv4 and IPv6, unless said.
  ip =
    case text.("BIND_IP", nil) do
      nil ->
        {0, 0, 0, 0, 0, 0, 0, 0}

      address ->
        case address |> String.trim() |> String.to_charlist() |> :inet.parse_address() do
          {:ok, ip} -> ip
          {:error, _reason} -> raise "BIND_IP must be an address, such as 127.0.0.1 or ::"
        end
    end

  config :sixnet_accounts, SixnetAccountsWeb.Endpoint,
    url: url,
    http: [ip: ip],
    secret_key_base: required.("SECRET_KEY_BASE", "Make one with: mix phx.gen.secret")

  required.("CONTROL_URL", "The control API's address, such as https://control.6net.io")
  required.("CONTROL_CREDENTIAL", "This service's tenant credential for the control API")

  config :sixnet_accounts, SixnetAccounts.Mailer,
    smtp_url: required.("SMTP_URL", "For example: smtp://USER:PASS@HOST:587"),
    from: required.("MAIL_FROM", "For example: 6net <login@6net.io>")
end
