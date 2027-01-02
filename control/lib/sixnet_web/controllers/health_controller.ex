defmodule SixnetWeb.HealthController do
  @moduledoc """
  `GET /healthz`: whether this instance can serve.

  200 when the database answers a query, 503 when it does not.

  `settings` is `"ok"`, or `"refused"` where the service runs on settings
  `Sixnet.Release.check_settings/0` refuses, for a monitor to alarm on. It does
  not change the status, and which setting is in the log: anyone may ask here.
  Its values may grow, so a reader takes any but `"ok"` as not ok.
  """

  use SixnetWeb, :controller

  alias Sixnet.StartSettings

  def show(conn, _params) do
    case Ecto.Adapters.SQL.query(Sixnet.Repo, "SELECT 1", [], timeout: 2_000) do
      {:ok, _result} -> answer(conn, 200, "ok")
      {:error, _reason} -> answer(conn, 503, "unavailable")
    end
  rescue
    DBConnection.ConnectionError -> answer(conn, 503, "unavailable")
  end

  defp answer(conn, code, status),
    do: conn |> put_status(code) |> json(%{status: status, settings: settings()})

  # The other settings that are refused stop a start, so a service that answers
  # has none of them.
  defp settings, do: if(StartSettings.gone_on_with() == [], do: "ok", else: "refused")
end
