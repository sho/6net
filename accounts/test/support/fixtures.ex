defmodule SixnetAccounts.Fixtures do
  @moduledoc "Records that tests start from, made through the same doors as in use."

  import Ecto.Query, only: [from: 2]
  import ExUnit.Assertions

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.EnrolmentHold
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Cli.Tokens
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

  @doc "A web session of the account's, as signing in starts one."
  def session!(%Account{} = account) do
    {:ok, session} =
      Repo.transact(fn ->
        {session, _text} = Accounts.start_session(account, "email")
        {:ok, session}
      end)

    session
  end

  @device_grant "urn:ietf:params:oauth:grant-type:device_code"
  def device_grant, do: @device_grant

  @doc "Starts a CLI login, as `6net login` does."
  def start_login!(params \\ %{}) do
    {:ok, started} =
      DeviceAuth.start(
        Map.merge(%{"client_id" => "6net-cli", "device_label" => "laptop"}, params),
        unique_caller()
      )

    started
  end

  @doc "The CLI's poll for the login's token."
  def poll(%{device_code: code}),
    do:
      DeviceAuth.poll(%{
        "grant_type" => @device_grant,
        "client_id" => "6net-cli",
        "device_code" => code
      })

  @doc """
  A CLI login the account approved and the CLI picked up, and the job it
  queued to tell the control API of its device run: the token's text, and
  its row.
  """
  def cli_login!(%Account{} = account, params \\ %{}) do
    {:ok, %{access_token: text}} = account |> approved_login!(params) |> poll()
    sign_in_jobs!()
    {:ok, token, _account} = Tokens.authenticate("Bearer " <> text)
    {text, token}
  end

  @doc "A CLI login the account approved, for the CLI to pick up with `poll/1`."
  def approved_login!(%Account{} = account, params \\ %{}) do
    started = start_login!(params)
    {:ok, authorization} = DeviceAuth.claim(account, started.user_code)
    {:ok, _approved} = DeviceAuth.decide(session!(account), authorization.id, :approve)
    started
  end

  @doc """
  Runs the jobs that logins have queued, as the `sign_ins` queue would, and
  answers Oban's count of them. `with_scheduled: true` also runs one that
  put itself off.
  """
  def sign_in_jobs!(opts \\ []), do: Oban.drain_queue([queue: :sign_ins] ++ opts)

  @doc """
  A device of the account's. Its sign-in lapses in 180 days and the control
  API has confirmed that, unless `fields` say otherwise.
  """
  def device!(account, fields \\ []) do
    device =
      Repo.insert!(
        struct!(
          %Device{
            node_id: UUIDv7.generate(),
            account_id: account.id,
            name: "laptop",
            first_seen_at: DateTime.utc_now(),
            sign_in_expires_at: DateTime.add(DateTime.utc_now(), 180, :day)
          },
          fields
        )
      )

    # A null is not written by an insert, and the column's default is `set`.
    send = fields[:sign_in_expiry_send]

    Repo.update_all(from(d in Device, where: d.node_id == ^device.node_id),
      set: [sign_in_expiry_send: send]
    )

    %{device | sign_in_expiry_send: send}
  end

  @doc """
  A window in which the account's enrolling is held, beside any it has:
  what ending a CLI token with a key out writes.
  """
  def hold!(%Account{id: id} = account, from, until, fields \\ []) do
    Repo.insert!(
      struct!(%EnrolmentHold{account_id: id, held_from: from, held_until: until}, fields)
    )

    account
  end

  @doc "The account's holds, the earliest first."
  def holds(%Account{id: id}) do
    Repo.all(
      from(h in EnrolmentHold,
        where: h.account_id == ^id,
        order_by: [h.held_from, h.inserted_at, h.id]
      )
    )
  end

  @doc "Takes every hold off the account."
  def unhold!(%Account{id: id} = account) do
    Repo.delete_all(from(h in EnrolmentHold, where: h.account_id == ^id))
    account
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
