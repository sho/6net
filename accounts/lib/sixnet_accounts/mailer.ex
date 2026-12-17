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
