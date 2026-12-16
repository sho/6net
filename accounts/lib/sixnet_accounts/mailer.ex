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

    {:ok, _pid} =
      Task.Supervisor.start_child(SixnetAccounts.TaskSupervisor, fn -> send_now(mail) end)

    :ok
  end

  defp send_now(mail) do
    config = Application.fetch_env!(:sixnet_accounts, __MODULE__)

    case mail |> from(sender(config[:from])) |> deliver(Smtp.options(config[:smtp_url])) do
      {:ok, _sent} -> :ok
      {:error, reason} -> Logger.error("a sign-in mail was not sent: #{kind(reason)}")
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
