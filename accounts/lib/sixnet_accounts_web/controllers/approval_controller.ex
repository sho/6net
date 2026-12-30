defmodule SixnetAccountsWeb.ApprovalController do
  @moduledoc """
  An organisation's page for letting devices in: whether it asks for approval,
  and the devices that wait. A member sees which of their own do. Who may see
  and do what is `SixnetAccounts.Orgs.Approval`'s to say.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Orgs.Approval
  alias SixnetAccountsWeb.ApprovalHTML

  def show(conn, %{"slug" => slug}) do
    case Approval.read(account(conn), slug) do
      {:ok, org, role, %{asks: asks, waiting: waiting}} ->
        conn
        |> put_status(if(:unknown in [asks, waiting], do: 503, else: 200))
        |> render(:show,
          title: "Device approval · #{org.name}",
          org: org,
          role: role,
          asks: asks,
          waiting: waiting
        )

      {:error, reason} ->
        refused(conn, slug, reason)
    end
  end

  def set(conn, %{"slug" => slug, "approval" => said}) when said in ["on", "off"] do
    case Approval.put(account(conn), slug, said == "on") do
      {:ok, _org} -> conn |> put_flash(:info, ApprovalHTML.turned(said)) |> back(slug)
      {:error, reason} -> refused(conn, slug, reason)
    end
  end

  def set(conn, %{"slug" => slug}), do: refused(conn, slug, :refused)

  # The same is said whatever the control API made of it.
  def let_in(conn, %{"slug" => slug, "node_id" => node_id} = params) do
    case Approval.let_in(account(conn), slug, node_id, params["enrollment_id"]) do
      {:ok, _org} -> conn |> put_flash(:info, ApprovalHTML.let_in()) |> back(slug)
      {:error, reason} -> refused(conn, slug, reason)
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
