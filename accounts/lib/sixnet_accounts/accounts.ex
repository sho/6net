defmodule SixnetAccounts.Accounts do
  @moduledoc """
  Accounts, the email link that signs people in, and their sessions.

  Signing up and signing in are the same thing: an account is made the first
  time its address is proved. Asking for a link therefore never says whether
  the address has an account.

  Anything that adds to an account takes its row with `lock_active/1` in the
  transaction that writes. Closing an account takes the same row, so each
  addition either commits first and is seen by the closing, or is refused.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.EmailToken
  alias SixnetAccounts.Accounts.OAuthState
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Accounts.WebauthnChallenge
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Email
  alias SixnetAccounts.Mailer
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.RateLimit
  alias SixnetAccounts.Repo
  alias SixnetAccounts.SecretToken

  @link_minutes 15
  @fresh_auth_minutes 10
  @session_days 60
  @session_idle_days 14
  # How stale a session's last use may be before a request writes it again.
  @touch_seconds 300

  @doc "How long a sign-in link works, in minutes."
  def link_minutes, do: @link_minutes

  @doc "How recently a person must have signed in before changing sign-in methods, in minutes."
  def fresh_auth_minutes, do: @fresh_auth_minutes

  @doc "How long a session can last, in seconds."
  def session_seconds, do: @session_days * 86_400

  ## The email link

  @doc """
  Sends a sign-in link to an address. An earlier link to it stops working.

  `caller` is who asked, as a string that limits are counted by. `return_to`
  is the name of the page to open afterwards.
  """
  @spec request_link(term(), String.t(), String.t()) ::
          :ok | {:error, :invalid_email} | RateLimit.refusal()
  def request_link(address, return_to, caller) do
    with {:ok, email} <- canonical(address),
         :ok <- RateLimit.hit(:sign_in_mail_by_caller, caller),
         :ok <- RateLimit.hit(:sign_in_mail_to_address, email) do
      email |> replace_token(return_to, caller) |> Mailer.send_sign_in_link(email)
    end
  end

  defp canonical(address) do
    with :error <- Email.canonical(address), do: {:error, :invalid_email}
  end

  # Two requests at once take turns, so they leave one working link and not
  # two, and neither fails on the index that allows only one.
  defp replace_token(email, return_to, caller) do
    {text, hash} = SecretToken.new()

    {:ok, _token} =
      Repo.transact(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))", [
          "sign-in link:" <> email
        ])

        now = DateTime.utc_now()

        Repo.update_all(
          from(t in EmailToken,
            where: t.email == ^email and is_nil(t.used_at) and is_nil(t.cancelled_at)
          ),
          set: [cancelled_at: now]
        )

        Repo.insert(%EmailToken{
          email: email,
          token_hash: hash,
          return_to: return_to,
          ip: caller,
          expires_at: DateTime.add(now, @link_minutes, :minute)
        })
      end)

    text
  end

  @type signed_in :: %{
          account: Account.t(),
          session_token: String.t(),
          return_to: String.t()
        }

  @doc """
  Signs in with the token from a link, which works once. Makes the account,
  with its personal organisation, if the address has none.
  """
  @spec sign_in_with_link(term(), String.t()) ::
          {:ok, signed_in()}
          | {:error, :invalid_link | :account_closed}
          | RateLimit.refusal()
  def sign_in_with_link(text, caller) do
    with :ok <- RateLimit.check(:failed_attempt_by_caller, caller) do
      case use_link(text) do
        {:ok, result} ->
          result

        {:error, :invalid_link} ->
          RateLimit.hit(:failed_attempt_by_caller, caller)
          {:error, :invalid_link}
      end
    end
  end

  # `{:error, _}` undoes the transaction. A closed account is not an error in
  # that sense: the link was good, and stays used.
  defp use_link(text) do
    with {:ok, hash} <- hash(text) do
      Repo.transact(fn ->
        with {:ok, token} <- take_token(hash) do
          case find_or_create(token.email) do
            %Account{state: :active} = account ->
              {_session, session_token} = start_session(account, "email")

              {:ok,
               {:ok,
                %{account: account, session_token: session_token, return_to: token.return_to}}}

            %Account{} ->
              {:ok, {:error, :account_closed}}
          end
        end
      end)
    end
  end

  defp hash(text) do
    with :error <- SecretToken.hash_of(text), do: {:error, :invalid_link}
  end

  # One statement checks the token and uses it, so of two clicks at once only
  # one finds it.
  defp take_token(hash) do
    now = DateTime.utc_now()

    query =
      from(t in EmailToken,
        where:
          t.token_hash == ^hash and is_nil(t.used_at) and is_nil(t.cancelled_at) and
            t.expires_at > ^now,
        select: t
      )

    case Repo.update_all(query, set: [used_at: now]) do
      {1, [token]} -> {:ok, token}
      {0, _none} -> {:error, :invalid_link}
    end
  end

  defp find_or_create(email) do
    query = from(a in Account, where: a.email == ^email, lock: "FOR SHARE")

    with nil <- Repo.one(query) do
      case create_account(email) do
        {:ok, account} -> account
        {:error, :email_taken} -> Repo.one!(query)
      end
    end
  end

  @doc false
  @spec create_account(String.t()) :: {:ok, Account.t()} | {:error, :email_taken}
  def create_account(email) do
    true = Repo.in_transaction?()
    now = DateTime.utc_now()

    row = %{
      id: UUIDv7.generate(),
      email: email,
      label: Email.local_part(email),
      state: :active,
      webauthn_handle: :crypto.strong_rand_bytes(32),
      inserted_at: now,
      updated_at: now
    }

    case Repo.insert_all(Account, [row],
           on_conflict: :nothing,
           conflict_target: :email,
           returning: true
         ) do
      {1, [account]} ->
        {:ok, _org} = Orgs.create_personal(account)
        {:ok, account}

      {0, _taken} ->
        {:error, :email_taken}
    end
  end

  @doc false
  @spec ensure_webauthn_handle(Account.t()) :: {:ok, Account.t()} | {:error, :account_closed}
  def ensure_webauthn_handle(%Account{webauthn_handle: handle} = account)
      when is_binary(handle) and byte_size(handle) > 0 do
    if account.state == :active, do: {:ok, account}, else: {:error, :account_closed}
  end

  def ensure_webauthn_handle(%Account{id: id}) do
    Repo.transact(fn ->
      with {:ok, account} <- lock_active(id) do
        case account.webauthn_handle do
          handle when is_binary(handle) and byte_size(handle) > 0 ->
            {:ok, account}

          _missing ->
            handle = :crypto.strong_rand_bytes(32)
            now = DateTime.utc_now()

            {_, _} =
              Repo.update_all(
                from(a in Account, where: a.id == ^id and is_nil(a.webauthn_handle)),
                set: [webauthn_handle: handle, updated_at: now]
              )

            {:ok, Repo.get!(Account, id)}
        end
      end
    end)
  end

  @doc """
  The account's row, held until the transaction ends, if it is active.
  """
  @spec lock_active(Ecto.UUID.t()) :: {:ok, Account.t()} | {:error, :account_closed}
  def lock_active(account_id) do
    true = Repo.in_transaction?()

    case Repo.one(from(a in Account, where: a.id == ^account_id, lock: "FOR SHARE")) do
      %Account{state: :active} = account -> {:ok, account}
      _closed_or_gone -> {:error, :account_closed}
    end
  end

  @doc """
  The account's row, held `FOR NO KEY UPDATE` until the transaction ends, if
  it is active: for a transaction that may go on to write it, which taking it
  `FOR SHARE` first and then more could deadlock.
  """
  @spec lock_active_to_write(Ecto.UUID.t()) :: {:ok, Account.t()} | {:error, :account_closed}
  def lock_active_to_write(account_id) do
    true = Repo.in_transaction?()

    case Repo.one(from(a in Account, where: a.id == ^account_id, lock: "FOR NO KEY UPDATE")) do
      %Account{state: :active} = account -> {:ok, account}
      _closed_or_gone -> {:error, :account_closed}
    end
  end

  ## Sessions

  @doc "Whether the session was authenticated within the last #{10} minutes."
  @spec fresh_session?(Session.t() | nil) :: boolean()
  def fresh_session?(%Session{authenticated_at: authenticated_at}) do
    DateTime.diff(DateTime.utc_now(), authenticated_at, :second) < @fresh_auth_minutes * 60
  end

  def fresh_session?(_other), do: false

  @doc false
  @spec start_session(Account.t(), String.t()) :: {Session.t(), String.t()}
  def start_session(account, method) do
    true = Repo.in_transaction?()
    {text, hash} = SecretToken.new()
    now = DateTime.utc_now()

    session =
      Repo.insert!(%Session{
        account_id: account.id,
        token_hash: hash,
        method: method,
        authenticated_at: now,
        last_used_at: now,
        expires_at: DateTime.add(now, @session_days, :day)
      })

    {session, text}
  end

  @doc false
  @spec live_session?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def live_session?(session_id, account_id) do
    Repo.exists?(
      from(s in live_sessions(), where: s.id == ^session_id and s.account_id == ^account_id)
    )
  end

  @doc "The live session a cookie names, with its account, or `nil`."
  @spec session(term()) :: Session.t() | nil
  def session(text) do
    with {:ok, hash} <- SecretToken.hash_of(text),
         %Session{} = session <-
           Repo.one(
             from([s, account: a] in live_sessions(),
               where: s.token_hash == ^hash,
               preload: [account: a]
             )
           ) do
      touch(session)
    else
      _none -> nil
    end
  end

  @doc "The account's live sessions, the latest used first."
  @spec sessions(Account.t()) :: [Session.t()]
  def sessions(%Account{id: id}) do
    Repo.all(
      from(s in live_sessions(), where: s.account_id == ^id, order_by: [desc: s.last_used_at])
    )
  end

  defp live_sessions do
    now = DateTime.utc_now()
    idle_since = DateTime.add(now, -@session_idle_days, :day)

    from(s in Session,
      join: a in assoc(s, :account),
      as: :account,
      where:
        is_nil(s.revoked_at) and s.expires_at > ^now and s.last_used_at > ^idle_since and
          a.state == :active
    )
  end

  defp touch(session) do
    now = DateTime.utc_now()

    if DateTime.diff(now, session.last_used_at) >= @touch_seconds do
      Repo.update_all(from(s in Session, where: s.id == ^session.id), set: [last_used_at: now])
      %{session | last_used_at: now}
    else
      session
    end
  end

  @doc "Ends one session."
  @spec sign_out(Session.t()) :: :ok
  def sign_out(%Session{id: id}), do: revoke(from(s in Session, where: s.id == ^id))

  @doc """
  Ends every session the account has, every CLI token, and every CLI login
  waiting for approval or pickup. Devices stay connected: each has its own
  credential from the control API. A token whose join material may still work
  holds the account's enrolling until it expires (`SixnetAccounts.Cli.Tokens`).
  """
  @spec sign_out_everywhere(Account.t()) :: :ok
  def sign_out_everywhere(%Account{id: id}) do
    {:ok, :ok} =
      Repo.transact(fn ->
        Tokens.revoke_all(id)
        DeviceAuth.deny_all(id)
        {:ok, revoke(from(s in Session, where: s.account_id == ^id))}
      end)

    :ok
  end

  @doc false
  @spec revoke_sessions_by_method(Account.t(), String.t()) :: :ok
  def revoke_sessions_by_method(%Account{id: id}, method),
    do: revoke(from(s in Session, where: s.account_id == ^id and s.method == ^method))

  defp revoke(query) do
    Repo.update_all(from(s in query, where: is_nil(s.revoked_at)),
      set: [revoked_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc """
  Deletes links and sessions that ended over 30 days ago, and expired OAuth
  states and WebAuthn challenges. They can do nothing, and the links hold
  addresses that may belong to nobody here.
  """
  @spec prune() :: :ok
  def prune do
    now = DateTime.utc_now()
    before = DateTime.add(now, -30, :day)
    Repo.delete_all(from(t in EmailToken, where: t.expires_at < ^before))
    Repo.delete_all(from(s in OAuthState, where: s.expires_at < ^now))
    Repo.delete_all(from(c in WebauthnChallenge, where: c.expires_at < ^now))

    Repo.delete_all(
      from(s in Session,
        where:
          s.expires_at < ^before or s.revoked_at < ^before or
            s.last_used_at < ^DateTime.add(before, -@session_idle_days, :day)
      )
    )

    :ok
  end
end
