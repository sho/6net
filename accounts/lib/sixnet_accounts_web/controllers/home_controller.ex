defmodule SixnetAccountsWeb.HomeController do
  @moduledoc "The first page after signing in: the person's organisations and devices."

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Orgs

  def show(conn, _params) do
    account = conn.assigns.session.account
    org = Orgs.personal(account)

    shared =
      for {org, role} <- Orgs.list(account), not org.personal do
        %{org: org, role: role, status: Orgs.network_status(org)}
      end

    render(conn, :show,
      title: "Your network",
      org: org,
      status: Orgs.network_status(org),
      shared: shared,
      devices: Devices.list(account)
    )
  end
end
