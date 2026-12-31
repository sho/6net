defmodule SixnetAccounts.Orgs.Invites do
  @moduledoc """
  Invitations to an organisation.

  An owner invites an address, which is sent a mail, or makes a link to share.
  Both give the member role, work once and for seven days. Only the account
  with the invited address may accept an email invitation: holding its link is
  not enough. Anybody signed in may accept a link.

  The token is 32 random bytes, given out once, and kept only as its hash.
  Looking at an invitation (`peek/2`) never uses it up, so a mail scanner that
  opens every link changes nothing. Only `accept/3`, from a POST, does.

  Inviting, revoking and accepting each take the organisation's row, so of two
  acceptances at once one wins, and a revocation and an acceptance at once are
  decided by whichever commits first.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Email
  alias SixnetAccounts.Mailer
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invite
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.RateLimit
  alias SixnetAccounts.Repo
  alias SixnetAccounts.SecretToken

  @days 7
  @open_limit 20

  @doc "How long an invitation works, in days."
  def days, do: @days

  @type error ::
          Orgs.error()
          | :invalid_email
          | :already_member
          | :too_many_invites
          | :org_full
          | {:rate_limited, pos_integer()}

  ## Inviting

  @doc """
  Invites an address, or, with `nil`, makes a link anybody signed in may use.
  Owners of a shared organisation only.

  Returns the token, which is shown or sent once and never again. A mail is
  sent to an invited address once the invitation has been saved. Invitation
  mails are limited for each account that sends them.
  """
  @spec create(Account.t(), Ecto.UUID.t(), String.t() | nil) ::
          {:ok, Invite.t(), token :: String.t()} | {:error, error()}
  def create(%Account{} = actor, org_id, address) do
    with {:ok, email} <- invited_email(address) do
      {text, hash} = SecretToken.new()

      result =
        owned(actor, org_id, fn actor, org ->
          with :ok <- not_a_member(org, email),
               :ok <- room_for_invites(org),
               :ok <- room_for_members(org),
               :ok <- counted(email, actor) do
            invite =
              Repo.insert!(%Invite{
                org_id: org.id,
                invited_by: actor.id,
                email: email,
                token_hash: hash,
                expires_at: DateTime.add(DateTime.utc_now(), @days, :day)
              })

            {:ok, {invite, org, actor}}
          end
        end)

      with {:ok, {invite, org, actor}} <- result do
        if email, do: Mailer.send_invite(text, email, org.name, actor.label)
        {:ok, invite, text}
      end
    end
  end

  defp invited_email(nil), do: {:ok, nil}
  defp invited_email(""), do: {:ok, nil}

  defp invited_email(address) do
    with :error <- Email.canonical(address), do: {:error, :invalid_email}
  end

  defp not_a_member(_org, nil), do: :ok

  defp not_a_member(org, email) do
    member =
      from(m in Orgs.live(),
        join: a in Account,
        on: a.id == m.account_id,
        where: m.org_id == ^org.id and a.email == ^email
      )

    if Repo.exists?(member), do: {:error, :already_member}, else: :ok
  end

  defp room_for_invites(org) do
    open = Repo.aggregate(from(i in Orgs.open_invites(), where: i.org_id == ^org.id), :count)
    if open < @open_limit, do: :ok, else: {:error, :too_many_invites}
  end

  defp room_for_members(org) do
    if Orgs.member_count(org.id) < Orgs.member_limit(), do: :ok, else: {:error, :org_full}
  end

  # Only a mail is counted: a link is sent by its owner, to whom they choose.
  defp counted(nil, _actor), do: :ok
  defp counted(_email, actor), do: RateLimit.hit(:invite_mail_by_account, actor.id)

  @doc "Stops an invitation that has not been accepted from working. Owners only."
  @spec revoke(Account.t(), Ecto.UUID.t(), term()) :: {:ok, Org.t()} | {:error, error()}
  def revoke(%Account{} = actor, org_id, invite_id) do
    owned(actor, org_id, fn _actor, org ->
      with {:ok, id} <- Ecto.UUID.cast(invite_id),
           {1, _rows} <-
             Repo.update_all(
               from(i in Orgs.open_invites(), where: i.id == ^id and i.org_id == ^org.id),
               set: [revoked_at: DateTime.utc_now()]
             ) do
        {:ok, org}
      else
        _none -> {:error, :not_found}
      end
    end)
  end

  @doc "An organisation's invitations that still work, the newest first."
  @spec list_open(Org.t()) :: [Invite.t()]
  def list_open(%Org{id: id}) do
    Repo.all(
      from(i in Orgs.open_invites(),
        where: i.org_id == ^id,
        order_by: [desc: i.inserted_at, desc: i.id]
      )
    )
  end

  defp owned(actor, org_id, fun) do
    Repo.transact(fn ->
      with {:ok, actor} <- Accounts.lock_active(actor.id),
           {:ok, org} <- lock(org_id),
           :ok <- owner(org, actor) do
        fun.(actor, org)
      end
    end)
  end

  defp lock(org_id) do
    with {:ok, id} <- Ecto.UUID.cast(org_id),
         %Org{} = org <- Repo.one(from(o in Org, where: o.id == ^id, lock: "FOR NO KEY UPDATE")) do
      {:ok, org}
    else
      _none -> {:error, :not_found}
    end
  end

  defp owner(%Org{closed_at: closed}, _actor) when closed != nil, do: {:error, :org_closed}
  defp owner(%Org{personal: true}, _actor), do: {:error, :personal}

  defp owner(org, actor) do
    case Repo.one(
           from(m in Orgs.live(), where: m.org_id == ^org.id and m.account_id == ^actor.id)
         ) do
      %Membership{role: :owner} -> :ok
      %Membership{} -> {:error, :not_owner}
      nil -> {:error, :not_found}
    end
  end

  ## Accepting

  @typedoc "What an invitation shows before it is accepted."
  @type preview :: %{
          org: Org.t(),
          invited_by: String.t() | nil,
          for_address: boolean(),
          expires_at: DateTime.t()
        }

  @doc """
  What an invitation is for, without using it. Errors are as `accept/3`'s.
  A token that is not one of ours counts against the caller.
  """
  @spec peek(term(), String.t()) ::
          {:ok, preview()} | {:error, atom() | {:rate_limited, pos_integer()}}
  def peek(text, caller) do
    with {:ok, invite} <- find(text, caller),
         %Org{} = org <- Repo.get(Org, invite.org_id),
         :ok <- usable(invite, org) do
      invited_by =
        Repo.one(from(a in Account, where: a.id == ^invite.invited_by, select: a.label))

      {:ok,
       %{
         org: org,
         invited_by: invited_by,
         for_address: invite.email != nil,
         expires_at: invite.expires_at
       }}
    end
  end

  @doc """
  Whether the account could accept an invitation now, without using it or
  holding anything: `accept/3` may still answer otherwise. Errors are as
  `accept/3`'s, the invited address among them, which `peek/2` does not look at.
  """
  @spec open_to(Account.t(), term(), String.t()) ::
          {:ok, :open | :already_member, Org.t()}
          | {:error, atom() | {:rate_limited, pos_integer()}}
  def open_to(%Account{} = account, text, caller) do
    with {:ok, invite} <- find(text, caller),
         org = Repo.get!(Org, invite.org_id),
         {:ok, standing} <- standing(account, org, invite),
         do: {:ok, standing, org}
  end

  defp standing(%Account{state: state}, _org, _invite) when state != :active,
    do: {:error, :account_closed}

  defp standing(account, org, invite) do
    cond do
      org.closed_at != nil -> {:error, :org_closed}
      member?(org, account) -> {:ok, :already_member}
      true -> with :ok <- may_join(account, org, invite), do: {:ok, :open}
    end
  end

  @doc """
  Accepts an invitation, as a member, in one transaction: the account must be
  active, and the invitation still open, for this account, and for an
  organisation with room.

  An account that is already a member is told so, as a success, and does not
  use the invitation up. So the same account accepting twice at once has one
  membership and two successes; another account is told it was used.

  `{:ok, :joined, org}` wrote a command to the organisation's lane: deliver it
  once this has returned.
  """
  @spec accept(Account.t(), term(), String.t()) ::
          {:ok, :joined | :already_member, Org.t()}
          | {:error, atom() | {:rate_limited, pos_integer()}}
  def accept(%Account{id: account_id}, text, caller) do
    with {:ok, found} <- find(text, caller) do
      Repo.transact(fn ->
        with {:ok, account} <- Accounts.lock_active(account_id),
             org = Orgs.lock(found.org_id),
             invite = Repo.get!(Invite, found.id) do
          take_place(account, org, invite)
        end
      end)
      |> case do
        {:ok, {result, org}} -> {:ok, result, org}
        error -> error
      end
    end
  end

  defp take_place(account, org, invite) do
    with {:ok, standing} <- standing(account, org, invite) do
      case standing do
        :already_member -> {:ok, {:already_member, org}}
        :open -> join_now(account, org, invite)
      end
    end
  end

  defp member?(org, account) do
    Repo.exists?(
      from(m in Orgs.live(), where: m.org_id == ^org.id and m.account_id == ^account.id)
    )
  end

  defp join_now(account, org, invite) do
    with :ok <- use_up(invite, account) do
      Repo.insert!(%Membership{org_id: org.id, account_id: account.id, role: :member})
      Commands.add_member(org, account, Commands.actor(account))
      {:ok, {:joined, org}}
    end
  end

  defp may_join(account, org, invite) do
    with :ok <- usable(invite, org),
         :ok <- addressed_to(invite, account),
         do: room_for_members(org)
  end

  defp usable(%Invite{} = invite, %Org{} = org) do
    cond do
      org.closed_at != nil -> {:error, :org_closed}
      invite.accepted_at != nil or invite.revoked_at != nil -> {:error, :invite_used}
      DateTime.compare(invite.expires_at, DateTime.utc_now()) != :gt -> {:error, :invite_expired}
      true -> :ok
    end
  end

  defp addressed_to(%Invite{email: nil}, _account), do: :ok
  defp addressed_to(%Invite{email: email}, %Account{email: email}), do: :ok
  defp addressed_to(%Invite{}, _account), do: {:error, :wrong_account}

  # The organisation is held, so this cannot fail on a race. It says so if it does.
  defp use_up(invite, account) do
    now = DateTime.utc_now()

    query =
      from(i in Orgs.open_invites(), where: i.id == ^invite.id)

    case Repo.update_all(query, set: [accepted_at: now, accepted_by: account.id]) do
      {1, _rows} -> :ok
      {0, _rows} -> {:error, :invite_used}
    end
  end

  defp find(text, caller) do
    with :ok <- RateLimit.check(:failed_attempt_by_caller, caller) do
      with {:ok, hash} <- SecretToken.hash_of(text),
           %Invite{} = invite <- Repo.get_by(Invite, token_hash: hash) do
        {:ok, invite}
      else
        _not_ours ->
          RateLimit.hit(:failed_attempt_by_caller, caller)
          {:error, :invalid_invite}
      end
    end
  end

  ## Cleaning up

  @doc """
  Deletes invitations that stopped working over 30 days ago. They can do
  nothing, and an email invitation holds an address that may belong to
  nobody here.
  """
  @spec prune() :: :ok
  def prune do
    before = DateTime.add(DateTime.utc_now(), -30, :day)

    Repo.delete_all(
      from(i in Invite,
        where: i.expires_at < ^before or i.accepted_at < ^before or i.revoked_at < ^before
      )
    )

    :ok
  end
end
