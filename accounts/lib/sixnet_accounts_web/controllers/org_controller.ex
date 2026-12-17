defmodule SixnetAccountsWeb.OrgController do
  @moduledoc """
  An organisation's page, for its members, and what its owners change on it.

  Every change is a form. Its rows and its commands for the control API are
  written together, and the request then waits a moment for them to take
  effect (`SixnetAccounts.Control.deliver/1`). Somebody who is not a member is
  told there is nothing here, whatever the slug.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Control
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccountsWeb.OrgHTML

  def create(conn, params) do
    case Orgs.create(account(conn), params["name"]) do
      {:ok, org} ->
        conn |> saved([org.id]) |> redirect(to: ~p"/orgs/#{org.slug}")

      {:error, reason} ->
        conn |> put_flash(:error, OrgHTML.problem(reason)) |> redirect(to: ~p"/")
    end
  end

  def show(conn, %{"slug" => slug}) do
    with {:ok, org, role} <- member(conn, slug), do: page(conn, org, role, nil)
  end

  defp page(conn, org, role, link) do
    render(conn, :show,
      title: org.name,
      org: org,
      role: role,
      me: account(conn).id,
      status: Orgs.network_status(org),
      members: Orgs.members(org),
      devices: Orgs.devices(org),
      invites: if(role == :owner and not org.personal, do: Invites.list_open(org), else: []),
      link: link
    )
  end

  def rename(conn, %{"slug" => slug} = params) do
    change(conn, slug, &Orgs.rename(account(conn), &1.id, params["name"]))
  end

  def set_role(conn, %{"slug" => slug, "account_id" => id} = params) do
    change(conn, slug, &Orgs.set_role(account(conn), &1.id, id, params["role"]))
  end

  def remove_member(conn, %{"slug" => slug, "account_id" => id}) do
    change(conn, slug, &Orgs.remove_member(account(conn), &1.id, id))
  end

  def leave(conn, %{"slug" => slug}) do
    with {:ok, org, _role} <- member(conn, slug) do
      case Orgs.leave(account(conn), org.id) do
        {:ok, org} -> conn |> saved([org.id]) |> redirect(to: ~p"/")
        {:error, reason} -> back(conn, org, reason)
      end
    end
  end

  def close(conn, %{"slug" => slug}) do
    with {:ok, org, _role} <- member(conn, slug) do
      case Orgs.close(account(conn), org.id) do
        {:ok, org} -> conn |> saved([org.id]) |> redirect(to: ~p"/")
        {:error, reason} -> back(conn, org, reason)
      end
    end
  end

  # A link is shown on the page it was made from, once, and never sent in a
  # URL: the page is not kept by the browser.
  def invite(conn, %{"slug" => slug} = params) do
    with {:ok, org, role} <- member(conn, slug) do
      case Invites.create(account(conn), org.id, params["email"]) do
        {:ok, %{email: nil}, token} ->
          link = SixnetAccountsWeb.Endpoint.url() <> "/invites#t=" <> token
          conn |> put_flash(:info, "Link made.") |> page(org, role, link)

        {:ok, _invite, _token} ->
          conn |> put_flash(:info, "Invitation sent.") |> redirect(to: ~p"/orgs/#{org.slug}")

        {:error, reason} ->
          back(conn, org, reason)
      end
    end
  end

  def revoke_invite(conn, %{"slug" => slug, "id" => id}) do
    change(conn, slug, &Invites.revoke(account(conn), &1.id, id))
  end

  defp change(conn, slug, fun) do
    with {:ok, org, _role} <- member(conn, slug) do
      case fun.(org) do
        {:ok, changed} -> conn |> saved([org.id]) |> redirect(to: ~p"/orgs/#{changed.slug}")
        {:error, reason} -> back(conn, org, reason)
      end
    end
  end

  defp saved(conn, lanes) do
    case Control.deliver(lanes) do
      :in_force -> put_flash(conn, :info, "Saved.")
      :taking_effect -> put_flash(conn, :info, "Saved, taking effect.")
    end
  end

  defp back(conn, org, reason) do
    conn |> put_flash(:error, OrgHTML.problem(reason)) |> redirect(to: ~p"/orgs/#{org.slug}")
  end

  defp member(conn, slug) do
    case Orgs.for_member(account(conn), slug) do
      {:ok, org, role} -> {:ok, org, role}
      {:error, :not_found} -> not_found(conn)
    end
  end

  defp not_found(conn) do
    conn
    |> put_status(404)
    |> put_view(SixnetAccountsWeb.ErrorHTML)
    |> put_root_layout(false)
    |> render("404.html")
  end

  defp account(conn), do: conn.assigns.session.account
end
