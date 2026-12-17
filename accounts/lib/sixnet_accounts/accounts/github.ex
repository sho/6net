defmodule SixnetAccounts.Accounts.GitHub do
  @moduledoc """
  GitHub OAuth sign-in, explicit connecting and disconnecting.

  Enforces the section 2 anti-takeover rules:

    * A matching email address never connects GitHub to an existing account.
    * Signing in checks whether the numeric GitHub user id is already connected
      before reading any email addresses from GitHub.
    * An unverified primary email is refused identically whether or not an
      account holds that address.
    * Connecting and disconnecting require a sign-in within the last 10 minutes.
      Connecting is accepted only in the same live session that started it.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.GitHub.Client
  alias SixnetAccounts.Accounts.GitHubIdentity
  alias SixnetAccounts.Accounts.OAuthState
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Email
  alias SixnetAccounts.Mailer
  alias SixnetAccounts.RateLimit
  alias SixnetAccounts.Repo
  alias SixnetAccounts.SecretToken

  @state_minutes 10
  @max_code_bytes 512

  @doc "Validates GitHub OAuth configuration at startup."
  @spec check!() :: :ok
  def check!, do: Client.check!()

  @doc "Whether GitHub OAuth is configured and enabled."
  @spec enabled?() :: boolean()
  def enabled?, do: Client.enabled?()

  @doc "The account's connected GitHub identity, or `nil`."
  @spec identity(Account.t()) :: GitHubIdentity.t() | nil
  def identity(%Account{id: id}), do: Repo.get_by(GitHubIdentity, account_id: id)

  @doc "Starts a GitHub sign-in flow bound to `browser_hash`."
  @spec start_sign_in(binary(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :disabled}
  def start_sign_in(browser_hash, return_to, redirect_uri)
      when is_binary(browser_hash) and is_binary(return_to) and is_binary(redirect_uri) do
    if enabled?() do
      {state, state_hash} = SecretToken.new()
      pkce_verifier = new_pkce_verifier()
      now = DateTime.utc_now()

      Repo.insert!(%OAuthState{
        state_hash: state_hash,
        purpose: "sign_in",
        browser_hash: browser_hash,
        return_to: return_to,
        pkce_verifier: pkce_verifier,
        expires_at: DateTime.add(now, @state_minutes, :minute)
      })

      {:ok, Client.authorize_url(state, pkce_verifier, redirect_uri)}
    else
      {:error, :disabled}
    end
  end

  @doc """
  Starts connecting GitHub to the signed-in account. Requires a fresh sign-in
  within the last 10 minutes.
  """
  @spec start_connect(Session.t(), binary(), String.t()) ::
          {:ok, String.t()}
          | {:error, :disabled | :reauth_required | :account_closed | :session_mismatch}
  def start_connect(%Session{} = session, browser_hash, redirect_uri)
      when is_binary(browser_hash) and is_binary(redirect_uri) do
    cond do
      not enabled?() ->
        {:error, :disabled}

      not Accounts.fresh_session?(session) ->
        {:error, :reauth_required}

      true ->
        {state, state_hash} = SecretToken.new()
        pkce_verifier = new_pkce_verifier()
        now = DateTime.utc_now()

        Repo.transact(fn ->
          with {:ok, account} <- Accounts.lock_active(session.account_id),
               true <-
                 Accounts.live_session?(session.id, account.id) || {:error, :session_mismatch} do
            Repo.insert!(%OAuthState{
              state_hash: state_hash,
              purpose: "connect",
              browser_hash: browser_hash,
              account_id: account.id,
              session_id: session.id,
              return_to: "account",
              pkce_verifier: pkce_verifier,
              expires_at: DateTime.add(now, @state_minutes, :minute)
            })

            {:ok, Client.authorize_url(state, pkce_verifier, redirect_uri)}
          end
        end)
    end
  end

  @type callback_result ::
          {:ok, {:signed_in, Accounts.signed_in()}}
          | {:ok, {:connected, Account.t()}}
          | {:error,
             :disabled
             | :invalid_state
             | :invalid_code
             | :oauth_denied
             | :oauth_exchange_failed
             | :github_api_failed
             | :account_closed
             | :email_already_registered
             | :unverified_email
             | :session_mismatch
             | :github_already_linked
             | :account_already_linked}
          | RateLimit.refusal()

  @doc "Completes a GitHub OAuth callback for either sign-in or connect."
  @spec handle_callback(map(), binary() | nil, Session.t() | nil, String.t(), String.t()) ::
          callback_result()
  def handle_callback(params, browser_hash, current_session, redirect_uri, caller)
      when is_map(params) and is_binary(redirect_uri) and is_binary(caller) do
    if not enabled?() do
      {:error, :disabled}
    else
      with :ok <- RateLimit.check(:failed_attempt_by_caller, caller) do
        case process_callback(params, browser_hash, current_session, redirect_uri) do
          {:ok, _} = ok ->
            ok

          {:error, :oauth_denied} = denied ->
            denied

          {:error, reason} = err ->
            if count_failure?(reason), do: RateLimit.hit(:failed_attempt_by_caller, caller)
            err
        end
      end
    end
  end

  @doc """
  Disconnects GitHub from the account, ends every session started with GitHub,
  and emails the account. Requires a sign-in within the last 10 minutes.
  """
  @spec disconnect(Session.t()) ::
          {:ok, %{current_session_revoked: boolean()}}
          | {:error, :reauth_required | :account_closed | :session_mismatch | :not_connected}
  def disconnect(%Session{} = session) do
    if not Accounts.fresh_session?(session) do
      {:error, :reauth_required}
    else
      result =
        Repo.transact(fn ->
          with {:ok, account} <- Accounts.lock_active(session.account_id),
               true <-
                 Accounts.live_session?(session.id, account.id) || {:error, :session_mismatch} do
            case Repo.delete_all(from(g in GitHubIdentity, where: g.account_id == ^account.id)) do
              {1, _rows} ->
                Accounts.revoke_sessions_by_method(account, "github")
                {:ok, account}

              {0, _none} ->
                {:error, :not_connected}
            end
          end
        end)

      case result do
        {:ok, account} ->
          Mailer.send_github_disconnected(account.email)
          {:ok, %{current_session_revoked: session.method == "github"}}

        {:error, _reason} = err ->
          err
      end
    end
  end

  defp process_callback(params, browser_hash, current_session, redirect_uri) do
    with {:ok, oauth_state} <- consume_state(params["state"], browser_hash) do
      if present_error?(params["error"]) do
        {:error, :oauth_denied}
      else
        with {:ok, code} <- valid_code(params["code"]),
             :ok <- check_connect_session(oauth_state, current_session),
             {:ok, access_token} <-
               Client.exchange_code(code, oauth_state.pkce_verifier, redirect_uri),
             {:ok, %{id: github_user_id}} <- Client.fetch_user(access_token) do
          case oauth_state.purpose do
            "connect" ->
              connect_identity(oauth_state.account_id, oauth_state.session_id, github_user_id)

            "sign_in" ->
              complete_sign_in(github_user_id, access_token, oauth_state.return_to)
          end
        end
      end
    end
  end

  # Single atomic DELETE ... RETURNING so a state works once even under concurrent replays.
  defp consume_state(state_text, browser_hash) when is_binary(browser_hash) do
    with {:ok, state_hash} <- SecretToken.hash_of(state_text) do
      now = DateTime.utc_now()

      query =
        from(s in OAuthState,
          where:
            s.state_hash == ^state_hash and
              s.browser_hash == ^browser_hash and
              s.expires_at > ^now,
          select: s
        )

      case Repo.delete_all(query) do
        {1, [oauth_state]} -> {:ok, oauth_state}
        {0, _none} -> {:error, :invalid_state}
      end
    else
      :error -> {:error, :invalid_state}
    end
  end

  defp consume_state(_state_text, _browser_hash), do: {:error, :invalid_state}

  defp valid_code(code)
       when is_binary(code) and code != "" and byte_size(code) <= @max_code_bytes,
       do: {:ok, code}

  defp valid_code(_other), do: {:error, :invalid_code}

  defp present_error?(error), do: is_binary(error) and error != ""

  defp check_connect_session(%OAuthState{purpose: "sign_in"}, _current_session), do: :ok

  defp check_connect_session(
         %OAuthState{purpose: "connect", account_id: account_id, session_id: session_id},
         %Session{id: session_id, account_id: account_id}
       ),
       do: :ok

  defp check_connect_session(%OAuthState{purpose: "connect"}, _current_session),
    do: {:error, :session_mismatch}

  defp connect_identity(account_id, session_id, github_user_id) do
    result =
      Repo.transact(fn ->
        with {:ok, account} <- Accounts.lock_active(account_id),
             true <- Accounts.live_session?(session_id, account.id) || {:error, :session_mismatch} do
          %GitHubIdentity{}
          |> Changeset.change(account_id: account.id, github_user_id: github_user_id)
          |> Changeset.unique_constraint(:github_user_id,
            name: :github_identities_github_user_id_index
          )
          |> Changeset.unique_constraint(:account_id, name: :github_identities_account_id_index)
          |> Repo.insert()
          |> case do
            {:ok, _identity} ->
              {:ok, account}

            {:error, changeset} ->
              {:error, constraint_reason(changeset)}
          end
        end
      end)

    case result do
      {:ok, account} ->
        Mailer.send_github_connected(account.email)
        {:ok, {:connected, account}}

      {:error, _reason} = err ->
        err
    end
  end

  defp constraint_reason(changeset) do
    cond do
      Keyword.has_key?(changeset.errors, :github_user_id) -> :github_already_linked
      Keyword.has_key?(changeset.errors, :account_id) -> :account_already_linked
      true -> :github_already_linked
    end
  end

  defp complete_sign_in(github_user_id, access_token, return_to) do
    # Rule 1: if this GitHub user id is already connected, never read emails from GitHub.
    case sign_in_existing_identity(github_user_id, return_to) do
      {:ok, signed_in} ->
        {:ok, {:signed_in, signed_in}}

      {:error, :account_closed} ->
        {:error, :account_closed}

      :not_connected ->
        sign_in_unconnected(github_user_id, access_token, return_to)
    end
  end

  defp sign_in_existing_identity(github_user_id, return_to) do
    case Repo.get_by(GitHubIdentity, github_user_id: github_user_id) do
      nil ->
        :not_connected

      %GitHubIdentity{account_id: account_id} ->
        Repo.transact(fn ->
          case Accounts.lock_active(account_id) do
            {:ok, account} ->
              # Re-verify the identity still exists inside the transaction.
              if Repo.exists?(
                   from(g in GitHubIdentity,
                     where: g.account_id == ^account.id and g.github_user_id == ^github_user_id
                   )
                 ) do
                {_session, session_token} = Accounts.start_session(account, "github")
                {:ok, %{account: account, session_token: session_token, return_to: return_to}}
              else
                {:error, :not_connected}
              end

            {:error, :account_closed} ->
              {:error, :account_closed}
          end
        end)
        |> case do
          {:ok, signed_in} -> {:ok, signed_in}
          {:error, :not_connected} -> :not_connected
          {:error, :account_closed} -> {:error, :account_closed}
        end
    end
  end

  defp sign_in_unconnected(github_user_id, access_token, return_to) do
    with {:ok, emails} <- Client.fetch_emails(access_token),
         {:ok, primary_email} <- verified_primary_email(emails) do
      create_or_refuse(github_user_id, primary_email, return_to)
    end
  end

  # Rule 4: only a primary AND verified email with a valid canonical form passes.
  defp verified_primary_email(emails) do
    case Enum.find(emails, fn entry ->
           is_map(entry) and entry["primary"] == true and entry["verified"] == true
         end) do
      %{"email" => raw_email} ->
        case Email.canonical(raw_email) do
          {:ok, canonical} -> {:ok, canonical}
          :error -> {:error, :unverified_email}
        end

      _none ->
        {:error, :unverified_email}
    end
  end

  defp create_or_refuse(github_user_id, primary_email, return_to) do
    result =
      Repo.transact(fn ->
        case Repo.get_by(GitHubIdentity, github_user_id: github_user_id) do
          %GitHubIdentity{account_id: account_id} ->
            with {:ok, account} <- Accounts.lock_active(account_id) do
              {_session, session_token} = Accounts.start_session(account, "github")
              {:ok, %{account: account, session_token: session_token, return_to: return_to}}
            end

          nil ->
            # Rule 2 vs Rule 3: create only if NO account holds this address.
            case Accounts.create_account(primary_email) do
              {:ok, account} ->
                %GitHubIdentity{}
                |> Changeset.change(account_id: account.id, github_user_id: github_user_id)
                |> Changeset.unique_constraint(:github_user_id,
                  name: :github_identities_github_user_id_index
                )
                |> Repo.insert()
                |> case do
                  {:ok, _identity} ->
                    {_session, session_token} = Accounts.start_session(account, "github")
                    {:ok, %{account: account, session_token: session_token, return_to: return_to}}

                  {:error, _changeset} ->
                    {:error, :retry_existing}
                end

              {:error, :email_taken} ->
                {:error, :email_already_registered}
            end
        end
      end)

    case result do
      {:ok, signed_in} ->
        {:ok, {:signed_in, signed_in}}

      {:error, :retry_existing} ->
        case sign_in_existing_identity(github_user_id, return_to) do
          {:ok, signed_in} -> {:ok, {:signed_in, signed_in}}
          {:error, :account_closed} -> {:error, :account_closed}
          :not_connected -> {:error, :github_already_linked}
        end

      {:error, _reason} = err ->
        err
    end
  end

  defp count_failure?(:account_closed), do: false
  defp count_failure?(_reason), do: true

  defp new_pkce_verifier do
    :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
  end
end
