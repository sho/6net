defmodule SixnetAccountsWeb.DevicesController do
  @moduledoc """
  Removing a device from the web. Only its person can: an owner of an
  organisation who wants it gone removes the person. It is revoked in every
  network, and the CLI token bound to it ends.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Control

  def remove(conn, %{"node_id" => node_id}) do
    account = conn.assigns.session.account

    case Devices.remove(account, node_id) do
      {:ok, lane} ->
        message =
          case Control.deliver([lane]) do
            :in_force -> "The device was removed."
            :taking_effect -> "The device is being removed. It is taking effect."
          end

        conn |> put_flash(:info, message) |> redirect(to: ~p"/")

      {:error, :not_found} ->
        conn |> put_flash(:error, "There is no such device of yours.") |> redirect(to: ~p"/")

      {:error, :account_closed} ->
        conn
        |> put_status(403)
        |> put_flash(:error, "This account is closed.")
        |> redirect(to: ~p"/")
    end
  end
end
