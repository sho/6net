import Config

# Read when the system starts, in every environment and in a release. The
# names of the network's settings are the ones its first deployment already
# uses, so a move brings its environment across unchanged.

get = fn name -> System.get_env(name) end

text = fn name, default ->
  case get.(name) do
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

bool = fn name, default ->
  case text.(name, nil) do
    nil -> default
    value -> value in ~w(true 1)
  end
end

# For a setting that is trimmed. One that is blank counts as unset.
trimmed = fn name ->
  case name |> text.("") |> String.trim() do
    "" -> nil
    value -> value
  end
end

if bool.("PHX_SERVER", false) do
  config :sixnet, SixnetWeb.Endpoint, server: true
end

config :sixnet, SixnetWeb.Endpoint, http: [port: int.("PORT", 4000)]

# The network's own names: the base domain nodes resolve under, and public
# records mirrored inside it as `name=address,name=address`. White space around
# a name or an address is none of it: these go to nodes and into a certificate
# as they are set here.
config :sixnet, Sixnet.Overlay,
  overlay_base_domain: trimmed.("OVERLAY_BASE_DOMAIN") || "overlay.internal",
  # The platform's one name: a DNS record in every World, with the gateway's
  # address, and a name in the gateway's certificate. A node dials the address,
  # and verifies that.
  platform_hostname: trimmed.("OVERLAY_PLATFORM_HOSTNAME") || "sixnet.internal",
  public_records:
    "OVERLAY_PUBLIC_RECORDS"
    |> text.("")
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn pair ->
      case pair |> String.split("=") |> Enum.map(&String.trim/1) do
        [name, address] ->
          {name, address}

        _other ->
          raise "OVERLAY_PUBLIC_RECORDS must be name=address,name=address, not #{inspect(pair)}"
      end
    end),
  reconcile_slack_seconds: int.("OVERLAY_RECONCILE_SLACK_SECONDS", 300),
  reconcile_batch: int.("OVERLAY_RECONCILE_BATCH", 500)

if insecure = bool.("OVERLAY_GATEWAY_INSECURE", nil) do
  config :sixnet, Sixnet.Overlay.Ingress, insecure_loopback: insecure
end

# The secret the gateway signs the peer header with. A second, previous
# secret is accepted while it is being rotated.
if ingress_secret = text.("OVERLAY_INGRESS_SECRET", nil) do
  previous = text.("OVERLAY_INGRESS_SECRET_PREVIOUS", nil)

  config :sixnet, Sixnet.Overlay.Ingress,
    ingress_secret: Enum.reject([ingress_secret, previous], &is_nil/1)
end

if lease_url = text.("OVERLAY_GATEWAY_LEASE_URL", nil) do
  config :sixnet, Sixnet.Overlay.Gateway, lease_url: lease_url
end

# The relay nodes are told to use. Unset values keep the defaults.
derp =
  Enum.reject(
    [
      host: text.("OVERLAY_DERP_HOST", nil),
      derp_port: int.("OVERLAY_DERP_PORT", nil),
      stun_port: int.("OVERLAY_DERP_STUN_PORT", nil),
      region_id: int.("OVERLAY_DERP_REGION_ID", nil),
      region_code: text.("OVERLAY_DERP_REGION_CODE", nil),
      region_name: text.("OVERLAY_DERP_REGION_NAME", nil)
    ],
    fn {_key, value} -> is_nil(value) end
  )

if derp != [] do
  defaults = Application.get_env(:sixnet, Sixnet.Overlay, [])[:derp] || []
  config :sixnet, Sixnet.Overlay, derp: Keyword.merge(defaults, derp)
end

# Several relay regions, as a JSON list, in place of the six settings above.
# `Sixnet.Overlay.DerpRegions` reads it and says what it refuses.
if derp_regions = text.("OVERLAY_DERP_REGIONS", nil) do
  if derp != [] do
    raise "OVERLAY_DERP_REGIONS replaces OVERLAY_DERP_HOST, _DERP_PORT, _STUN_PORT, " <>
            "_REGION_ID, _REGION_CODE and _REGION_NAME: unset those"
  end

  config :sixnet, Sixnet.Overlay, derp_regions: derp_regions
end

# Which region each relay instance serves: `<instance id>=<region id>;...`.
if derp_relay_regions = text.("OVERLAY_DERP_RELAY_REGIONS", nil) do
  config :sixnet, Sixnet.Overlay, derp_relay_regions: derp_relay_regions
end

# One bearer per relay instance: `<instance id>=<secret>;<instance id>=<secret>`.
derp_secret_pairs =
  "OVERLAY_DERP_SECRET"
  |> text.("")
  |> String.split(";", trim: true)
  |> Enum.map(fn pair ->
    case String.split(pair, "=", parts: 2) do
      [instance, secret] when instance != "" and secret != "" ->
        {instance, secret}

      _malformed ->
        raise "OVERLAY_DERP_SECRET must be <instance id>=<secret> pairs separated by ';'"
    end
  end)

