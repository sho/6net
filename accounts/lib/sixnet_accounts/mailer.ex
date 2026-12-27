defmodule SixnetAccounts.Mailer do
  @moduledoc """
  The mail this service sends.

  A mail is sent after its request has been answered, so the answer takes as
  long whoever is asking about whatever address. A link is nowhere but in its
  mail, so one that could not be sent is gone and has to be asked for again:
  the failure is logged, without the address or the link.
  """

  use Swoosh.Mailer, otp_app: :sixnet_accounts

  import Swoosh.Email

  require Logger

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Mailer.Smtp

  @doc "Sends the link that holds `token`."
  @spec send_sign_in_link(String.t(), String.t()) :: :ok
  def send_sign_in_link(token, address) do
    # In the fragment, which a browser sends to nobody.
    url = SixnetAccountsWeb.Endpoint.url() <> "/login/email#t=" <> token

    new()
    |> to(address)
    |> subject("Sign in to 6net")
    |> text_body("""
    Open this link to sign in to 6net:

    #{url}

    It works once, and for #{Accounts.link_minutes()} minutes. If you did not ask for it, \
    ignore this mail: nobody can sign in without the link.
    """)
    |> send_later("a sign-in mail")
  end

  @doc """
  Sends an invitation to an organisation. Its name may be in a mail, and
  cannot break a line. Who sent it is the inviter's label.
  """
  @spec send_invite(String.t(), String.t(), String.t(), String.t() | nil) :: :ok
  def send_invite(token, address, org_name, inviter) do
    url = SixnetAccountsWeb.Endpoint.url() <> "/invites#t=" <> token
    who = if inviter, do: "#{inviter} has", else: "You have been"

    new()
    |> to(address)
    |> subject("An invitation to #{org_name} on 6net")
    |> text_body("""
    #{who} invited you to #{org_name} on 6net.

    Open this link to accept it:

    #{url}

    Sign in as #{address} to accept: nobody else can. It works once, and for \
    #{SixnetAccounts.Orgs.Invites.days()} days. If you do not want to join, ignore this mail.
    """)
    |> send_later("an invitation mail")
  end

  @doc "Tells a person that a device of theirs has joined 6net."
  @spec send_device_joined(String.t(), String.t() | nil) :: :ok
  def send_device_joined(address, device) do
    device = if device in [nil, ""], do: "A device", else: device

    new()
    |> to(address)
    |> subject("#{device} joined 6net")
    |> text_body("""
    #{device} joined 6net as one of your devices.

    If it was not you, remove it from your account page, and sign out everywhere:

    #{SixnetAccountsWeb.Endpoint.url()}/
    """)
    |> send_later("a device mail")
  end

  @doc """
  Tells a person that a device of theirs is being removed, because it joined
  while their enrolling was held after a CLI login was ended. It may have
  been their own login on another device.

  It is sent when the removal is asked for, which is before the control API
  has carried it out, so it says what is being done and not that it is done.
  """
  @spec send_device_removed_while_held(String.t(), String.t() | nil) :: :ok
  def send_device_removed_while_held(address, device) do
    device = if device in [nil, ""], do: "A device", else: device

    new()
    |> to(address)
    |> subject("#{device} is being removed from 6net")
    |> text_body("""
    #{device} joined 6net as one of your devices, and we are removing it.

    It joined within ten minutes of a 6net login being ended, by signing out \
    everywhere or ending a CLI token, while the key that login was given could \
    still be used. We cannot tell which login a device came from, so it is \
    being removed. That usually takes a few seconds. Your devices page shows \
    it until it has gone.

    If it was yours, run 6net login on it again once it has gone. If it was \
    not, nothing more needs doing.

    #{SixnetAccountsWeb.Endpoint.url()}/
    """)
    |> send_later("a device mail")
  end

  @doc "Tells the account that GitHub was connected."
  @spec send_github_connected(String.t()) :: :ok
  def send_github_connected(address) do
    send_notice(
      address,
      "GitHub connected to your 6net account",
      """
      A GitHub account was connected to your 6net account.

      If you did not do this, sign in to your account page, disconnect GitHub \
      and sign out everywhere.
      """
    )
  end

  @doc "Tells the account that GitHub was disconnected."
  @spec send_github_disconnected(String.t()) :: :ok
  def send_github_disconnected(address) do
    send_notice(
      address,
      "GitHub disconnected from your 6net account",
      """
      GitHub was disconnected from your 6net account, and any sessions started \
      with GitHub were signed out.

      If you did not do this, sign in to your account page and sign out everywhere.
      """
    )
  end

  @doc "Tells the account that a passkey was added."
  @spec send_passkey_added(String.t(), String.t()) :: :ok
  def send_passkey_added(address, passkey_name) do
    send_notice(
      address,
      "Passkey added to your 6net account",
      """
      A passkey named "#{passkey_name}" was added to your 6net account.

      If you did not do this, sign in to your account page, remove the passkey \
      and sign out everywhere.
      """
    )
  end

  @doc "Tells the account that a passkey was removed."
  @spec send_passkey_removed(String.t(), String.t()) :: :ok
  def send_passkey_removed(address, passkey_name) do
    send_notice(
      address,
      "Passkey removed from your 6net account",
      """
      The passkey named "#{passkey_name}" was removed from your 6net account.

      If you did not do this, sign in to your account page and sign out everywhere.
      """
    )
  end

  @doc "Tells the account that a passkey sign-in was refused because its counter did not rise."
  @spec send_passkey_counter_alert(String.t(), String.t(), boolean()) :: :ok
  def send_passkey_counter_alert(address, passkey_name, suspended?) do
    detail =
      if suspended? do
        """
        This happened three times in 24 hours, so the passkey "#{passkey_name}" has been \
        suspended. Sign in another way to review or remove it.
        """
      else
        """
        The passkey "#{passkey_name}" still works if two sign-ins arrived out of order. \
        If you did not try to sign in, sign in to your account page, remove this passkey \
        and sign out everywhere.
        """
      end

    send_notice(
      address,
      if(suspended?,
        do: "Passkey suspended on your 6net account",
        else: "Passkey sign-in refused on your 6net account"
      ),
      """
      A sign-in using your passkey "#{passkey_name}" was refused because its sign-in \
      counter did not increase.

      #{detail}
      """
    )
  end

  defp send_notice(address, subject, body) do
    new()
    |> to(address)
    |> subject(subject)
    |> text_body(body)
    |> send_later("a notice mail")
  end

  # After the request has been answered, in a process of its own. Whatever
  # happens there is caught: a crash report would print the mail, and with it
  # the address and the link.
  defp send_later(mail, what) do
    {:ok, _pid} =
      Task.Supervisor.start_child(SixnetAccounts.TaskSupervisor, fn -> send_now(mail, what) end)

    :ok
  end

  @doc false
  # Public for its test, which shows that nothing in a mail reaches the log.
  def send_now(mail, what) do
    config = Application.fetch_env!(:sixnet_accounts, __MODULE__)

    case mail |> from(sender(config[:from])) |> deliver(Smtp.options(config[:smtp_url])) do
      {:ok, _sent} -> :ok
      {:error, reason} -> Logger.error("#{what} was not sent: #{kind(reason)}")
    end
  rescue
    error -> Logger.error("#{what} was not sent: #{inspect(error.__struct__)} was raised")
  catch
    kind, _reason -> Logger.error("#{what} was not sent: #{kind}")
  end

  @doc """
  What went wrong, for the log: the kind of failure and the server's status
  code, without its own words, which can repeat the address.
  """
  @spec kind(term()) :: String.t()
  def kind({gave_up, {failure, _host, detail}}) when is_atom(gave_up) and is_atom(failure),
    do: "#{failure}, #{detail(detail)}"

  def kind({failure, _rest}) when is_atom(failure), do: Atom.to_string(failure)
  def kind(reason) when is_atom(reason), do: Atom.to_string(reason)
  def kind(_reason), do: "unknown"

  defp detail(<<code::binary-size(3), _words::binary>>) do
    if code =~ ~r/\A[2-5][0-9]{2}\z/, do: code, else: "no status code"
  end

  defp detail({:error, reason}) when is_atom(reason), do: reason
  defp detail(reason) when is_atom(reason), do: reason
  defp detail(_detail), do: "no status code"

  # "6net <login@6net.io>", or the address alone.
  defp sender(text) do
    case Regex.run(~r/\A\s*(.*?)\s*<([^<>]+)>\s*\z/, text) do
      [_all, name, address] -> {name, address}
      nil -> String.trim(text)
    end
  end
end
