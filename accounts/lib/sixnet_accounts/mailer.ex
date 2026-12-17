defmodule SixnetAccounts.Mailer do
  @moduledoc """
  The mail this service sends.

  A sign-in link is sent after its request has been answered, so the answer
  takes as long whoever is asking about whatever address. The link is nowhere
  but in the mail, so one that could not be sent is gone and has to be asked
  for again: the failure is logged, without the address.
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

    mail =
      new()
      |> to(address)
      |> subject("Sign in to 6net")
      |> text_body("""
      Open this link to sign in to 6net:

      #{url}

      It works once, and for #{Accounts.link_minutes()} minutes. If you did not ask for it, \
      ignore this mail: nobody can sign in without the link.
      """)

    enqueue(mail, "sign-in mail")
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
    |> enqueue("notice mail")
  end

  defp enqueue(mail, label) do
    {:ok, _pid} =
      Task.Supervisor.start_child(SixnetAccounts.TaskSupervisor, fn -> send_now(mail, label) end)

    :ok
  end

  defp send_now(mail, label) do
    config = Application.fetch_env!(:sixnet_accounts, __MODULE__)

    case mail |> from(sender(config[:from])) |> deliver(Smtp.options(config[:smtp_url])) do
      {:ok, _sent} -> :ok
      {:error, reason} -> Logger.error("a #{label} was not sent: #{kind(reason)}")
    end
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
