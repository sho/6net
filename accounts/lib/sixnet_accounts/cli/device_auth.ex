defmodule SixnetAccounts.Cli.DeviceAuth do
  @moduledoc """
  `6net login`: OAuth device authorisation (RFC 8628). It works over SSH, on
  servers and for agents, where a callback to localhost does not.

    1. The CLI starts a login (`start/2`) and is given a device code, which it
       keeps, and a user code, which it shows.
    2. Somebody signed in enters the user code on `/device` (`claim/2`), which
       records their account on the login, and approves or denies it
       (`decide/4`).
    3. The CLI polls (`poll/1`) until it is given its token, once.

  ## One step, one statement

  The states are `pending`, then `approved` or `denied`, then `consumed`. Each
  step is one `UPDATE` that names the state it leaves and requires
  `expires_at > now()`. If it changes no row, the step did not happen. So of
  two polls at once after approval one finds `approved`, and one token is
  given; `cli_tokens.authorization_id` is unique as well.

  Approving and redeeming take the account's row `FOR SHARE` first and need
  it `active`, as everything that adds to an account does. Redeeming a login
  from a device that has joined before takes it `FOR NO KEY UPDATE` instead:
  ending that device's old token may hold the account's enrolling, which
  writes the row. Closing the
  account, and signing out everywhere, deny every login recorded for it that
  is `pending`, or `approved` and not picked up.

  ## Guessing

  A user code is eight letters of twenty, about 2.5 × 10¹⁰ codes. With 10,000
  logins waiting, a guess is right about once in 2.5 million. One account may
  enter 10 wrong codes in 10 minutes. After 1,000 wrong codes in an hour from
  everybody together, entering a code answers 429, and an alarm is raised.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Alarm
  alias SixnetAccounts.Cli.DeviceAuthorization
  alias SixnetAccounts.Cli.DeviceExpiryDelivery
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.RateLimit
  alias SixnetAccounts.Repo
  alias SixnetAccounts.SecretToken

  require Logger

  @client_id "6net-cli"
  @grant_type "urn:ietf:params:oauth:grant-type:device_code"
  @expires_in 600
  @interval 5
  @slow_down 5
  @alphabet ~c"BCDFGHJKLMNPQRSTVWXZ"
  @code_length 8
  @waiting_limit 10_000
  @label_length 64

  @doc "The only client this service knows."
  def client_id, do: @client_id

  @doc "How long a login lasts, in seconds."
  def expires_in, do: @expires_in

  @doc "How many logins may wait at once, from everybody."
  def waiting_limit, do: @waiting_limit

  ## Starting

  @type started :: %{
          device_code: String.t(),
          user_code: String.t(),
          verification_uri: String.t(),
          verification_uri_complete: String.t(),
          expires_in: pos_integer(),
          interval: pos_integer()
        }

  @doc """
  Starts a login. `params` are the CLI's: `client_id`, `device_label`, and
  `node_id` when the device has joined before. `caller` is who is asking, as
  limits count them; it is shown to whoever approves.
  """
  @spec start(map(), String.t()) ::
          {:ok, started()}
          | {:error, :invalid_client | :invalid_request | :too_many_waiting}
          | RateLimit.refusal()
  def start(params, caller) when is_map(params) do
    with :ok <- client(params["client_id"]),
         {:ok, label} <- label(params["device_label"]),
         {:ok, node_id} <- node_id(params["node_id"]),
         :ok <- room(),
         :ok <- RateLimit.hit(:cli_login_by_caller, caller) do
      {device_code, hash} = SecretToken.new()
      user_code = insert(hash, label, node_id, caller)
      shown = show(user_code)
      uri = SixnetAccountsWeb.Endpoint.url() <> "/device"

      {:ok,
       %{
         device_code: device_code,
         user_code: shown,
         verification_uri: uri,
         verification_uri_complete: uri <> "?" <> URI.encode_query(%{"user_code" => shown}),
         expires_in: @expires_in,
         interval: @interval
       }}
    end
  end

  defp client(@client_id), do: :ok
  defp client(_other), do: {:error, :invalid_client}

  @doc """
  A device label the CLI may give: 1 to 64 characters, trimmed, with no
  control character, since it is shown on a page and sent in mails.
  """
  @spec label(term()) :: {:ok, String.t()} | {:error, :invalid_request}
  def label(label) when is_binary(label) do
    with true <- String.valid?(label),
         label = String.trim(label),
         count when count in 1..@label_length <- length(String.codepoints(label)),
         false <- label =~ ~r/\p{C}/u do
      {:ok, label}
    else
      _not_a_label -> {:error, :invalid_request}
    end
  end

  def label(_other), do: {:error, :invalid_request}

  defp node_id(nil), do: {:ok, nil}
  defp node_id(""), do: {:ok, nil}

  defp node_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid_request}
    end
  end

  defp room do
    waiting =
      Repo.aggregate(
        from(d in DeviceAuthorization,
          where: d.state == :pending and d.expires_at > ^DateTime.utc_now()
        ),
        :count
      )

    if waiting < @waiting_limit, do: :ok, else: {:error, :too_many_waiting}
  end

  # A code that is already open is drawn again.
  defp insert(hash, label, node_id, caller, tries \\ 5) when tries > 0 do
    now = DateTime.utc_now()
    code = new_code()

    row = %{
      id: UUIDv7.generate(),
      device_code_hash: hash,
      user_code: code,
      client_id: @client_id,
      device_label: label,
      node_id: node_id,
      ip: caller,
      state: :pending,
      expires_at: DateTime.add(now, @expires_in),
      interval: @interval,
      inserted_at: now
    }

    case Repo.insert_all(DeviceAuthorization, [row],
           on_conflict: :nothing,
           conflict_target:
             {:unsafe_fragment,
              "(user_code) WHERE state IN ('pending', 'approved') AND swept_at IS NULL"}
         ) do
      {1, _rows} -> code
      {0, _taken} -> insert(hash, label, node_id, caller, tries - 1)
    end
  end

  # Each letter uniformly from the twenty: a byte of 240 or more is drawn again.
  defp new_code, do: new_code([])

  defp new_code(letters) when length(letters) == @code_length, do: List.to_string(letters)

  defp new_code(letters) do
    <<byte>> = :crypto.strong_rand_bytes(1)

    if byte < 240,
      do: new_code([Enum.at(@alphabet, rem(byte, 20)) | letters]),
      else: new_code(letters)
  end

  @doc "A user code as people see it: `BCDF-GHJK`."
  @spec show(String.t()) :: String.t()
  def show(<<first::binary-size(4), second::binary-size(4)>>), do: first <> "-" <> second

  @doc """
  A user code as somebody typed it, in the form it is kept in: case, spaces
  and hyphens do not matter.
  """
  @spec normal_code(term()) :: {:ok, String.t()} | :error
  def normal_code(text) when is_binary(text) and byte_size(text) <= 64 do
    code = text |> String.upcase() |> String.replace(~r/[\s\-]/u, "")

    if String.length(code) == @code_length and
         Enum.all?(String.to_charlist(code), &(&1 in @alphabet)),
       do: {:ok, code},
       else: :error
  end

  def normal_code(_other), do: :error

  ## Entering the code, and deciding

  @doc """
  Records the account on the login whose user code this is, if it is waiting
  and nobody else has entered it. A wrong code counts against the account and
  against everybody.
  """
  @spec claim(Account.t(), term()) ::
          {:ok, DeviceAuthorization.t()}
          | {:error, :invalid_code | :account_closed | :too_many_guesses}
          | RateLimit.refusal()
  def claim(%Account{id: account_id}, text) do
    with :ok <- breaker(),
         :ok <- RateLimit.check(:wrong_device_code_by_account, account_id) do
      with {:ok, code} <- normal_code(text),
           {:ok, authorization} <- take(account_id, code) do
        {:ok, authorization}
      else
        {:error, :account_closed} = closed -> closed
        _wrong -> wrong(account_id)
      end
    end
  end

  defp breaker do
    case RateLimit.check(:wrong_device_code_everyone, "everyone") do
      :ok ->
        :ok

      {:error, {:rate_limited, seconds}} ->
        Logger.warning("device code entry is refused: 1,000 wrong codes in the last hour")
        Alarm.sound(:device_code_guessing, retry_after: seconds)
        {:error, :too_many_guesses}
    end
  end

  defp wrong(account_id) do
    RateLimit.hit(:wrong_device_code_by_account, account_id)
    RateLimit.hit(:wrong_device_code_everyone, "everyone")
    {:error, :invalid_code}
  end

  defp take(account_id, code) do
    Repo.transact(fn ->
      with {:ok, _account} <- Accounts.lock_active(account_id) do
        query =
          from(d in open(),
            where: d.user_code == ^code and d.state == :pending,
            where: is_nil(d.account_id) or d.account_id == ^account_id,
            select: d
          )

        case Repo.update_all(query, set: [account_id: account_id]) do
          {1, [authorization]} -> {:ok, authorization}
          {0, _none} -> {:error, :invalid_code}
        end
      end
    end)
  end

  defp open do
    now = DateTime.utc_now()
    from(d in DeviceAuthorization, where: d.expires_at > ^now and is_nil(d.swept_at))
  end

  @typedoc "What the approval page shows."
  @type waiting :: %{
          authorization: DeviceAuthorization.t(),
          known_device: String.t() | nil,
          joined_elsewhere: boolean()
        }

  @doc """
  A login the account has entered the code of, and has not decided, with the
  name of the device it says it is, if that is one of the account's.

  `joined_elsewhere` is whether the CLI named a device that is not one of the
  account's: a machine already on 6net some other way, which approving lets
  the CLI add to this account without it joining again. The page says so,
  because that is more than a new device.
  """
  @spec waiting(Account.t(), term()) :: {:ok, waiting()} | {:error, :not_found}
  def waiting(%Account{id: account_id}, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %DeviceAuthorization{} = authorization <-
           Repo.one(
             from(d in open(),
               where: d.id == ^id and d.account_id == ^account_id and d.state == :pending
             )
           ) do
      known = known_device(account_id, authorization)

      {:ok,
       %{
         authorization: authorization,
         known_device: known,
         joined_elsewhere: authorization.node_id != nil and known == nil
       }}
    else
      _none -> {:error, :not_found}
    end
  end

  defp known_device(_account_id, %DeviceAuthorization{node_id: nil}), do: nil

  defp known_device(account_id, %DeviceAuthorization{node_id: node_id}) do
    case Repo.one(own_device(account_id, node_id)) do
      %Device{name: name} -> name || "laptop"
      nil -> nil
    end
  end

  defp own_device(account_id, node_id) do
    from(d in Device,
      where: d.node_id == ^node_id and d.account_id == ^account_id and is_nil(d.removed_at)
    )
  end

  @doc """
  Approves or denies a login, from a POST in a live web session of the
  account recorded on it. Approving also needs the account `active`, and
  keeps the device the CLI named only if it is one of the account's.
  """
  @spec decide(Session.t(), term(), :approve | :deny, keyword()) ::
          {:ok, DeviceAuthorization.t()} | {:error, :not_found | :account_closed}
  def decide(%Session{} = session, id, decision, _opts \\ [])
      when decision in [:approve, :deny] do
    account_id = session.account_id

    Repo.transact(fn ->
      with {:ok, id} <- cast(id),
           :ok <- active_for(decision, account_id),
           true <- Accounts.live_session?(session.id, account_id) || {:error, :not_found} do
        to = if decision == :approve, do: :approved, else: :denied

        query =
          from(d in open(),
            where: d.id == ^id and d.account_id == ^account_id and d.state == :pending,
            select: d
          )

        case Repo.update_all(query, set: [state: to, decided_at: DateTime.utc_now()]) do
          {1, [authorization]} -> {:ok, keep_own_device(authorization, decision)}
          {0, _none} -> {:error, :not_found}
        end
      end
    end)
  end

  defp cast(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :not_found}
    end
  end

  defp active_for(:approve, account_id) do
    with {:ok, _account} <- Accounts.lock_active(account_id), do: :ok
  end

  defp active_for(:deny, _account_id), do: :ok

  # A device that is not the account's is forgotten, so the token is bound to
  # nothing. The CLI then enrols, and brings the enrolment to the device it
  # has rather than joining again; the token is bound once that has happened
  # (`SixnetAccounts.Cli.Devices.bind/3`).
  defp keep_own_device(%DeviceAuthorization{node_id: nil} = authorization, _decision),
    do: authorization

  defp keep_own_device(authorization, :approve) do
    if known_device(authorization.account_id, authorization) do
      authorization
    else
      Repo.update_all(from(d in DeviceAuthorization, where: d.id == ^authorization.id),
        set: [node_id: nil]
      )

      %{authorization | node_id: nil}
    end
  end

  defp keep_own_device(authorization, :deny), do: authorization

  @doc """
  Denies every login recorded for the account that is `pending`, or
  `approved` and not picked up. For signing out everywhere and closing.
  """
  @spec deny_all(Ecto.UUID.t()) :: :ok
  def deny_all(account_id) do
    Repo.update_all(
      from(d in DeviceAuthorization,
        where: d.account_id == ^account_id and d.state in [:pending, :approved]
      ),
      set: [state: :denied, decided_at: DateTime.utc_now()]
    )

    :ok
  end

  ## Polling

  @type poll_error ::
          :invalid_request
          | :invalid_client
          | :invalid_grant
          | :unsupported_grant_type
          | :authorization_pending
          | :slow_down
          | :access_denied
          | :expired_token

  @doc """
  The CLI's poll, `POST /oauth/token`. Polling sooner than `interval` after
  the last poll answers `slow_down`, and adds five seconds to the interval in
  the same statement that records the poll. Once approved, the first poll
  takes the token, which is given this once.
  """
  @spec poll(map()) ::
          {:ok, %{access_token: String.t(), token_type: String.t()}} | {:error, poll_error()}
  def poll(params) when is_map(params) do
    with :ok <- grant(params["grant_type"]),
         :ok <- client(params["client_id"]),
         {:ok, hash} <- device_code(params["device_code"]),
         {:ok, row} <- touch(hash) do
      now = DateTime.utc_now()

      cond do
        row.state == :consumed -> {:error, :invalid_grant}
        DateTime.compare(row.expires_at, now) != :gt -> {:error, :expired_token}
        row.state == :denied -> {:error, :access_denied}
        row.slow -> {:error, :slow_down}
        row.state == :pending -> {:error, :authorization_pending}
        row.state == :approved -> redeem(row)
      end
    end
  end

  defp grant(@grant_type), do: :ok
  defp grant(nil), do: {:error, :invalid_request}
  defp grant(_other), do: {:error, :unsupported_grant_type}

  defp device_code(text) do
    case SecretToken.hash_of(text) do
      {:ok, hash} -> {:ok, hash}
      :error -> {:error, :invalid_grant}
    end
  end

  # One statement records the poll and, if it came too soon while the login
  # waits, makes the interval five seconds longer. The row is held for it, so
  # two polls at once take turns, and the second is the one too soon.
  @touch """
  WITH old AS (
    SELECT id, last_polled_at, "interval" FROM device_authorizations
    WHERE device_code_hash = $1 AND client_id = $2
    FOR UPDATE
  )
  UPDATE device_authorizations AS d
  SET last_polled_at = clock_timestamp() AT TIME ZONE 'UTC',
      "interval" = CASE
        WHEN d.state = 'pending' AND old.last_polled_at IS NOT NULL
          AND (clock_timestamp() AT TIME ZONE 'UTC')
            < old.last_polled_at + make_interval(secs => old."interval")
        THEN old."interval" + $3
        ELSE old."interval"
      END
  FROM old
  WHERE d.id = old.id
  RETURNING d.id, d.state, d.account_id, d.expires_at, d."interval" > old."interval", d.node_id
  """

  defp touch(hash) do
    case Repo.query!(@touch, [hash, @client_id, @slow_down]) do
      %{rows: [[id, state, account_id, expires_at, slow, node_id]]} ->
        {:ok,
         %{
           id: Ecto.UUID.load!(id),
           state: String.to_existing_atom(state),
           account_id: account_id && Ecto.UUID.load!(account_id),
           expires_at: DateTime.from_naive!(expires_at, "Etc/UTC"),
           slow: slow,
           node_id: node_id && Ecto.UUID.load!(node_id)
         }}

      %{rows: []} ->
        {:error, :invalid_grant}
    end
  end

  defp redeem(row) do
    case others(row) do
      {:ok, node_id, others} ->
        result =
          Repo.transact(fn ->
            with {:ok, account} <- active(row.account_id, node_id, others),
                 {:ok, authorization} <- consume(row.id),
                 {:ok, token, bound} <-
                   Tokens.issue(account, %{authorization | node_id: node_id}, others) do
              # The login renewed the sign-in of the device its token is
              # bound to. The control API is told by a job of this
              # transaction's, so the answer here does not wait for it, and by
              # the minute's worker if it does not answer the job. A token
              # bound to no device renewed nothing, and queues none: the login
              # named none, or one that is not the account's by now.
              if bound, do: :ok = DeviceExpiryDelivery.queue(bound)
              {:ok, token}
            end
          end)

        case result do
          # Another account's token was bound to the device in that moment.
          # The login is approved still, and the CLI's next poll picks it up.
          {:error, :taken} -> {:error, :authorization_pending}
          other -> other
        end

      # The login is approved still, and the CLI's next poll asks again,
      # until the login itself expires.
      :unknown ->
        {:error, :authorization_pending}
    end
  end

  # The device the login's token is to be bound to, and the other accounts
  # whose tokens on it are to be ended: their rows are taken with this
  # account's, before any token's (`Tokens.lock_accounts/3`).
  #
  # A login from a device ends the tokens bound to it. One of them may be
  # another account's, that had the node before, or that has it now while
  # the row here still says it is this account's. So another account's token
  # is ended only when the control API says, now, that the node is this
  # account's. When it says it is not, the login is not from a device of the
  # account's: its token is bound to none, and nothing is ended or renewed.
  # When it does not answer, nothing is done yet.
  defp others(%{node_id: nil}), do: {:ok, nil, []}

  defp others(%{node_id: node_id, account_id: account_id}) do
    case Tokens.holders(node_id) -- [account_id] do
      [] ->
        {:ok, node_id, []}

      others ->
        case Devices.owns?(%Account{id: account_id}, node_id) do
          true -> {:ok, node_id, others}
          false -> {:ok, nil, []}
          :unknown -> :unknown
        end
    end
  end

  defp active(account_id, node_id, others) do
    lock = if node_id, do: &Accounts.lock_active_to_write/1, else: &Accounts.lock_active/1

    case Tokens.lock_accounts(account_id, others, lock) do
      {:ok, account} -> {:ok, account}
      {:error, :account_closed} -> {:error, :access_denied}
    end
  end

  defp consume(id) do
    query =
      from(d in open(), where: d.id == ^id and d.state == :approved, select: d)

    case Repo.update_all(query, set: [state: :consumed]) do
      {1, [authorization]} -> {:ok, authorization}
      # Taken by a poll at the same moment, or expired since.
      {0, _none} -> {:error, :invalid_grant}
    end
  end

  ## Cleaning up

  @doc """
  Frees the codes of logins that have expired, and deletes those that ended
  over a day ago without giving a token.
  """
  @spec prune() :: :ok
  def prune do
    now = DateTime.utc_now()

    Repo.update_all(
      from(d in DeviceAuthorization, where: d.expires_at <= ^now and is_nil(d.swept_at)),
      set: [swept_at: now]
    )

    Repo.delete_all(
      from(d in DeviceAuthorization,
        where: d.expires_at < ^DateTime.add(now, -1, :day) and d.state != :consumed
      )
    )

    :ok
  end
end
