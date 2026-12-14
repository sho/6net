defmodule SixnetWeb.Plugs.OverlayDerpRateLimit do
  @moduledoc """
  Spends one token of the authenticated DERP instance's bucket
  (`SixnetWeb.OverlayDerpRateLimiter`), after
  `SixnetWeb.Plugs.OverlayDerpAuth` has proved which instance is calling.
  Never keyed on an address; see the limiter's moduledoc.
  """

  @behaviour Plug

  import Plug.Conn

  alias SixnetWeb.OverlayDerpRateLimiter

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{assigns: %{derp_instance: instance}} = conn, _opts) do
    case OverlayDerpRateLimiter.allow?(instance) do
      :allow ->
        conn

      :deny ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("retry-after", "1")
        |> send_resp(429, Jason.encode!(%{error: "rate_limited"}))
        |> halt()
    end
  end
end
