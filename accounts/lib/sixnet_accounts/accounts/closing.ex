defmodule SixnetAccounts.Accounts.Closing do
  @moduledoc """
  Deleting or disabling an account. Neither can be undone, because a person
  removed from the control API cannot come back under the same id.

  One account can have commands waiting in several lanes, and removing the
  person must come after every one of them, so it goes in four steps.

  1. **Fence** (`close/2`). One transaction takes the account's row for
     update, then its organisations' rows in the order of their ids. It is
     `FOR NO KEY UPDATE`: that waits for, and keeps out, every change that
     adds to the account, which takes the row `FOR SHARE`, but not an owner
     who is removing the account from an organisation they hold, whose
     command's reference to the account takes `FOR KEY SHARE`. With
     `FOR UPDATE` the two would wait for each other. Then it
     marks the account `closing`, after which nothing can be added for it;
     ends its sessions, its CLI tokens and its CLI logins that wait for
     approval or pickup, and cancels its sign-in links; drops any GitHub
     connection or passkey registration it had started; ends its
     memberships; closes its personal organisation and any it alone is in;
     cancels each "add" naming it that is not in force; removes it by name
     from every network it may still be in, closed ones included, since one
     kept place keeps every device alive; closes the networks of the
     organisations it closed, if they may exist; and queues the removal of
     the person, which is in a lane of its own.
  2. **Drain.** Each lane delivers what is ahead of its removal, and then the
     removal. An "add" with no answer is sent again until it has one, so it
     cannot take effect later.
  3. **Remove.** The person's removal waits until no unfinished command in any
     lane names the account (`SixnetAccounts.Control.Lanes`). Not found is
     success: an account that never had a device or an organisation was never
     sent to the control API.
  4. **Finish** (`finish/1`). The account is `closed`, and for a deletion its
     email, label, GitHub identity, passkeys and passkey user handle are
     erased, so the address and the GitHub account may sign up again. A
     disabled account keeps its address and GitHub identity, so neither can.

  Ending the person's last membership is what revokes their devices: the
  control API does it itself, under the lock a registration takes. So closing
  never goes by our own list of devices, which can miss one that joined a
  moment ago.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.EmailToken
  alias SixnetAccounts.Accounts.GitHubIdentity
  alias SixnetAccounts.Accounts.OAuthState
  alias SixnetAccounts.Accounts.Passkey
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Accounts.WebauthnChallenge
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Share
  alias SixnetAccounts.Repo

  @type reason :: :deleted | :disabled

  @doc """
  Fences the account, and writes every command its closing needs. Returns the
  lanes written to, to deliver once this has returned.

  A deletion is refused while the account is the last owner of an open
  organisation that has other members: somebody else must be made an owner,
  or the organisation closed, first. Disabling closes such an organisation.
  """
  @spec close(Ecto.UUID.t(), reason()) ::
          {:ok, [Ecto.UUID.t()]}
          | {:error, :account_closed | {:sole_owner, [Org.t()]}}
  def close(account_id, reason) when reason in [:deleted, :disabled] do
    Repo.transact(fn ->
      case Repo.one(from(a in Account, where: a.id == ^account_id, lock: "FOR NO KEY UPDATE")) do
        %Account{state: :active} = account -> fence(account, reason)
        _closing_or_gone -> {:error, :account_closed}
      end
    end)
  end

  defp fence(account, reason) do
    orgs = lock_orgs(account)
    live = live_memberships(account)
    sole = sole_owner_of(orgs, live, account)

    if reason == :deleted and sole != [] do
      {:error, {:sole_owner, sole}}
    else
      now = DateTime.utc_now()
      # The person acts for a deletion, and nobody we can name for a disabling.
      actor = if reason == :deleted, do: Commands.actor(account)

      account
      |> Ecto.Changeset.change(state: :closing, close_reason: reason, updated_at: now)
      |> Repo.update!()

      Repo.update_all(
        from(s in Session, where: s.account_id == ^account.id and is_nil(s.revoked_at)),
        set: [revoked_at: now]
      )

      # Its CLI tokens, and the CLI logins waiting for approval or pickup.
      # Join material they were given is worthless now: the control API
      # refuses it once the person has no membership.
      Tokens.revoke_all_closing(account.id)
      DeviceAuth.deny_all(account.id)

      cancel_links(account, now)
      forget_ceremonies(account.id)

      Repo.update_all(from(m in Orgs.live(), where: m.account_id == ^account.id),
        set: [ended_at: now, updated_at: now]
      )

      Repo.update_all(
        from(s in Share, where: s.account_id == ^account.id and is_nil(s.removed_at)),
        set: [removed_at: now, updated_at: now]
      )

      cancel_adds(account)
      closing = Enum.filter(orgs, &closes?(&1, live, sole))
      for org <- closing, do: forget_unsent_network(org)

      removals = for org <- orgs, in_force?(org, account), do: remove(org, account, actor)

      closures =
        for org <- closing do
          network? = may_exist?(org)
          Orgs.close_here(org, actor, network: network?)
          if network?, do: org.id
        end

      Commands.remove_person(account.id, actor)

      lanes = Enum.map(removals, & &1.lane) ++ Enum.reject(closures, &is_nil/1) ++ [account.id]

      {:ok, Enum.uniq(lanes)}
    end
  end

  # Every organisation the account was ever in, held in the order of their
  # ids, as everybody who holds more than one takes them.
  defp lock_orgs(account) do
    Repo.all(
      from(o in Org,
        where:
          o.id in subquery(
            from(m in Membership, where: m.account_id == ^account.id, select: m.org_id)
          ),
        order_by: o.id,
        lock: "FOR NO KEY UPDATE"
      )
    )
  end

  defp live_memberships(account) do
    Repo.all(from(m in Orgs.live(), where: m.account_id == ^account.id))
    |> Map.new(&{&1.org_id, &1})
  end

  @doc """
  The open organisations that stop the account being deleted: it is their
  only owner, and they have other members. Read without holding anything, for
  a page.
  """
  @spec blockers(Account.t()) :: [Org.t()]
  def blockers(%Account{} = account) do
    orgs =
      Repo.all(
        from(o in Org,
          join: m in Membership,
          on: m.org_id == o.id and is_nil(m.ended_at),
          where: m.account_id == ^account.id,
          order_by: o.name
        )
      )

    sole_owner_of(orgs, live_memberships(account), account)
  end

  # Open shared organisations the account owns alone, that have other members.
  defp sole_owner_of(orgs, live, account) do
    for %Org{personal: false, closed_at: nil} = org <- orgs,
        %Membership{role: :owner} <- [live[org.id]],
        others = others(org, account),
        others.members > 0 and others.owners == 0,
        do: org
  end

  defp others(org, account) do
    Repo.one(
      from(m in Orgs.live(),
        where: m.org_id == ^org.id and m.account_id != ^account.id,
        select: %{members: count(m.id), owners: filter(count(m.id), m.role == :owner)}
      )
    )
  end

  # Its personal organisation, any open one it is alone in, and, when it is
  # disabled, any it owns alone.
  defp closes?(%Org{closed_at: closed}, _live, _sole) when closed != nil, do: false
  defp closes?(%Org{personal: true}, _live, _sole), do: true

  defp closes?(org, live, sole) do
    Map.has_key?(live, org.id) and (org in sole or Orgs.member_count(org.id) == 0)
  end

  # One that was never sent, or whose last answer was a refusal. One that is
  # unanswered is left to be sent again, since it may have taken effect: its
  # removal follows it in the lane. A share is an "add" too, and its removal
  # is the membership's.
  defp cancel_adds(account) do
    Repo.update_all(
      from(c in unsent(),
        where: c.kind in [:add_member, :share_port] and c.account_id == ^account.id
      ),
      set: [state: :cancelled, updated_at: DateTime.utc_now()]
    )
  end

  defp unsent do
    from(c in Command,
      where: (c.state == :queued and not c.lost_answer) or c.state == :waiting
    )
  end

  # A network that was never made needs nothing after it either: what follows
  # its creation in its lane has not been sent, since a lane goes in order.
  # A rename is a `put_network` too, so the question is whether any of them
  # was ever sent: once one was, the network may exist, and every command in
  # the lane is kept, in order, ahead of the removals and the closure.
  defp forget_unsent_network(org) do
    sent =
      from(c in Command,
        where: c.lane == ^org.id and c.kind == :put_network,
        where: c.state in [:delivered, :unanswered] or c.lost_answer
      )

    if not Repo.exists?(sent) do
      Repo.update_all(
        from(c in Command, where: c.lane == ^org.id and c.state in ^Command.unfinished()),
        set: [state: :cancelled, updated_at: DateTime.utc_now()]
      )
    end
  end

  # When its creation was sent, and was not refused: it was delivered, or it
  # may have taken effect and is still being sent. Closing a network the
  # control API never made would be answered "not found".
  defp may_exist?(org) do
    Repo.exists?(
      from(c in Command,
        where: c.lane == ^org.id and c.kind == :put_network,
        where: c.state in ^Command.unfinished() or c.state == :delivered
      )
    )
  end

  # Whether an "add" for the account may be in force in this lane: one was
  # delivered, or sent without an answer, and no removal has followed it.
  defp in_force?(org, account) do
    named = from(c in Command, where: c.lane == ^org.id and c.account_id == ^account.id)

    last_add =
      Repo.one(
        from(c in named,
          where: c.kind == :add_member,
          where: c.state in [:delivered, :unanswered] or c.lost_answer,
          select: max(c.seq)
        )
      )

    last_add != nil and
      not Repo.exists?(
        from(c in named,
          where: c.kind == :remove_member and c.seq > ^last_add,
          where: c.state not in [:cancelled, :refused]
        )
      )
  end

  defp remove(org, account, actor), do: Commands.remove_member(org, account.id, actor)

  @doc """
  The last step, once the person is gone from the control API: the account is
  closed, and a deleted one is erased. Called in the transaction that records
  that delivery. Doing it twice changes nothing.
  """
  @spec finish(Ecto.UUID.t()) :: :ok
  def finish(account_id) do
    case Repo.one(from(a in Account, where: a.id == ^account_id, lock: "FOR NO KEY UPDATE")) do
      %Account{state: :closing} = account ->
        now = DateTime.utc_now()

        erased =
          if account.close_reason == :deleted,
            do: [email: nil, label: nil, webauthn_handle: nil],
            else: []

        account
        |> Ecto.Changeset.change([state: :closed, closed_at: now, updated_at: now] ++ erased)
        |> Repo.update!()

        if account.close_reason == :deleted do
          erase_sign_ins(account)
        end

        :ok

      _other ->
        :ok
    end
  end

  # Sign-in links sent to the account's address that still work. Using one
  # would be refused anyway; this way none is left that could.
  defp cancel_links(%Account{email: nil}, _now), do: :ok

  defp cancel_links(account, now) do
    Repo.update_all(
      from(t in EmailToken,
        where: t.email == ^account.email and is_nil(t.used_at) and is_nil(t.cancelled_at)
      ),
      set: [cancelled_at: now]
    )

    :ok
  end

  # A GitHub connection or a passkey registration the account had started.
  # Its sessions are revoked, so neither could finish, but nothing should be
  # left that names it.
  defp forget_ceremonies(account_id) do
    Repo.delete_all(from(s in OAuthState, where: s.account_id == ^account_id))
    Repo.delete_all(from(c in WebauthnChallenge, where: c.account_id == ^account_id))
  end

  # Every way a deleted account could be signed in to. With the GitHub
  # identity gone, that GitHub account is unknown again and may sign up anew.
  defp erase_sign_ins(account) do
    if account.email do
      Repo.delete_all(from(t in EmailToken, where: t.email == ^account.email))
    end

    Repo.delete_all(from(g in GitHubIdentity, where: g.account_id == ^account.id))
    Repo.delete_all(from(p in Passkey, where: p.account_id == ^account.id))
    forget_ceremonies(account.id)
  end

  @doc """
  The organisations whose part of a closing is not in force yet: a lane that
  still has a command naming the account, or closing an organisation it was
  in.
  """
  @spec unfinished(Ecto.UUID.t()) :: [Org.t()]
  def unfinished(account_id) do
    lanes =
      from(c in Command,
        where: c.state in ^Command.unfinished() and not is_nil(c.org_id),
        where:
          c.account_id == ^account_id or
            (c.kind == :close_network and
               c.org_id in subquery(
                 from(m in Membership, where: m.account_id == ^account_id, select: m.org_id)
               )),
        select: c.org_id
      )

    Repo.all(from(o in Org, where: o.id in subquery(lanes), order_by: [o.personal, o.name]))
  end
end
