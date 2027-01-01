defmodule SixnetWeb.Plugs.TenantAuth do
  @moduledoc """
  Admits a control API call by its tenant credential, and names the actor.

  The credential is the bearer. One of the right form is looked up on every
  call, and a valid one is admitted whatever the caller's address bucket holds.
  A call without a valid one is a 401 and spends from that bucket; past it the
  answer is 429.

  The tenant says who is acting in three optional headers, which are
  recorded and not interpreted: `x-sixnet-actor-kind`, `x-sixnet-actor-id`
  and `x-sixnet-actor-display`. Without them the actor is the tenant itself.
  Each is text the ledgers can hold: UTF-8, with no NUL byte. One that is not
  is 422 `invalid` on any call, and nothing the call asks for is looked at.
  The first 200 characters of each are kept, and of a kind or an id no more
  than 255 code points, which is what their columns hold.

  A fourth, `x-sixnet-actor-role`, is what the tenant says the actor may do:
  `read` or `manage`, and `manage` where it is absent. It is read, and not
  recorded: `SixnetWeb.Api.Reply` refuses a reader every call that changes
  something, and the reads that depend on who asks are given the role
  (`Sixnet.Access`). Any other value, an empty one or a second header is 422
  `invalid_actor_role`, so that a word this does not know is never taken for
  the wider of the two.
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
      case {role(conn), named_in_text?(conn)} do
        {{:ok, role}, true} ->
          conn
          |> assign(:tenant, tenant)
          |> assign(:actor, actor(conn, tenant, role))

        {:error, _named} ->
          answer(conn, 422, "invalid_actor_role")

        {_role, false} ->
          answer(conn, 422, "invalid")
      end
    else
      _refused -> refuse(conn)
    end
  end

  defp role(conn) do
    case get_req_header(conn, "x-sixnet-actor-role") do
      [] -> {:ok, :manage}
      ["manage"] -> {:ok, :manage}
      ["read"] -> {:ok, :read}
      _any_other -> :error
    end
  end

  @names ["x-sixnet-actor-kind", "x-sixnet-actor-id", "x-sixnet-actor-display"]

  defp named_in_text?(conn) do
    @names
    |> Enum.flat_map(&get_req_header(conn, &1))
    |> Enum.all?(&(String.valid?(&1) and not String.contains?(&1, <<0>>)))
  end

  defp actor(conn, tenant, role) do
    case column(conn, "x-sixnet-actor-id") do
      nil ->
        Actor.new("tenant", id: tenant.id, display: tenant.name, role: role)

      id ->
        Actor.new(column(conn, "x-sixnet-actor-kind") || "user",
          id: id,
          display: header(conn, "x-sixnet-actor-display"),
          role: role
        )
    end
  end

  # A character may be several code points, and a column counts those.
  defp column(conn, name) do
    with value when is_binary(value) <- header(conn, name),
         do: value |> String.codepoints() |> Enum.take(255) |> Enum.join()
  end

  defp header(conn, name) do
    case get_req_header(conn, name) do
      [value | _] when value != "" -> String.slice(value, 0, 200)
      _absent -> nil
    end
  end

  defp refuse(conn) do
    case ApiRateLimiter.allow?(peer_address(conn)) do
      :allow -> answer(conn, 401, "unauthorized")
      :deny -> answer(conn, 429, "rate_limited")
    end
  end

  defp answer(conn, status, error) do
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
