defmodule SixnetAccountsWeb.ApprovalController do
  @moduledoc """
  An organisation's page for letting devices in: whether it asks for approval,
  the devices that wait, and those an owner took out. A member sees which of
  their own do or were. An owner takes a device out on a page of its own. Who may
  see and do what is `SixnetAccounts.Orgs.Approval`'s to say.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Control
  alias SixnetAccounts.Orgs.Approval
  alias SixnetAccountsWeb.ApprovalHTML

  def show(conn, %{"slug" => slug}) do
    case Approval.read(account(conn), slug) do
      {:ok, org, role, %{asks: asks, waiting: waiting, removed: removed}} ->
        conn
        |> put_status(if(:unknown in [asks, waiting, removed], do: 503, else: 200))
        |> render(:show,
          title: "Device approval · #{org.name}",
          org: org,
          role: role,
          asks: asks,
          waiting: waiting,
          removed: removed
        )

      {:error, reason} ->
        refused(conn, slug, reason)
    end
  end

  # What the form says is read after who sends it.
  def set(conn, %{"slug" => slug} = params) do
    said = params["approval"]

    case Approval.put(account(conn), slug, asks(said)) do
      {:ok, _org} -> conn |> put_flash(:info, ApprovalHTML.turned(said)) |> back(slug)
      {:error, reason} -> refused(conn, slug, reason)
    end
  end

  defp asks("on"), do: true
  defp asks("off"), do: false
  defp asks(_neither), do: nil

  # The same is said whatever the control API made of it.
  def let_in(conn, %{"slug" => slug, "node_id" => node_id} = params) do
    case Approval.let_in(account(conn), slug, node_id, params["enrollment_id"]) do
      {:ok, _org} -> conn |> put_flash(:info, ApprovalHTML.let_in()) |> back(slug)
      {:error, reason} -> refused(conn, slug, reason)
    end
  end

  def confirm_take_out(conn, %{"slug" => slug, "node_id" => node_id}) do
    case Approval.to_take_out(account(conn), slug, node_id) do
      {:ok, org, device} ->
        render(conn, :take_out,
          title: "Take a device out · #{org.name}",
          org: org,
          device: device
        )

      {:error, reason} ->
        refused(conn, slug, reason)
    end
  end

  def take_out(conn, %{"slug" => slug, "node_id" => node_id} = params) do
    case Approval.take_out(account(conn), slug, node_id, params["enrollment_id"]) do
      {:ok, org, lanes} ->
        # The device is out. This only closes in our books what closed with it.
        if lanes != [], do: Control.deliver(lanes)
        conn |> put_flash(:info, ApprovalHTML.taken_out(org)) |> back(slug)

      {:error, reason} ->
        refused(conn, slug, reason)
    end
  end

  # Somebody who is not a member is told there is nothing here.
  defp refused(conn, _slug, :not_found) do
    conn
    |> put_status(404)
    |> put_view(SixnetAccountsWeb.ErrorHTML)
    |> put_root_layout(false)
    |> render("404.html")
  end

  # There is no such page for these to go back to.
  defp refused(conn, slug, reason) when reason in [:personal, :org_not_ready] do
    conn |> put_flash(:error, ApprovalHTML.problem(reason)) |> redirect(to: ~p"/orgs/#{slug}")
  end

  defp refused(conn, slug, reason),
    do: conn |> put_flash(:error, ApprovalHTML.problem(reason)) |> back(slug)

  defp back(conn, slug), do: redirect(conn, to: ~p"/orgs/#{slug}/devices")

  defp account(conn), do: conn.assigns.session.account
end
