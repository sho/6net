defmodule SixnetAccounts.Fixtures do
  @moduledoc "Records that tests start from, made through the same doors as in use."

  import ExUnit.Assertions

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Share
  alias SixnetAccounts.Repo

  def unique_email, do: "person-#{System.unique_integer([:positive])}@example.com"
  def unique_caller, do: "caller-#{System.unique_integer([:positive])}"

  @doc "Asks for a sign-in link and returns the token in the mail."
  def link!(email, return_to \\ "home") do
    :ok = Accounts.request_link(email, return_to, unique_caller())
    token_from_mail!()
  end

  @doc "The token in the next sign-in mail this test was sent."
  def token_from_mail! do
    assert_receive {:email, %{subject: "Sign in to 6net"} = mail}, 1_000
    [_all, token] = Regex.run(~r{/login/email#t=([\w-]+)\s}, mail.text_body)
    token
  end

  @doc "An account, signed up by email."
  def account!(email \\ unique_email()) do
    {:ok, %{account: account}} = Accounts.sign_in_with_link(link!(email), unique_caller())
    account
  end

  def state!(account, state), do: account |> Ecto.Changeset.change(state: state) |> Repo.update!()

  @doc "An account and its personal organisation, whose network has been asked for."
  def networked! do
    account = account!()
    {account, request_network!(account)}
  end

  def request_network!(%Account{} = account) do
    {:ok, org} = Repo.transact(fn -> Orgs.request_network(account) end)
    org
  end

  @doc "Writes one command, as a change would."
  def command!(fun) do
    {:ok, command} = Repo.transact(fn -> {:ok, fun.()} end)
    command
  end

  def add!(org, account),
    do: command!(fn -> Commands.add_member(org, account, Commands.actor(account)) end)

  def remove!(org, account),
    do: command!(fn -> Commands.remove_member(org, account.id, Commands.actor(account)) end)

  @doc "Puts a person in an organisation, here only."
  def membership!(org, account, fields \\ []) do
    Repo.insert!(
      struct!(%Membership{org_id: org.id, account_id: account.id, role: :member}, fields)
    )
  end

  def device!(account, fields \\ []) do
    Repo.insert!(
      struct!(
        %Device{
          node_id: UUIDv7.generate(),
          account_id: account.id,
          name: "laptop",
          first_seen_at: DateTime.utc_now()
        },
        fields
      )
    )
  end

  def share!(org, account, fields \\ []) do
    Repo.insert!(
      struct!(
        %Share{
          org_id: org.id,
          account_id: account.id,
          node_id: UUIDv7.generate(),
          port: 22,
          kind: "ssh"
        },
        fields
      )
    )
  end
end
