defmodule Sixnet.Overlay.Gateway.Lease do
  @moduledoc """
  The app → overlay door (design §5): one lease per physical connection.

  Nothing on the overlay is reachable from this app except through a lease. The
  app holds no overlay address of its own — the gateway is the node — so to
  reach a service on a customer's network it asks the gateway to open a
  **one-connection, short-TTL listener** on the kamal docker network, bound to
  accept only from the app's own source address, and dials that. The gateway
  accepts once, dials the service's overlay address with the source address of
  the org that service belongs to pinned, copies both ways, and closes.

  **One lease per physical connection attempt, not per target.** That is the
  design's rule and the reason the caller is a connect callback rather than a
  query: pools reconnect on their own, and a lease that outlived a connection
  would be a listener nobody is coming back for. Phase 1 has exactly one caller
  — `Sixnet.Overlay.Gateway.Probe` — and `PoolRegistry`/DBConnection is S5+.

  ## The wire contract

  This module and the Go handler are two halves of one document, so it is
  written here rather than inferred from either side:

      POST <lease_url>/lease
      authorization: Bearer <LeaseToken.mint(node_service_id)>
      content-type: application/json

      {"node_service_id": "<uuid>"}

  The bearer names the same `node_service_id` the body does, MAC'd — see
  `Sixnet.Overlay.Gateway.LeaseToken`. The gateway compares the two and
  refuses a mismatch, so a bearer lifted off this hop buys the one service it
  was minted for and nothing else.

      200 {"host": "<docker-network host>", "port": <int>, "expires_in": <seconds>}
      401  the two containers do not hold the same OVERLAY_INGRESS_SECRET, or a
           malformed body (by design; the operator still gets a distinct log line)
      403  a service this gateway may not reach
      404  a service id the gateway's config document does not carry
      429  all 64 lease slots in use (the hard ceiling on concurrent connections)
      500  the gateway could not bind its lease listener (operator fault)
      503  the gateway does not hold a config document yet

  Every one of those is a named refusal below. Anything else is
  `{:gateway, status}` — carried with its code rather than collapsed, because a
  status nobody planned for is exactly the thing an operator needs to see.

  ## There is no renew and no release

  A lease is one-shot by construction: the listener closes on first accept or
  on expiry, whichever comes first, so there is nothing to give back and
  nothing to extend. A caller that wants a second connection asks for a second
  lease. Adding either verb would be adding a way for the app to hold a
  listener open, which is the property the design gave up on purpose.

  ## The pin

  The lease URL is this deployment's own gateway on its own docker network —
  plain http, a container alias in production and a loopback port per worktree
  in development — so the bearer is pinned as a `Sixnet.Net.Policy` rather
  than a `Sixnet.Net.Credential`, exactly as `Sixnet.Overlay.Head.Client`
  pins the head's API key and for the same one reason:
  `Sixnet.Net.Destination` refuses anything but https, which is the right
  rule against a provider's host and the wrong one against our own configured
  base. The policy pin binds scheme, host, port AND path prefix, so the bearer
  can only ever reach the base this deployment configured.

  ## Configured, or there is no overlay

  `lease_url` is `nil` until a deployment sets `OVERLAY_GATEWAY_LEASE_URL`, and
  an unconfigured deployment answers `{:error, :gateway_not_configured}` rather
  than raising. A deployment with no gateway is the ordinary state of every
  worktree that has not started one, and the caller — a health probe — records
  a reason and moves on. Contrast `Sixnet.Overlay.IngressSignature`, which
  raises on a missing secret: there, proceeding would mean admitting traffic.
  """

  require Logger

  alias Sixnet.Net
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Gateway
  alias Sixnet.Overlay.Gateway.LeaseToken
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Repo

  # The gateway is one container away over a docker network and answers by
  # binding a socket, so five seconds is already generous. Bounded rather than
  # Req's default of forever because the caller is on a connection's critical
  # path: a lease request that hangs is a connect that never fails.
  @receive_timeout_ms 5_000

  @typedoc """
  Where to dial, and how long it will be there.

  `host` and `port` are on the kamal docker network, not on the overlay: the
  overlay address is the gateway's side of the hop and never travels here.
  `expires_in` is the gateway's own answer about the listener's life, in
  seconds, which is the budget a caller has to complete its dial.
  """
  @type lease :: %{host: String.t(), port: pos_integer(), expires_in: pos_integer()}

  @typedoc """
  A refusal, and which side of the hop it came from.

  `:gateway_unavailable` is no answer at all — a refused connection, a timeout,
  or the net door declining a base URL its own pin does not cover.
  `:unreadable_lease` is a 2xx that did not name a host and a port, which is a
  success that leased nothing.
  `:invalid_node_service_id` is a `node_service_id` that is not a valid UUID.

  The three gateway statuses:

  * `:gateway_not_ready` (503) — the gateway holds no config document yet. Retryable.
  * `:gateway_at_capacity` (429) — all 64 lease slots in use. Retryable; this is
    the hard ceiling on concurrent overlay connections.
  * `:gateway_error` (500) — the gateway could not bind its lease listener.
    Operator fault; not the same as retryable-soon.
  """
  @type refusal ::
          :gateway_not_configured
          | :gateway_unavailable
          | :gateway_not_ready
          | :gateway_at_capacity
          | :gateway_error
          | :unauthorized
          | :not_reachable
          | :unknown_service
          | :unreadable_lease
          | :invalid_node_service_id
          | {:gateway, non_neg_integer()}

  @doc """
  Leases one connection to `node_service_id`, through the gateway.

  The returned `host:port` accepts exactly one TCP connection, only from this
  container's source address, and is gone on first accept or at `expires_in`.

  ## Authorization

  **This function performs NO authorization.** It is a cross-org tunnel primitive:
  the only Phase-1 caller is the platform-internal Probe, which legitimately spans
  every org by design, and `acquire/1` authorizes nothing. Any future caller (S5
  DBConnection reaching a customer DB) MUST perform an `Access.check` or scope
  check BEFORE calling this function to name a `node_service_id`. Adding a `%Actor{}`
  parameter here would buy nothing: `Probe` spans all orgs by design, so a scope
  model would just need a platform bypass (YAGNI).
  """
  @spec acquire(Ecto.UUID.t()) :: {:ok, lease()} | {:error, refusal()}
  def acquire(node_service_id) when is_binary(node_service_id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(node_service_id),
         lease_url when not is_nil(lease_url) <- config()[:lease_url] do
      # A case node's sandbox pauses ~90 s after its last activity, and overlay
      # traffic does NOT wake it (spike finding, §16) — every dial times out
      # until something touches it over the exec channel. So the runtime is
      # woken before the dial. Today's only caller is the platform Probe, which
      # leases gateway nodes (no `case_runtime_id`), so this is a no-op in
      # practice until inbound/preview leasing of case nodes arrives — but it is
      # correct and belongs here.
      wake_node_behind(node_service_id)
      lease_url |> issue(node_service_id) |> leased()
    else
      :error -> {:error, :invalid_node_service_id}
      nil -> {:error, :gateway_not_configured}
    end
  end

  def acquire(_node_service_id), do: {:error, :invalid_node_service_id}

  @doc """
  What a lease to `node_service_id` is asked for with, for a client that dials
  the gateway itself: the gateway accepts only the address that asked, so a
  lease taken here would be of no use to it. The bearer buys this one service
  and lasts `expires_in` seconds.

  **This performs no authorization either**, and wakes nothing.
  """
  @spec request(Ecto.UUID.t()) ::
          {:ok,
           %{
             url: String.t(),
             bearer: String.t(),
             node_service_id: Ecto.UUID.t(),
             expires_in: pos_integer()
           }}
          | {:error, :gateway_not_configured}
  def request(node_service_id) when is_binary(node_service_id) do
    case config()[:lease_url] do
      nil ->
        {:error, :gateway_not_configured}

      lease_url ->
        {:ok,
         %{
           url: lease_url <> "/lease",
           bearer: LeaseToken.mint(node_service_id),
           node_service_id: node_service_id,
           expires_in: LeaseToken.ttl_seconds()
         }}
    end
  end

  # Best-effort, and never fatal: a wake that fails is logged and the lease
  # proceeds. The dial will fail on its own with a real error, and refusing to
  # lease because a slow best-effort wake did not answer would turn a slow path
  # into a broken one. A service id that names no row is likewise a no-op — the
  # gateway resolves the id in its own config document either way.
  defp wake_node_behind(node_service_id) do
    case Repo.get(NodeService, node_service_id) do
      nil ->
        :ok

      %NodeService{organization_id: org_id} = service ->
        Repo.preload(service, :node).node |> NodeClaims.seen_in(org_id) |> wake_if_case_node()
    end
  end

  defp wake_if_case_node(%Node{case_runtime_id: nil}), do: :ok

  defp wake_if_case_node(%Node{} = node) do
    case Overlay.sprite_name_for_node(node) do
      nil -> :ok
      name -> woken(node, name)
    end
  end

  # The network does not know what runs a case node or how it is woken. The
  # application says, as `{module, function, args}` under `:wake_runtime` in
  # this context's config; the runtime's name is put first. With none
  # configured nothing is woken.
  defp woken(%Node{} = node, name) do
    case wake_runtime(Application.get_env(:sixnet, Overlay, [])[:wake_runtime], name) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Overlay lease: best-effort sprite wake failed, leasing anyway - " <>
            "sprite: #{name}, node_id: #{node.id}, reason: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp wake_runtime(nil, _name), do: :ok
  defp wake_runtime({module, function, args}, name), do: apply(module, function, [name | args])

  # `Sixnet.Net.request/3` is the door — this module builds the request and
  # issues nothing itself. `retry: false` because a caller holding a connection
  # open is better placed than a retry loop to decide whether to ask again.
  defp issue(lease_url, node_service_id) do
    base =
      Req.new(
        method: :post,
        base_url: lease_url,
        url: "/lease",
        json: %{node_service_id: node_service_id},
        auth: {:bearer, LeaseToken.mint(node_service_id)},
        receive_timeout: @receive_timeout_ms,
        retry: false
      )

    request =
      case config()[:plug] do
        nil -> base
        plug -> Req.merge(base, plug: plug)
      end

    Net.request(%Net.Policy{allowed_urls: [lease_url]}, nil, request)
  end

  defp leased({:ok, %Req.Response{status: status, body: body}}) when status in 200..299 do
    case body do
      %{"host" => host, "port" => port, "expires_in" => expires_in}
      when is_binary(host) and is_integer(port) and is_integer(expires_in) ->
        {:ok, %{host: host, port: port, expires_in: expires_in}}

      _unreadable ->
        {:error, :unreadable_lease}
    end
  end

  defp leased({:ok, %Req.Response{status: 401}}), do: {:error, :unauthorized}
  defp leased({:ok, %Req.Response{status: 403}}), do: {:error, :not_reachable}
  defp leased({:ok, %Req.Response{status: 404}}), do: {:error, :unknown_service}
  defp leased({:ok, %Req.Response{status: 429}}), do: {:error, :gateway_at_capacity}
  defp leased({:ok, %Req.Response{status: 500}}), do: {:error, :gateway_error}
  defp leased({:ok, %Req.Response{status: 503}}), do: {:error, :gateway_not_ready}
  defp leased({:ok, %Req.Response{status: status}}), do: {:error, {:gateway, status}}

  # No body travels out of a refusal. The gateway's own vocabulary is the five
  # statuses above, and a body is something an upstream this app does not
  # control could fill — including with the request's own `Authorization`
  # header, which is how a secret reaches a log without anybody writing a line
  # that logs one (Task 5 found the same hole from the other side).
  defp leased({:error, _exception}), do: {:error, :gateway_unavailable}

  defp config, do: Application.get_env(:sixnet, Gateway, [])
end
