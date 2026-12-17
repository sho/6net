defmodule SixnetAccounts.MailerCrashTest do
  @moduledoc """
  A mail is sent in a process of its own. Whatever goes wrong there must not
  print the mail, which holds an address and a link, in a crash report.
  """

  # Not async: it changes the mailer's settings.
  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Mailer

  defmodule Raises do
    use Swoosh.Adapter

    @impl Swoosh.Adapter
    def deliver(email, _config), do: raise("cannot send #{inspect(email)}")
  end

  defmodule Throws do
    use Swoosh.Adapter

    @impl Swoosh.Adapter
    def deliver(email, _config), do: exit({:smtp_gone, email})
  end

  defmodule Mismatches do
    use Swoosh.Adapter

    @impl Swoosh.Adapter
    def deliver(%{to: :nobody} = email, _config), do: {:ok, email}
  end

  setup do
    was = Application.fetch_env!(:sixnet_accounts, Mailer)
    on_exit(fn -> Application.put_env(:sixnet_accounts, Mailer, was) end)
    %{was: was}
  end

  defp sent_with(adapter, was, send) do
    Application.put_env(:sixnet_accounts, Mailer, Keyword.put(was, :adapter, adapter))

    capture_log(fn ->
      send.()
      wait_for_mail()
      # A crash report is written after the process has gone.
      Process.sleep(50)
    end)
  end

  defp wait_for_mail(tries \\ 100) do
    case Task.Supervisor.children(SixnetAccounts.TaskSupervisor) do
      [] -> :ok
      _sending when tries > 0 -> Process.sleep(10) && wait_for_mail(tries - 1)
      _stuck -> flunk("the mail is still being sent")
    end
  end

  test "an exception, an exit or a bad match is logged by its kind alone", %{was: was} do
    for {adapter, kind} <- [
          {Raises, "RuntimeError was raised"},
          {Throws, "exit"},
          {Mismatches, "FunctionClauseError was raised"}
        ] do
      for {send, what} <- [
            {fn -> Mailer.send_sign_in_link("sign-in-secret", "ada@example.com") end,
             "a sign-in mail"},
            {fn -> Mailer.send_invite("invite-secret", "ada@example.com", "Acme", "bob") end,
             "an invitation mail"},
            {fn -> Mailer.send_device_joined("ada@example.com", "laptop") end, "a device mail"}
          ] do
        log = sent_with(adapter, was, send)
        assert log =~ "#{what} was not sent: #{kind}", "#{inspect(adapter)}: #{log}"
        refute log =~ "ada@example.com"
        refute log =~ "secret"
        refute log =~ "Swoosh.Email"
        refute log =~ "crash"
      end
    end
  end
end
