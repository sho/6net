defmodule SixnetAccountsWeb.InspectionController do
  @moduledoc """
  Three pages that say how an organisation's network is doing: whether one
  device may reach another, for an owner and for a member with a device of
  theirs in the question, and the refused connections and the activity, for
  its owners. Who may see which is `SixnetAccounts.Orgs.Inspection`'s to say,
  and none of them changes anything.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Inspection
  alias SixnetAccountsWeb.InspectionHTML

  @asked ~w(from to port proto)

  # How many refused connections a page shows.
  @refusals 100

  def check(conn, %{"slug" => slug} = params) do
    case Orgs.for_member(account(conn), slug) do
      {:ok, org, role} ->
        devices = Orgs.devices(org)
        {status, result} = answer(account(conn), org, devices, params)

        conn
        |> put_status(status)
        |> retry_after(result)
        |> render(:check,
          title: "Check access · #{org.name}",
          org: org,
          role: role,
          devices: devices,
          may_ask?: Inspection.may_ask?(account(conn), role, devices),
          asked: Map.new(@asked, &{&1, text(params[&1])}),
          result: result
        )

      {:error, :not_found} ->
        not_found(conn)
    end
  end

  # The page as it is opened asks nothing.
  defp answer(account, org, devices, params) do
    if Enum.any?(@asked, &is_map_key(params, &1)) do
      with {:ok, question} <- Inspection.question(devices, params),
           {:ok, checked} <- Inspection.check(account, org.slug, question) do
        {200, {:ok, Map.merge(question, checked)}}
      else
        {:error, reason} when reason in [:not_ready, :retry, :org_not_ready] ->
          {503, {:error, reason}}

        {:error, {:rate_limited, _seconds} = reason} ->
          {429, {:error, reason}}

        {:error, reason} ->
          {422, {:error, reason}}
      end
    else
      {200, nil}
    end
  end

  defp retry_after(conn, {:error, {:rate_limited, seconds}}),
    do: put_resp_header(conn, "retry-after", to_string(seconds))

  defp retry_after(conn, _result), do: conn

  defp text(value) when is_binary(value), do: value
  defp text(_other), do: ""

  def refusals(conn, %{"slug" => slug}) do
    case Inspection.refusals(account(conn), slug) do
      {:ok, org, refusals} ->
        {newest, rest} = Enum.split(refusals, @refusals)

        render(conn, :refusals,
          title: "Refused connections · #{org.name}",
          org: org,
          refusals: newest,
          more?: rest != []
        )

      {:error, reason} ->
        refused(conn, slug, reason)
    end
  end

  def activity(conn, %{"slug" => slug} = params) do
    case Inspection.activity(account(conn), slug, params["before"]) do
      {:ok, org, page} ->
        render(conn, :activity,
          title: "Activity · #{org.name}",
          org: org,
          events: page.events,
          older: page.older,
          first?: page.first?
        )

      {:error, reason} ->
        refused(conn, slug, reason)
    end
  end

  # Somebody who is not a member is told there is nothing here.
  defp refused(conn, _slug, :not_found), do: not_found(conn)

  defp refused(conn, slug, reason) do
    conn |> put_flash(:error, InspectionHTML.problem(reason)) |> redirect(to: ~p"/orgs/#{slug}")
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
