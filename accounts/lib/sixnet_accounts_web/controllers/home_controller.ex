defmodule SixnetAccountsWeb.HomeController do
  @moduledoc "The first page after signing in: the person's own organisation."

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Orgs

  def show(conn, _params) do
    org = Orgs.personal(conn.assigns.session.account)
    render(conn, :show, title: "Your network", org: org, status: Orgs.network_status(org))
  end
end
