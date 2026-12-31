defmodule SixnetAccountsWeb.DevicesController do
  @moduledoc """
  A person's own device on the web: which of their shared organisations it is
  in, keeping it out of one and letting it back (`SixnetAccounts.Cli.Absences`),
  and removing it.

  Only its person can do any of it, or see the page. An owner of an organisation
  takes a device out of that one alone (`SixnetAccountsWeb.ApprovalController`).
  A removed device is revoked in every network, and the CLI token bound to it
  ends.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Cli.Absences
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Control
  alias SixnetAccountsWeb.DevicesHTML

  def show(conn, %{"node_id" => node_id}) do
    case Absences.read(account(conn), node_id) do
      {:ok, device} ->
        conn
        |> put_status(if(told?(device.orgs), do: 200, else: 503))
        |> render(:show, title: device.name || "A device", device: device)

      {:error, reason} ->
        refused(conn, node_id, reason)
    end
  end

  defp told?(:unknown), do: false
  defp told?(orgs), do: Enum.all?(orgs, &(&1.standing != :unknown))

  def keep_out(conn, %{"node_id" => node_id, "slug" => slug} = params) do
    case Absences.keep_out(account(conn), node_id, slug, params["enrollment_id"]) do
      {:ok, org, lanes} ->
        # The device is out. This only closes in our books what closed with it.
        if lanes != [], do: Control.deliver(lanes)
        conn |> put_flash(:info, DevicesHTML.kept_out(org)) |> back(node_id)

      {:error, reason} ->
        refused(conn, node_id, reason)
    end
  end

  def let_back(conn, %{"node_id" => node_id, "slug" => slug} = params) do
    case Absences.let_back(account(conn), node_id, slug, params["enrollment_id"]) do
      {:ok, org} -> conn |> put_flash(:info, DevicesHTML.let_back(org)) |> back(node_id)
      {:error, reason} -> refused(conn, node_id, reason)
    end
  end

  def remove(conn, %{"node_id" => node_id}) do
    case Devices.remove(account(conn), node_id) do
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

  # Somebody else's device, one that nobody has, and an organisation they are
  # not in are all answered in the same way.
  defp refused(conn, _node_id, reason) when reason in [:no_such_device, :not_found] do
    conn
    |> put_status(404)
    |> put_view(SixnetAccountsWeb.ErrorHTML)
    |> put_root_layout(false)
    |> render("404.html")
  end

  defp refused(conn, node_id, reason),
    do: conn |> put_flash(:error, DevicesHTML.problem(reason)) |> back(node_id)

  defp back(conn, node_id), do: redirect(conn, to: ~p"/devices/#{node_id}")

  defp account(conn), do: conn.assigns.session.account
end
