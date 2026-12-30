defmodule SixnetAccountsWeb.InviteController do
  @moduledoc """
  Accepting an invitation.

  The link is `/invites#t=<token>`. Its token is in the fragment, which the
  browser sends to nobody, and opening it only shows a page. The page's form
  hands the token to this browser's session (`hold/2`), which is encrypted,
  and the person signs in if they have not. Then a page says what the
  invitation is for (`confirm/2`), and only its form accepts it (`accept/2`).
  So neither a mail scanner nor anything else that opens links uses one up.

  That page also asks which of the person's devices come in with them. What they
  say is done before they join (`SixnetAccounts.Cli.Absences.before_joining/3`).
  If it cannot be, or their devices are no longer those the page showed, they
  have not joined, and the page is shown again with what they chose.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Cli.Absences
  alias SixnetAccounts.Control
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccountsWeb.ClientAddress
  alias SixnetAccountsWeb.InviteHTML
  alias SixnetAccountsWeb.SignedIn

  def link(conn, _params), do: render(conn, :link, title: "An invitation")

  def hold(conn, %{"token" => token}) when is_binary(token) and byte_size(token) <= 100 do
    conn = SignedIn.hold_invite(conn, token)

    if conn.assigns.session,
      do: redirect(conn, to: ~p"/invites/confirm"),
      else: redirect(conn, to: ~p"/login?#{[return_to: "invites"]}")
  end

  def hold(conn, _params), do: problem(conn, :invalid_invite)

  def confirm(conn, _params) do
    with {:ok, token} <- held(conn),
         {:ok, preview} <- Invites.peek(token, ClientAddress.caller(conn)) do
      ask(conn, token, preview, 200, %{said: %{}, problem: nil})
    else
      {:error, reason} -> problem(conn, reason)
    end
  end

  defp ask(conn, token, preview, status, assigns) do
    account = conn.assigns.session.account

    # Whoever could not accept it is asked nothing about their devices.
    joining =
      case Invites.open_to(account, token, ClientAddress.caller(conn)) do
        {:ok, :open, org} -> Absences.joining(account, org)
        _not_to_join -> nil
      end

    conn
    |> put_status(if(match?(%{devices: :unknown}, joining), do: 503, else: status))
    |> render(
      :confirm,
      Map.merge(assigns, %{
        title: "An invitation to #{preview.org.name}",
        preview: preview,
        joining: joining
      })
    )
  end

  def accept(conn, params) do
    account = conn.assigns.session.account
    said = said(params)

    with {:ok, token} <- held(conn),
         :ok <- choose(conn, account, token, said),
         {:ok, result, org} <- Invites.accept(account, token, ClientAddress.caller(conn)) do
      conn = SignedIn.drop_invite(conn)

      message =
        case result do
          :already_member ->
            "You are a member of #{org.name}."

          :joined ->
            case Control.deliver([org.id]) do
              :in_force -> "You joined #{org.name}."
              :taking_effect -> "You joined #{org.name}. It is taking effect."
            end
        end

      conn |> put_flash(:info, message) |> redirect(to: ~p"/orgs/#{org.slug}")
    else
      {:not_joined, reason} -> ask_again(conn, said, reason)
      {:error, {:rate_limited, _seconds}} = error -> problem(conn, elem(error, 1))
      # Another account may hold the right address: the invitation stays.
      {:error, :wrong_account} -> problem(conn, :wrong_account)
      {:error, reason} -> conn |> SignedIn.drop_invite() |> problem(reason)
    end
  end

  # Nothing is sent about a device for an invitation the account cannot accept.
  defp choose(conn, account, token, said) do
    case Invites.open_to(account, token, ClientAddress.caller(conn)) do
      {:ok, :open, org} ->
        with {:error, reason} <- Absences.before_joining(account, org, said),
             do: {:not_joined, reason}

      {:ok, :already_member, _org} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The devices as the page's form gives them back. One that it does not say
  # was none to choose for is one that was.
  defp said(%{"devices" => %{} = devices}) do
    for {node_id, %{"claim" => claim} = device} <- devices, is_binary(claim), into: %{} do
      kept_out = if device["shown"] != "no_choice", do: device["shown"] == "kept_out"
      {node_id, %{claim: claim, kept_out: kept_out, comes_in: device["in"] == "1"}}
    end
  end

  defp said(_none), do: %{}

  defp ask_again(conn, said, reason) do
    with {:ok, token} <- held(conn),
         {:ok, preview} <- Invites.peek(token, ClientAddress.caller(conn)) do
      {status, problem} = InviteHTML.not_joined(reason)
      ask(conn, token, preview, status, %{said: said, problem: problem})
    else
      {:error, reason} -> problem(conn, reason)
    end
  end

  def decline(conn, _params) do
    conn |> SignedIn.drop_invite() |> redirect(to: ~p"/")
  end

  defp held(conn) do
    case SignedIn.held_invite(conn) do
      nil -> {:error, :no_invite}
      token -> {:ok, token}
    end
  end

  defp problem(conn, {:rate_limited, seconds}) do
    conn
    |> put_resp_header("retry-after", to_string(seconds))
    |> put_status(429)
    |> render(:problem, title: "Too many tries.", detail: "Try again in an hour.")
  end

  defp problem(conn, reason) do
    {status, title, detail} = words(reason)
    conn |> put_status(status) |> render(:problem, title: title, detail: detail)
  end

  defp words(:no_invite),
    do: {404, "There is no invitation here.", "Open the link in your invitation again."}

  defp words(:invalid_invite),
    do: {404, "This invitation does not work.", "Check that you have the whole link."}

  defp words(:invite_used),
    do:
      {410, "This invitation does not work any more.",
       "It was used, or withdrawn. Ask whoever sent it for another."}

  defp words(:invite_expired),
    do:
      {410, "This invitation has expired.",
       "An invitation works for #{Invites.days()} days. Ask whoever sent it for another."}

  defp words(:wrong_account),
    do:
      {403, "This invitation is for another address.",
       "Sign out, and sign in with the address it was sent to."}

  defp words(:org_closed), do: {410, "This organisation is closed.", "Nobody can join it."}

  defp words(:org_full),
    do: {409, "This organisation is full.", "Ask an owner to make room, and try again."}

  defp words(:account_closed), do: {403, "This account is closed.", "It cannot join anything."}

  defp words(_other),
    do: {422, "This invitation does not work.", "Ask whoever sent it for another."}
end
