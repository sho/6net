defmodule SixnetAccounts.Cli.Tokens do
  @moduledoc """
  CLI tokens: `6nc_` and 32 random bytes, given once by a CLI login and kept
  only as a hash.

  ## How long one lasts

  A token is live until it is ended, and it ends by itself

    * ten minutes after its issue, if it was never used;
    * an hour after its issue, if it is bound to no device;
    * after 90 days unused, unless it is bound to a device its account has
      whose sign-in has not been lapsed for 90 days.

  Its account must be `active` as well. Each of these is read at every use
  (`live/0`), so nothing has to run for a token to end.

  ## A token bound to a device lasts as long as the device's sign-in

  A token bound to a device of its account's does not end by going unused.
  What ends its use is the device's sign-in
  (`SixnetAccounts.Cli.DeviceExpiry`): while that has lapsed the token is
  refused, though it has not ended, and `authenticate/1` answers
  `{:lapsed, token, account}`. So a device left running has one deadline, and
  its account commands work until then. Signing in again on the device renews
  the sign-in and issues a new token, which ends this one.

  The device is one the account has while there is a row for it that is the
  account's and not removed. A token bound to a node there is no such row
  for has no sign-in to go by: the device was removed where this service did
  not end its tokens, has become another account's, or has not been seen yet.
  Such a token still ends after 90 days unused.

  A lapsed device's token does not last for ever either. For 90 days after
  the lapse it is still a token, good for logging the device out and nothing
  else. After that it ends as any unused token does: a refused call is not a
  use, so it has by then gone unused for longer than 90 days.

  Ending by going unused is only read, never written. So before a node is
  written as claimed again, the tokens bound to it that have ended are
  revoked (`revoke_ended/1`): a token that ended while its device was removed
  must not work again because the device is back.

  ## Join material outlives its token

  The key a device joins with lasts ten minutes, and the control API has no
  call for a tenant to cancel one. A closed account's key is refused by the
  control API itself. But when only a token ends, or the person signs out
  everywhere, the person is still a member and the key would still work. So
  ending a token that has such a key out holds the account's enrolling until
  the key expires (`SixnetAccounts.Accounts.EnrolmentHold`), and the events
  reader removes any device that registered in that window
  (`SixnetAccounts.Control.Events`): one it has not seen yet when it sees it,
  and one it had seen already when it next polls.

  Each hold is a window of its own, written once. A second one does not
  change the first or join it: an account is held while any of its windows is
  on, and a device is held if it registered in any of them. The time between
  two, when the account could enrol, is in neither.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.EnrolmentHold
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceAuthorization
  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Repo
  alias SixnetAccounts.SecretToken

  @prefix "6nc_"
  @unused_minutes 10
  @unbound_minutes 60
  @idle_days 90
  # How stale a token's last use may be before a call writes it again.
  @touch_seconds 60

  @doc "What every token starts with."
  def prefix, do: @prefix

  @doc """
  Revokes the tokens bound to these nodes that have ended by themselves. Call
  it in the transaction that writes the nodes as claimed, before it does:
  whether a token has ended is read from its device's row as it is now.
  """
  @spec revoke_ended([Ecto.UUID.t()]) :: :ok
  def revoke_ended(node_ids) do
    working = from(t in live(), where: t.node_id in ^node_ids, select: t.id)

    Repo.update_all(
      from(t in CliToken,
        where: t.node_id in ^node_ids and is_nil(t.revoked_at),
        where: t.id not in subquery(working)
      ),
      set: [revoked_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc "Tokens that work now."
  def live do
    now = DateTime.utc_now()
    idle = DateTime.add(now, -@idle_days, :day)

    # The device a token is bound to, while its account has it and its
    # sign-in has not been lapsed for as long as an unused token is given:
    # what such a token lasts by, in place of how long it has gone unused.
    device =
      from(d in Device,
        where: d.node_id == parent_as(:token).node_id,
        where: d.account_id == parent_as(:token).account_id and is_nil(d.removed_at),
        where: d.sign_in_expires_at > ^idle
      )

    from(t in CliToken,
      as: :token,
      join: a in Account,
      on: a.id == t.account_id,
      as: :account,
      where: is_nil(t.revoked_at) and a.state == :active,
      where:
        not is_nil(t.last_used_at) or
          t.inserted_at > ^DateTime.add(now, -@unused_minutes, :minute),
      where:
        not is_nil(t.node_id) or t.inserted_at > ^DateTime.add(now, -@unbound_minutes, :minute),
      where: coalesce(t.last_used_at, t.inserted_at) > ^idle or exists(device)
    )
  end

  @doc """
  Issues the token for a login being consumed, in its transaction. A login
  from a device that has joined before binds the token to it, ends any other
  token that device still had, and renews the device's sign-in
  (`SixnetAccounts.Cli.DeviceExpiry`).

  The caller holds the account's row, and with it the rows of `others`: the
  other accounts that had a token bound to the device when it looked
  (`holders/1`, `lock_accounts/3`), whose tokens on it are to be ended. The
  caller has made sure of that with the control API
  (`SixnetAccounts.Cli.DeviceAuth`). `{:error, :taken}` when a token of an
  account that is not among them is bound to the device by now: nothing was
  written that the caller is to keep, and the login can be picked up again.

  Answers the token and the device it is bound to, which is the one whose
  sign-in was renewed. That is nil where the login named no device, or one
  that is not the account's by now: removed, or another account's.
  """
  @spec issue(Account.t(), DeviceAuthorization.t(), [Ecto.UUID.t()]) ::
          {:ok, %{access_token: String.t(), token_type: String.t()}, Ecto.UUID.t() | nil}
          | {:error, :taken}
  def issue(%Account{} = account, %DeviceAuthorization{} = authorization, others) do
    true = Repo.in_transaction?()
    {text, hash} = SecretToken.new()
    now = DateTime.utc_now()

    with {:ok, node_id} <- rebind(account, authorization.node_id, others, now) do
      Repo.insert!(%CliToken{
        account_id: account.id,
        token_hash: hash,
        authorization_id: authorization.id,
        device_label: authorization.device_label,
        node_id: node_id,
        inserted_at: now
      })

      {:ok, %{access_token: @prefix <> text, token_type: "Bearer"}, node_id}
    end
  end

  defp rebind(_account, nil, _others, _now), do: {:ok, nil}

  # The caller holds the account's row `FOR NO KEY UPDATE`, as ending a token
  # needs (`end_token/2`), so the hold it may set is no upgrade of a weaker
  # lock. The device's binding lock and its tokens' rows are taken before
  # they are ended, so two logins of one device at once, or a login and a
  # binding, take turns: the second ends the first's token rather than
  # inserting a second unrevoked one beside it.
  defp rebind(account, node_id, others, now) do
    own =
      from(d in Device,
        where: d.node_id == ^node_id and d.account_id == ^account.id and is_nil(d.removed_at)
      )

    if Repo.exists?(own) do
      lock_binding(node_id)
      :ok = end_bound(node_id, [account.id | others], now)

      # One bound since the caller looked, by an account whose row is not
      # held here. Its row cannot be taken now, after others.
      if Repo.exists?(from(t in CliToken, where: t.node_id == ^node_id and is_nil(t.revoked_at))) do
        {:error, :taken}
      else
        :ok = DeviceExpiry.renew(node_id, now)
        {:ok, node_id}
      end
    else
      {:ok, nil}
    end
  end

  @doc """
  One binding of a CLI token to a device at a time, until the transaction
  ends: binding a token (`SixnetAccounts.Cli.Devices`) and a login from a
  device that has joined before both take it.
  """
  @spec lock_binding(Ecto.UUID.t()) :: :ok
  def lock_binding(node_id) do
    true = Repo.in_transaction?()

    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "cli binding:" <> node_id
    ])

    :ok
  end

  @doc """
  The live token in an `Authorization: Bearer 6nc_…` value, with its account.
  Its last use is written down.

  `{:lapsed, token, account}` for a live token whose device's sign-in has
  lapsed. That is not a use of it, and is not written down. It is good for
  nothing but taking the caller's own credentials away
  (`SixnetAccountsWeb.CliAuth`).
  """
  @spec authenticate(term()) ::
          {:ok, CliToken.t(), Account.t()} | {:lapsed, CliToken.t(), Account.t()} | :error
  def authenticate("Bearer " <> @prefix <> text) do
    with {:ok, hash} <- SecretToken.hash_of(text),
         {%CliToken{} = token, %Account{} = account} <-
           Repo.one(from([t, account: a] in live(), where: t.token_hash == ^hash, select: {t, a})) do
      if token.node_id && DeviceExpiry.expired?(token.node_id),
        do: {:lapsed, token, account},
        else: {:ok, touch(token), account}
    else
      _none -> :error
    end
  end

  def authenticate(_other), do: :error

  defp touch(token) do
    now = DateTime.utc_now()

    if token.last_used_at == nil or DateTime.diff(now, token.last_used_at) >= @touch_seconds do
      Repo.update_all(from(t in CliToken, where: t.id == ^token.id), set: [last_used_at: now])
      %{token | last_used_at: now}
    else
      token
    end
  end

  @doc "Whether the token still works, read now."
  @spec live?(Ecto.UUID.t()) :: boolean()
  def live?(token_id), do: Repo.exists?(from(t in live(), where: t.id == ^token_id))

  @doc "The token's row, held until the transaction ends, if it still works."
  @spec lock_live(Ecto.UUID.t()) :: {:ok, CliToken.t()} | {:error, :token_ended}
  def lock_live(token_id) do
    true = Repo.in_transaction?()

    Repo.one(from(t in CliToken, where: t.id == ^token_id, lock: "FOR UPDATE"))

    case Repo.one(from(t in live(), where: t.id == ^token_id)) do
      %CliToken{} = token -> {:ok, token}
      nil -> {:error, :token_ended}
    end
  end

  @doc "The account's tokens that still work, the latest used first."
  @spec list(Account.t()) :: [CliToken.t()]
  def list(%Account{id: id}) do
    Repo.all(
      from(t in live(),
        where: t.account_id == ^id,
        order_by: [desc: coalesce(t.last_used_at, t.inserted_at)]
      )
    )
  end

  ## Ending

  @doc "Ends one token, by the account that holds it. See `end_token/2` for the hold."
  @spec revoke(Account.t(), term()) :: :ok | {:error, :not_found}
  def revoke(%Account{id: account_id}, token_id) do
    with {:ok, id} <- Ecto.UUID.cast(token_id),
         {:ok, :ended} <-
           Repo.transact(fn ->
             lock_account(account_id)

             case Repo.one(
                    from(t in CliToken,
                      where: t.id == ^id and t.account_id == ^account_id and is_nil(t.revoked_at),
                      lock: "FOR UPDATE"
                    )
                  ) do
               nil ->
                 {:error, :not_found}

               token ->
                 end_token(token, DateTime.utc_now())
                 {:ok, :ended}
             end
           end) do
      :ok
    else
      _none -> {:error, :not_found}
    end
  end

  @doc """
  Ends every token the account has, as signing out everywhere does, with the
  same hold as ending each one. Call it in a transaction.
  """
  @spec revoke_all(Ecto.UUID.t()) :: :ok
  def revoke_all(account_id) do
    true = Repo.in_transaction?()
    now = DateTime.utc_now()
    lock_account(account_id)

    for token <-
          Repo.all(
            from(t in CliToken,
              where: t.account_id == ^account_id and is_nil(t.revoked_at),
              lock: "FOR UPDATE"
            )
          ) do
      end_token(token, now)
    end

    :ok
  end

  @doc """
  Ends every token without holding anything, for an account that is closing:
  the control API refuses its keys itself.
  """
  @spec revoke_all_closing(Ecto.UUID.t()) :: :ok
  def revoke_all_closing(account_id) do
    Repo.update_all(
      from(t in CliToken, where: t.account_id == ^account_id and is_nil(t.revoked_at)),
      set: [revoked_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc """
  Takes the account's row before a token's, as everything that ends a token
  does: an enrolment takes them in that order too.
  """
  @spec lock_account(Ecto.UUID.t()) :: :ok
  def lock_account(account_id) do
    true = Repo.in_transaction?()
    Repo.one!(from(a in Account, where: a.id == ^account_id, lock: "FOR NO KEY UPDATE"))
    :ok
  end

  @doc """
  The accounts that have a token bound to the device that has not been
  ended, read without a lock.

  A device is one node whoever has it, so a token bound to it can be an
  account's that had the node before. Whatever ends the tokens bound to a
  device asks this before its transaction begins, and takes those accounts'
  rows with its own (`lock_accounts/3`).
  """
  @spec holders(Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def holders(node_id) do
    Repo.all(
      from(t in CliToken,
        where: t.node_id == ^node_id and is_nil(t.revoked_at),
        distinct: true,
        select: t.account_id
      )
    )
  end

  @doc """
  Takes the caller's own account row and the rows of `others`, all of them
  in the order of their ids, and before any token's row. Two transactions
  that each end a token of the other's account then wait in turn, where
  taking one's own row first and the other's after a token would have each
  wait for the other.

  The caller's own is taken by `lock`, whose answer is returned, and the
  others as an ending takes them (`lock_account/1`). An account among
  `others` that is not there any more has no token left to end.
  """
  @spec lock_accounts(Ecto.UUID.t(), [Ecto.UUID.t()], (Ecto.UUID.t() -> result)) :: result
        when result: term()
  def lock_accounts(own, others, lock) when is_function(lock, 1) do
    true = Repo.in_transaction?()

    {before, later} =
      others |> Enum.uniq() |> List.delete(own) |> Enum.sort() |> Enum.split_with(&(&1 < own))

    lock_each(before)
    result = lock.(own)
    lock_each(later)
    result
  end

  @doc "Takes the rows of several accounts, in the order of their ids."
  @spec lock_accounts([Ecto.UUID.t()]) :: :ok
  def lock_accounts(ids) do
    true = Repo.in_transaction?()
    ids |> Enum.uniq() |> Enum.sort() |> lock_each()
  end

  defp lock_each(ids) do
    for id <- ids,
        do: Repo.one(from(a in Account, where: a.id == ^id, lock: "FOR NO KEY UPDATE"))

    :ok
  end

  @doc """
  Ends the tokens bound to the device that are the given accounts', each as
  `end_token/2` does. The caller holds those accounts' rows
  (`lock_accounts/3`). A token of any other account is left as it is.
  """
  @spec end_bound(Ecto.UUID.t(), [Ecto.UUID.t()], DateTime.t()) :: :ok
  def end_bound(node_id, account_ids, now) do
    true = Repo.in_transaction?()

    bound =
      from(t in CliToken,
        where: t.node_id == ^node_id and t.account_id in ^account_ids and is_nil(t.revoked_at),
        order_by: t.id,
        lock: "FOR UPDATE"
      )

    for token <- Repo.all(bound), do: end_token(token, now)
    :ok
  end

  @doc """
  Ends a token in the caller's transaction, which holds the account's row
  (`lock_account/1`), and holds enrolling as `hold_outstanding/2` does.
  """
  @spec end_token(CliToken.t(), DateTime.t()) :: :ok
  def end_token(%CliToken{} = token, now) do
    true = Repo.in_transaction?()

    Repo.update_all(from(t in CliToken, where: t.id == ^token.id and is_nil(t.revoked_at)),
      set: [revoked_at: now]
    )

    hold_outstanding(token, now)
  end

  @doc """
  If join material an ended token asked for may still work, holds the
  account's enrolling until the last of it expires: a device that registers
  in that window is removed. The caller holds the account's row
  (`lock_account/1`).

  The window opens now for a token bound to a device: that device is the
  one its key made. For a token bound to none it opens when the earliest of
  those keys was asked for, so that a device that registered with one before
  the token ended, and whose event is still on its way, is removed as well.
  """
  @spec hold_outstanding(CliToken.t(), DateTime.t()) :: :ok
  def hold_outstanding(%CliToken{} = token, now) do
    true = Repo.in_transaction?()

    case outstanding(token.id, now) do
      nil -> :ok
      {_started, until} when token.node_id != nil -> hold(token.account_id, now, until)
      {started, until} -> hold(token.account_id, earliest(started, now), until)
    end
  end

  # When the earliest key this token was given that has not expired was asked
  # for, and the latest expiry among them.
  defp outstanding(token_id, now) do
    case Repo.one(
           from(e in Enrolment,
             where:
               e.cli_token_id == ^token_id and not is_nil(e.minted_at) and e.expires_at > ^now,
             select: {min(e.started_at), max(e.expires_at)}
           )
         ) do
      {_started, nil} -> nil
      {started, until} -> {started, until}
    end
  end

  # A window of its own, whatever others the account has: none is widened,
  # joined or replaced. The devices the account already has are set against
  # it by the events reader (`SixnetAccounts.Control.Events`): one of them may
  # have registered in it and been seen before there was a hold.
  defp hold(account_id, from, until) do
    :ok = lock_account(account_id)

    Repo.insert!(%EnrolmentHold{account_id: account_id, held_from: from, held_until: until})
    :ok
  end

  defp earliest(a, b), do: if(DateTime.compare(a, b) == :gt, do: b, else: a)

  @doc """
  When the account may enrol again, or `nil` if it may now.

  That is a little after its last hold ends (`settle_seconds/0`), so that a
  device which joins as soon as it is allowed to is never taken for one that
  joined in the hold.

  A hold the release before this one has written on the account's own row
  counts from when it is written, before the events reader has made a
  window of it.
  """
  @spec held_until(Account.t()) :: DateTime.t() | nil
  def held_until(%Account{id: id}) do
    windows =
      Repo.one(from(h in EnrolmentHold, where: h.account_id == ^id, select: max(h.held_until)))

    # One the release before this one wrote on the account's own row, while
    # both run. It holds from when it is written, and not only from when the
    # events reader has made a window of it.
    row = Repo.one(from(a in Account, where: a.id == ^id, select: a.enrolment_hold_until))

    case Enum.max(Enum.reject([windows, row], &is_nil/1), DateTime, fn -> nil end) do
      nil ->
        nil

      until ->
        until = DateTime.add(until, settle_seconds())
        if DateTime.compare(until, DateTime.utc_now()) == :gt, do: until
    end
  end

  @doc """
  How long after a hold's end nothing more can be taken to have registered
  in it, in seconds.

  The events reader removes a device that registered in a hold, allowing for
  the control API's clock to be a few seconds from this one's either way
  (`Devices.registered_within?/3`). So the end is padded by twice that, and
  a second more.
  """
  @spec settle_seconds() :: pos_integer()
  def settle_seconds, do: 2 * Devices.skew_seconds() + 1
end
