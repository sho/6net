defmodule SixnetWeb.HealthController do
  @moduledoc """
  `GET /healthz`: whether this instance can serve.

  200 when the database answers a query, 503 when it does not. It says
  nothing else, because the caller is a load balancer and anyone may ask.
  """

  use SixnetWeb, :controller

  def show(conn, _params) do
    case Ecto.Adapters.SQL.query(Sixnet.Repo, "SELECT 1", [], timeout: 2_000) do
      {:ok, _result} -> json(conn, %{status: "ok"})
      {:error, _reason} -> conn |> put_status(503) |> json(%{status: "unavailable"})
    end
  rescue
    DBConnection.ConnectionError -> conn |> put_status(503) |> json(%{status: "unavailable"})
  end
end