# A relay named twice would keep one of its two secrets, and which is not
# said. `Sixnet.Overlay.DerpRegions` refuses two relays with one secret.
for {instance, count} <- Enum.frequencies_by(derp_secret_pairs, &elem(&1, 0)), count > 1 do
  raise "OVERLAY_DERP_SECRET names relay instance #{instance} more than once"
end

derp_secrets = Map.new(derp_secret_pairs)

if config_env() == :prod do
  for {instance, secret} <- derp_secrets, byte_size(secret) < 32 do
    raise "OVERLAY_DERP_SECRET for relay instance #{instance} must be at least 32 bytes"
  end
end

if derp_secrets != %{} do
  config :sixnet, Sixnet.Overlay, derp_secrets: derp_secrets
end

# What the relay's answers are signed with: an id, and a 32-byte Ed25519
# seed in base64.
derp_signing_key =
  case {text.("OVERLAY_DERP_SIGNING_KEY_ID", nil), text.("OVERLAY_DERP_SIGNING_KEY", nil)} do
    {nil, nil} ->
      nil

    {key_id, seed} when is_binary(key_id) and byte_size(key_id) in 1..64 and is_binary(seed) ->
      case Base.decode64(seed) do
        {:ok, <<_::256>> = bytes} -> {key_id, bytes}
        _other -> raise "OVERLAY_DERP_SIGNING_KEY must be a 32-byte Ed25519 seed in base64"
      end

    _partial ->
      raise "OVERLAY_DERP_SIGNING_KEY and OVERLAY_DERP_SIGNING_KEY_ID (1 to 64 bytes) go together"
  end

if derp_secrets != %{} and is_nil(derp_signing_key) do
  raise "OVERLAY_DERP_SECRET is set, so OVERLAY_DERP_SIGNING_KEY and its id are needed too"
end

if derp_signing_key do
  config :sixnet, Sixnet.Overlay, derp_signing_key: derp_signing_key
end

# What `Sixnet.Overlay.DerpMetricsWorker` reads each relay's metrics with: one
# token for the one region, or `<region id>=<token>;...` in the plural. Never
# both. It checks them at boot.
if token = text.("OVERLAY_DERP_OPERATIONS_TOKEN", nil) do
  config :sixnet, Sixnet.Overlay.DerpMetricsWorker, token: token
end

if tokens = text.("OVERLAY_DERP_OPERATIONS_TOKENS", nil) do
  config :sixnet, Sixnet.Overlay.DerpMetricsWorker, tokens: tokens
end

if runners = text.("COMPUTER_RUNNERS", nil) do
  config :sixnet, Sixnet.Overlay.ComputerRunners,
    runners: runners,
    retired: text.("COMPUTER_RUNNERS_RETIRED", "")
end

# Whether a tenant may define kinds of service of its own
# (`Sixnet.Overlay.ServiceKinds`). Off unless it is turned on. A value that is
# neither stops the start, so a misspelling is not read as off.
case "SERVICE_KINDS" |> text.("") |> String.trim() do
  "" -> :unset
  on when on in ~w(true 1) -> config :sixnet, :service_kinds, true
  off when off in ~w(false 0) -> config :sixnet, :service_kinds, false
  other -> raise "SERVICE_KINDS must be true or false, not #{inspect(other)}"
end

# Where a node is sent to sign in, written into its config.
if login_origin = text.("LOGIN_ORIGIN", nil) do
  config :sixnet, :login_origin, login_origin
end

# Where this service is served. It goes into every node's config, so one that
# no node could use stops the start.
if base_url = trimmed.("BASE_URL") do
  loopback? = fn host ->
    host in ["localhost", "127.0.0.1", "::1"] or String.ends_with?(host, ".localhost")
  end

  with {:ok, %URI{host: host, userinfo: nil, query: nil, fragment: nil} = uri}
       when is_binary(host) and host != "" <- URI.new(base_url),
       true <- uri.scheme == "https" or (uri.scheme == "http" and loopback?.(host)) do
    config :sixnet, :base_url, String.trim_trailing(base_url, "/")
  else
    _invalid ->
      raise "BASE_URL must be an https address, or http on a loopback host, " <>
              "with no credentials, query or fragment"
  end
end

# The lowest connector version nodes may run.
if connector_min_version = trimmed.("CONNECTOR_MIN_VERSION") do
  config :sixnet, :connector_min_version, connector_min_version
end

# The newest client release nodes are told about, and where its signed
# manifest is. An operator sets both for each release; with neither, no update
# is advertised. They go into every node's config, so a value no node could
# use stops the start.
connector_latest_version = trimmed.("CONNECTOR_LATEST_VERSION")

if connector_latest_version do
  case Version.parse(connector_latest_version) do
    {:ok, _version} ->
      config :sixnet, :connector_latest_version, connector_latest_version

    :error ->
      raise "CONNECTOR_LATEST_VERSION must be a version with no leading v, such as 0.4.0"
  end
end

