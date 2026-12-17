defmodule SixnetAccounts.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # A setting that cannot be read stops the start, and not each sign-in.
    :ok = SixnetAccountsWeb.ClientAddress.check!()
    :ok = SixnetAccounts.Accounts.GitHub.check!()
    :ok = SixnetAccounts.Accounts.Passkeys.check!()
    mailer = Application.fetch_env!(:sixnet_accounts, SixnetAccounts.Mailer)
    _options = SixnetAccounts.Mailer.Smtp.options(mailer[:smtp_url])

    children = [
      SixnetAccounts.Repo,
      {Task.Supervisor, name: SixnetAccounts.TaskSupervisor},
      %{
        id: SixnetAccounts.Control.State,
        start: {SixnetAccounts.Control.State, :check_at_start, []}
      },
      {Oban, Application.fetch_env!(:sixnet_accounts, Oban)},
      SixnetAccounts.Control.EventsConsumer,
      SixnetAccountsWeb.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: SixnetAccounts.Supervisor)
  end

  @impl true
  def config_change(changed, _new, removed) do
    SixnetAccountsWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
