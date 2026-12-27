defmodule SixnetAccountsWeb.DeviceController do
  @moduledoc """
  `/device`: approving a `6net login`.

  The person signs in, enters the code the terminal shows, and is shown the
  code, the device's label and the address the login came from, with
  "Does your terminal show this code?" and Approve or Deny. Each is a POST
  with a form token, in a live session of the account that entered the code.

  A code in the link (`?user_code=`) only fills the form in. One that arrives
  before signing in is kept in this browser's session, which is encrypted, and
  not in `return_to` or a mail.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccountsWeb.SignedIn

  def new(conn, params) do
    code = params["user_code"]
    conn = if is_binary(code), do: SignedIn.hold_user_code(conn, code), else: conn

    if conn.assigns.session do
      render(conn, :enter,
        title: "Approve a 6net login",
        code: shown(SignedIn.held_user_code(conn)),
        problem: nil
      )
    else
      redirect(conn, to: ~p"/login?#{[return_to: "device"]}")
    end
  end

  def claim(conn, params) do
    %{account: account} = conn.assigns.session

    case DeviceAuth.claim(account, params["user_code"]) do
      {:ok, authorization} ->
        case DeviceAuth.waiting(account, authorization.id) do
          {:ok, waiting} ->
            conn
            |> SignedIn.drop_user_code()
            |> render(:confirm,
              title: "Does your terminal show this code?",
              authorization: waiting.authorization,
              code: DeviceAuth.show(waiting.authorization.user_code),
              known_device: waiting.known_device,
              joined_elsewhere: waiting.joined_elsewhere
            )

          # It expired, or was decided, since it was claimed a moment ago.
          {:error, :not_found} ->
            conn |> SignedIn.drop_user_code() |> gone()
        end

      {:error, :invalid_code} ->
        conn
        |> put_status(422)
        |> render(:enter,
          title: "Approve a 6net login",
          code: nil,
          problem:
            "That code does not work. Check it against your terminal, or run 6net login again."
        )

      {:error, {:rate_limited, seconds}} ->
        too_many(conn, seconds)

      {:error, :too_many_guesses} ->
        too_many(conn, 600)

      {:error, :account_closed} ->
        problem(conn, 403, "This account is closed.", "It cannot approve a login.")
    end
  end

  def approve(conn, params), do: decide(conn, params, :approve)
  def deny(conn, params), do: decide(conn, params, :deny)

  defp decide(conn, params, decision) do
    case DeviceAuth.decide(conn.assigns.session, params["id"], decision) do
      {:ok, authorization} ->
        {title, detail} =
          case decision do
            :approve ->
              {"Approved",
               "Go back to your terminal: #{authorization.device_label} is signing in."}

            :deny ->
              {"Denied",
               "Nothing was signed in. If you did not start this login, you need do nothing more."}
          end

        render(conn, :done, title: title, detail: detail)

      {:error, :not_found} ->
        gone(conn)

      {:error, :account_closed} ->
        problem(conn, 403, "This account is closed.", "It cannot approve a login.")
    end
  end

  defp shown(nil), do: nil

  defp shown(code) do
    case DeviceAuth.normal_code(code) do
      {:ok, code} -> DeviceAuth.show(code)
      :error -> nil
    end
  end

  defp gone(conn) do
    problem(
      conn,
      410,
      "This login does not work any more.",
      "It was decided already, or it expired after #{div(DeviceAuth.expires_in(), 60)} minutes. Run 6net login again."
    )
  end

  defp too_many(conn, seconds) do
    conn
    |> put_resp_header("retry-after", to_string(seconds))
    |> problem(
      429,
      "Too many wrong codes.",
      "Try again in #{max(ceil(seconds / 60), 1)} minutes."
    )
  end

  defp problem(conn, status, title, detail) do
    conn |> put_status(status) |> render(:problem, title: title, detail: detail)
  end
end