if connector_manifest_url = trimmed.("CONNECTOR_MANIFEST_URL") do
  if is_nil(connector_latest_version) do
    raise "CONNECTOR_MANIFEST_URL is the manifest of a release: set CONNECTOR_LATEST_VERSION too"
  end

  # The whole of an address a manifest may be published at. A client fetches
  # the signature at the same address with .sig on the end of the path, so the
  # address is a path and nothing after it: a query string or a fragment would
  # take the suffix instead. The client refuses any address outside the same
  # pattern (client/internal/advert/address.go), and the cases both must agree
  # on are in test/fixtures/connector/manifest_urls.json. The host is a name
  # whose last label starts with a letter, which no spelling of an IP address
  # is: a client fetches a release only from the public internet, by name. It
  # is written out and not left to URI because the two languages' parsers
  # disagree about spaces, escapes, empty ports and more. The first group is
  # the port, the second the path.
  manifest_address =
    ~r"\Ahttps://(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)*[A-Za-z](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?::([1-9][0-9]{0,4}))?((?:/(?:[A-Za-z0-9._~!$&'()*+,;=:@-]|%[0-9A-Fa-f]{2})+)+)\z"

  with [_address, port, path] <- Regex.run(manifest_address, connector_manifest_url),
       true <- port == "" or String.to_integer(port) in 1..65_535,
       false <- Enum.any?(String.split(path, "/"), &(&1 in [".", ".."])),
       {:ok, %URI{scheme: "https", userinfo: nil, query: nil, fragment: nil}} <-
         URI.new(connector_manifest_url) do
    config :sixnet, :connector_manifest_url, connector_manifest_url
  else
    _invalid ->
      raise "CONNECTOR_MANIFEST_URL must be https://HOST[:PORT]/PATH, with a host name and not " <>
              "an IP address, a port from 1 to 65535, and no credentials, query string or fragment"
  end
end

# Where the built connectors and their VERSION file are.
if node_release_dir = trimmed.("NODE_RELEASE_DIR") do
  config :sixnet, :node_release_dir, node_release_dir
end

if config_env() == :prod do
  database_url =
    get.("DATABASE_URL") ||
      raise "DATABASE_URL is missing. For example: ecto://USER:PASS@HOST/DATABASE"

  # The default is more than all the job queues in config.exs can hold at once,
  # so that jobs that wait for one another leave connections for requests.
  config :sixnet, Sixnet.Repo,
    url: database_url,
    pool_size: int.("POOL_SIZE", 10),
    socket_options: if(bool.("ECTO_IPV6", false), do: [:inet6], else: [])

  secret_key_base =
    get.("SECRET_KEY_BASE") ||
      raise "SECRET_KEY_BASE is missing. Make one with: mix phx.gen.secret"

  config :sixnet, SixnetWeb.Endpoint,
    url: [host: text.("PHX_HOST", "control.6net.io"), port: 443, scheme: "https"],
    http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}],
    secret_key_base: secret_key_base

  config :sixnet, :dns_cluster_query, get.("DNS_CLUSTER_QUERY")

  # `production` or `staging`: named in relay answers and guards.
  config :sixnet, :deploy_destination, text.("DEPLOY_DESTINATION", "production")

  # The gateway's peer header is believed only when it is signed.
  config :sixnet, Sixnet.Overlay.Ingress, peer_verifier: Sixnet.Overlay.Ingress.SignedPeer

  ingress_secret =
    get.("OVERLAY_INGRESS_SECRET") || raise "OVERLAY_INGRESS_SECRET is missing"

  if byte_size(ingress_secret) < 32 do
    raise "OVERLAY_INGRESS_SECRET must be at least 32 bytes. Make one with: openssl rand -base64 48"
  end

  # The listener nodes reach through the gateway. Off unless turned on. Any
  # other word is off too, and is kept for `Sixnet.StartSettings` to say so.
  config :sixnet, :overlay,
    enabled: bool.("OVERLAY_ENABLED", false),
    enabled_as_set: text.("OVERLAY_ENABLED", nil),
    port: int.("OVERLAY_PORT", 24081),
    ip: text.("OVERLAY_BIND_IP", "0.0.0.0"),
    plug: SixnetWeb.OverlayRouter,
    num_acceptors: int.("OVERLAY_NUM_ACCEPTORS", 100),
    num_connections: int.("OVERLAY_NUM_CONNECTIONS", 16_384)

  # The head: where it is called, and the secret it calls back with.
  config :sixnet, Sixnet.Overlay.Head,
    base_url: text.("OVERLAY_HEAD_URL", nil),
    public_url: text.("OVERLAY_HEAD_PUBLIC_URL", nil),
    api_key: text.("OVERLAY_HEAD_API_KEY", nil),
    user_id: text.("OVERLAY_HEAD_USER_ID", "1")

  head_shared_secret =
    get.("OVERLAY_HEAD_SHARED_SECRET") || raise "OVERLAY_HEAD_SHARED_SECRET is missing"

  if byte_size(head_shared_secret) < 32 do
    raise "OVERLAY_HEAD_SHARED_SECRET must be at least 32 bytes"
  end

  config :sixnet, Sixnet.Overlay, head_shared_secret: head_shared_secret
end
