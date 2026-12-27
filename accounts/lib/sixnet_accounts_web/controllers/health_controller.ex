defmodule SixnetAccountsWeb.HealthController do
  @moduledoc """
  `GET /healthz`: whether this instance can serve people. It is for whatever
  sends them here.

  `GET /readyz`: whether what they do takes effect. It fails while the service
  is paused, when people can still sign in and make changes, so it is for an
  alert and not for a load balancer. It also says how many devices' sign-in
  expiries the control API has not confirmed, and how many of those have
  already lapsed here (`SixnetAccounts.Cli.DeviceExpiry.waiting/0`): either
  above 0 for more than a few minutes needs somebody.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Repo

  def healthz(conn, _params) do
    with_database(conn, fn ->
      Repo.query!("SELECT 1", [], timeout: 2_000)
      json(conn, %{status: "ok"})
    end)
  end

  def readyz(conn, _params) do
    with_database(conn, fn ->
      paused? = State.paused?()
      expiries = DeviceExpiry.waiting()

      conn
      |> put_status(if paused?, do: 503, else: 200)
      |> json(%{
        status: if(paused?, do: "paused", else: "ok"),
        oldest_removal_seconds: Commands.oldest_removal_seconds(),
        stopped_lanes: Commands.stopped_lanes(),
        unconfirmed_device_expiries: expiries.unsent,
        lapsed_unconfirmed_device_expiries: expiries.lapsed
      })
    end)
  end

  defp with_database(conn, fun) do
    fun.()
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      conn |> put_status(503) |> json(%{status: "unavailable"})
  end
end
