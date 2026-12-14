defmodule SixnetWeb.Plugs.TenantAuth do
  @moduledoc """
  Admits a control API call by its tenant credential, and names the actor.

  The credential is the bearer. A call without a valid one is a 401, and
  each refusal spends from the caller's address bucket; past it the answer
  is 429 without a lookup.

  The tenant says who is acting in three optional headers, which are
  recorded and not interpreted: `x-sixnet-actor-kind`, `x-sixnet-actor-id`
  and `x-sixnet-actor-display`. Without them the actor is the tenant itself.
  """

  @behaviour Plug

  import Plug.Conn

  alias Sixnet.Actor
  alias Sixnet.Tenants
  alias SixnetWeb.ApiRateLimiter

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    with ["Bearer " <> credential] <- get_req_header(conn, "authorization"),
         {:ok, tenant} <- Tenants.authenticate(credential) do
      conn
      |> assign(:tenant, tenant)
      |> assign(:actor, actor(conn, tenant))
    else
      _refused -> refuse(conn)
    end
  end

  defp actor(conn, tenant) do
    case header(conn, "x-sixnet-actor-id") do
      nil ->
        Actor.new("tenant", id: tenant.id, display: tenant.name, role: :manage)

      id ->
        Actor.new(header(conn, "x-sixnet-actor-kind") || "user",
          id: id,
          display: header(conn, "x-sixnet-actor-display"),
          role: :manage
        )
    end
  end

  defp header(conn, name) do
    case get_req_header(conn, name) do
      [value | _] when value != "" -> String.slice(value, 0, 200)
      _absent -> nil
    end
  end

  defp refuse(conn) do
    {status, error} =
      case ApiRateLimiter.allow?(peer_address(conn)) do
        :allow -> {401, "unauthorized"}
        :deny -> {429, "rate_limited"}
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: error}))
    |> halt()
  end

  defp peer_address(conn) do
    case get_peer_data(conn) do
      %{address: address} -> address
      _peer_data -> :unknown_peer
    end
  end
end
