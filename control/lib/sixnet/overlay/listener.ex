defmodule Sixnet.Overlay.Listener do
  @moduledoc """
  The bound port `SixnetWeb.OverlayRouter` is served on: a plain Bandit
  listener, started only where `:overlay` is enabled.

  Master §0 decided this over a second Phoenix endpoint and over Caddy. The
  precedent it copies is `Sixnet.Egress.InternalListener` — a `child_spec/0`
  that reads its own application env, refuses to start where the feature is
  off, binds an explicit address, and exposes `listening_port/1` so a `port: 0`
  test can find the port the OS chose.

  ## The bind address is depth, not a boundary

  It defaults to loopback and every deployment sets it deliberately. What
  actually authenticates the hop is the gateway's signature over
  `X-Overlay-Peer` (S4, `Sixnet.Overlay.Ingress.PeerVerifier`); until that
  lands the address is the only thing keeping anyone else out, which is why
  S3's deployment is dev-only and why
  `Sixnet.Overlay.Ingress.InsecureLoopback` refuses unless an operator has
  said so AND the client is on loopback.

  In production this port is never published: not to kamal-proxy, not to the
  Cloudflare tunnel. Only the gateway accessory, on the kamal docker network,
  reaches it.

  ## The ceiling is one held connection per node

  A node's config pull (`GET /overlay/self/config`) long-polls for up to
  60 s, so a connected node holds this listener's acceptor pool open for the
  whole window: one socket, one connection process, and one PubSub
  subscription, for as long as the node keeps polling. `num_acceptors` ×
  `num_connections` is therefore the ceiling on how many nodes this deploy can
  hold connected at once, not an abstract throughput knob — `:overlay`'s
  config passes both to Bandit's `thousand_island_options` rather than
  leaving ThousandIsland to its own defaults implicitly.

  ## The plug is configured, not named here

  `:overlay`'s `:plug` says what to serve, and `config/config.exs` points it at
  `SixnetWeb.OverlayRouter`. Not an indirection for its own sake: a listener
  is a bound port and a supervision-tree child, the router is a surface, and
  domain code does not reach into `SixnetWeb`
  (`test/sixnet/architecture/boundary_test.exs`, in fail mode). Naming it
  here would be this file importing the web layer to bind a socket. Wiring the
  two together is configuration's job, which is where it is done.

  ## Started only when it is wanted

  `child_spec/1` raises when `:overlay` is not enabled and no explicit `:port`
  was passed. The pipe in `Sixnet.Application` already asks that question
  before adding the child, so reaching this with the feature off is a wiring
  mistake — and a listener that quietly declined to bind would be an
  installation whose nodes cannot reach it and whose logs say nothing. A test
  passing its own `:port` is saying "start regardless", which is the one
  legitimate way to hold this without the deployment switch.
  """

  @doc """
  The child spec for the overlay listener.

  `opts` overrides the `:overlay` application env, key by key — `:port` and
  `:ip` are the two a caller ever passes, and `port: 0` lets the OS choose.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    config = Keyword.merge(Application.get_env(:sixnet, :overlay, []), opts)

    unless Keyword.get(config, :enabled, false) or Keyword.has_key?(opts, :port) do
      raise "Sixnet.Overlay.Listener started but :overlay is not enabled"
    end

    %{
      id: __MODULE__,
      start:
        {Bandit, :start_link,
         [
           [
             plug: Keyword.fetch!(config, :plug),
             scheme: :http,
             port: Keyword.fetch!(config, :port),
             ip: bind_ip(config),
             startup_log: false,
             thousand_island_options: [
               num_acceptors: Keyword.get(config, :num_acceptors, 100),
               num_connections: Keyword.get(config, :num_connections, 16_384)
             ]
           ]
         ]},
      type: :supervisor,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @doc """
  The port this listener actually bound, given the pid `start_link` returned.

  `Bandit.start_link/1` returns `ThousandIsland.start_link/1`'s pid unchanged,
  so the ThousandIsland listener is the same supervisor and answers for itself.
  What a `port: 0` test needs.
  """
  @spec listening_port(pid()) :: {:ok, :inet.port_number()} | {:error, term()}
  def listening_port(pid) when is_pid(pid) do
    case ThousandIsland.listener_info(pid) do
      {:ok, {_ip, port}} -> {:ok, port}
      other -> {:error, other}
    end
  end

  @doc """
  The address to bind, as `:gen_tcp` wants it.

  A string in config, a tuple here, and loopback when nothing says otherwise —
  the safe end of the range, so a deployment that configured nothing is not
  listening to the world. A string that is not an address raises: it is a
  deployment's own configuration, read once at boot, and guessing at it would
  bind somewhere nobody asked for.
  """
  @spec bind_ip(keyword()) :: :inet.ip_address()
  def bind_ip(config) do
    case Keyword.get(config, :ip, "127.0.0.1") do
      ip when is_tuple(ip) ->
        ip

      ip when is_binary(ip) ->
        case ip |> String.to_charlist() |> :inet.parse_address() do
          {:ok, parsed} -> parsed
          {:error, :einval} -> raise "overlay bind ip is not an address: #{inspect(ip)}"
        end
    end
  end
end
