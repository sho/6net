defmodule SixnetAccounts.Orgs do
  @moduledoc """
  Organisations and who is in them.

  Everybody has a personal organisation, made with their account. It is only a
  record here until their first device: `request_network/1` is what asks the
  control API for its network, because a network uses up an address prefix for
  good and an account that never joins a device should not. An organisation
  made on purpose (`create/2`) asks for its network at once.

  ## One lock

  Every change takes the organisation's row first (`lock/1`), so the commands
  it writes for the control API are in the order the changes were made, and
  every count against a limit, such as the last owner, is exact. A change that
  also needs the account's row takes that before it
  (`SixnetAccounts.Accounts.lock_active/1`), and several organisations are
  taken in the order of their ids.

  Each change returns the lanes it wrote to. Deliver them once the
  transaction has committed (`SixnetAccounts.Control.deliver/1`).
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Cli.Shares
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Invite
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.NetworkBudget
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Slug
  alias SixnetAccounts.Repo

  @name_length 64
  # Organisations one account may own, besides its personal one.
  @owned_limit 3
  @member_limit 50

  @type error ::
          :account_closed
          | :not_found
          | :not_owner
          | :not_member
          | :org_closed
          | :personal
          | :last_owner
          | :invalid_name
          | :too_many_orgs
          | :no_networks_left_today

  @doc "How many members an organisation may have."
  def member_limit, do: @member_limit

  @doc "How many organisations one account may own, besides its personal one."
  def owned_limit, do: @owned_limit

  ## Making one

  @doc """
  Makes an account's personal organisation, with the account as its owner.
  Nothing is asked of the control API.
  """
  @spec create_personal(Account.t()) :: {:ok, Org.t()}
  def create_personal(%Account{} = account) do
    true = Repo.in_transaction?()
    org = insert_org(personal_name(account.label), personal: true)
    Repo.insert!(%Membership{org_id: org.id, account_id: account.id, role: :owner})
    {:ok, org}
  end

  @doc """
  The name an account's personal organisation starts with: its label, with
  the first letter capitalised.

  An address may hold marks that a name may not, because names are sent in
  mails. The database counts a name's length in code points, and capitalising
  can turn one into several (`ΐ` is three), so the name is cut by code points,
  after capitalising.
  """
  @spec personal_name(String.t()) :: String.t()
  def personal_name(label) do
    {first, rest} = label |> String.replace(~r/[\/:\p{C}]/u, "-") |> String.split_at(1)

    (String.upcase(first) <> rest)
    |> String.codepoints()
    |> Enum.take(@name_length)
    |> Enum.join()
  end

  @doc """
  Makes an organisation, with the account as its owner, and asks for its
  network at once. The day's networks and the account's organisations are
  limited.
  """
  @spec create(Account.t(), term()) :: {:ok, Org.t()} | {:error, error()}
  def create(%Account{id: account_id}, name) do
    with {:ok, name} <- check_name(name) do
      Repo.transact(fn ->
        with {:ok, account} <- Accounts.lock_active(account_id),
             :ok <- room_to_own(account),
             :ok <- NetworkBudget.reserve() do
          org = insert_org(name, personal: false, network_requested_at: DateTime.utc_now())
          Repo.insert!(%Membership{org_id: org.id, account_id: account.id, role: :owner})
          actor = Commands.actor(account)
          Commands.put_network(org, actor)
          Commands.add_member(org, account, actor)
          {:ok, org}
        end
      end)
    end
  end

  # Two creations at once by one account take turns, so the count is exact.
  defp room_to_own(account) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))", [
      "orgs owned:" <> account.id
    ])

    owned =
      Repo.aggregate(
        from(m in live(),
          join: o in Org,
          on: o.id == m.org_id,
          where: m.account_id == ^account.id and m.role == :owner,
          where: not o.personal and is_nil(o.closed_at)
        ),
        :count
      )

    if owned < @owned_limit, do: :ok, else: {:error, :too_many_orgs}
  end

  @doc """
  A name an organisation may have, trimmed: 1 to 64 characters, with no `/`,
  `:`, line break or other control character, since names are sent in mails.
  """
  @spec check_name(term()) :: {:ok, String.t()} | {:error, :invalid_name}
  def check_name(name) when is_binary(name) do
    with true <- String.valid?(name),
         name = String.trim(name),
         count when count in 1..@name_length <- length(String.codepoints(name)),
         false <- name =~ ~r/[\/:]|\p{C}/u do
      {:ok, name}
    else
      _not_a_name -> {:error, :invalid_name}
    end
  end

  def check_name(_other), do: {:error, :invalid_name}

  # The random part makes a taken slug unlikely, and another try settles it.
  defp insert_org(name, fields, tries \\ 5) when tries > 0 do
    now = DateTime.utc_now()

    row =
      Map.merge(Map.new(fields), %{
        id: UUIDv7.generate(),
        name: name,
        slug: Slug.new(name),
        inserted_at: now,
        updated_at: now
      })

    case Repo.insert_all(Org, [row],
           on_conflict: :nothing,
           conflict_target: :slug,
           returning: true
         ) do
      {1, [org]} -> org
      {0, _taken} -> insert_org(name, fields, tries - 1)
    end
  end

  ## Reading

  @doc "An account's personal organisation."
  @spec personal(Account.t()) :: Org.t()
  def personal(%Account{id: id}) do
    Repo.one!(
      from(o in Org,
        join: m in Membership,
        on: m.org_id == o.id,
        where: o.personal and m.account_id == ^id
      )
    )
  end

  @doc "The open organisations an account is in, its personal one first, with its role in each."
  @spec list(Account.t()) :: [{Org.t(), atom()}]
  def list(%Account{id: id}) do
    Repo.all(
      from(o in Org,
        join: m in Membership,
        on: m.org_id == o.id and is_nil(m.ended_at),
        where: m.account_id == ^id and is_nil(o.closed_at),
        order_by: [desc: o.personal, asc: o.name, asc: o.id],
        select: {o, m.role}
      )
    )
  end

  @doc """
  An open organisation the account is a member of, by its slug, with the
  account's role. Anything else is `:not_found`, so nobody learns of an
  organisation they are not in. A slug with a NUL byte is no organisation's,
  and the database takes none in a text, so it is not asked for one.
  """
  @spec for_member(Account.t(), term()) ::
          {:ok, Org.t(), atom()} | {:error, :not_found}
  def for_member(%Account{} = account, slug) when is_binary(slug) do
    if String.contains?(slug, <<0>>),
      do: {:error, :not_found},
      else: membership_by_slug(account, slug)
  end

  def for_member(_account, _slug), do: {:error, :not_found}

  defp membership_by_slug(%Account{id: id}, slug) do
    query =
      from(o in Org,
        join: m in Membership,
        on: m.org_id == o.id and is_nil(m.ended_at),
        where: o.slug == ^slug and m.account_id == ^id and is_nil(o.closed_at),
        select: {o, m.role}
      )

    case Repo.one(query) do
      {org, role} -> {:ok, org, role}
      nil -> {:error, :not_found}
    end
  end

  @doc "Its live members, owners first, with the label of each."
  @spec members(Org.t()) :: [%{account_id: Ecto.UUID.t(), label: String.t(), role: atom()}]
  def members(%Org{id: id}) do
    from(m in live(),
      join: a in Account,
      on: a.id == m.account_id,
      where: m.org_id == ^id,
      order_by: [a.label, a.id],
      select: %{account_id: a.id, label: a.label, role: m.role}
    )
    |> Repo.all()
    |> Enum.sort_by(&(&1.role != :owner))
  end

  @doc """
  The devices that have an address in it, as the control API last listed
  them, with their owners' labels.
  """
  @spec devices(Org.t()) :: [
          %{
            node_id: Ecto.UUID.t(),
            name: String.t() | nil,
            account_id: Ecto.UUID.t(),
            owner: String.t() | nil,
            address: String.t()
          }
        ]
  def devices(%Org{id: id}) do
    Repo.all(
      from(a in DeviceAddress,
        join: d in Device,
        on: d.node_id == a.node_id,
        join: o in Account,
        on: o.id == d.account_id,
        where: a.org_id == ^id and is_nil(d.removed_at),
        order_by: [o.label, d.name, d.node_id],
        select: %{
          node_id: d.node_id,
          name: d.name,
          account_id: o.id,
          owner: o.label,
          address: a.address
        }
      )
    )
  end

  @doc "The organisation's row, held until the transaction ends."
  @spec lock(Ecto.UUID.t()) :: Org.t()
  def lock(org_id) do
    true = Repo.in_transaction?()
    Repo.one!(from(o in Org, where: o.id == ^org_id, lock: "FOR NO KEY UPDATE"))
  end

  @doc "Memberships that have not ended."
  def live, do: from(m in Membership, where: is_nil(m.ended_at))

  defp live_membership(org_id, account_id) do
    Repo.one(from(m in live(), where: m.org_id == ^org_id and m.account_id == ^account_id))
  end

  defp owners(org_id),
    do: Repo.aggregate(from(m in live(), where: m.org_id == ^org_id and m.role == :owner), :count)

  @doc "How many live members it has. Call it holding the organisation."
  @spec member_count(Ecto.UUID.t()) :: non_neg_integer()
  def member_count(org_id),
    do: Repo.aggregate(from(m in live(), where: m.org_id == ^org_id), :count)

  ## The first device

  @doc """
  Asks for a personal organisation's network, and for its owner to be in it.
  Once asked, it is not asked again.

  Call it in the transaction that records the first device's enrolment, and
  deliver the organisation's lane once that has committed
  (`SixnetAccounts.Control.deliver/1`).
  """
  @spec request_network(Account.t()) ::
          {:ok, Org.t()} | {:error, :account_closed | :no_networks_left_today}
  def request_network(%Account{} = account) do
    true = Repo.in_transaction?()

    with {:ok, account} <- Accounts.lock_active(account.id) do
      case lock(personal(account).id) do
        %Org{network_requested_at: nil} = org -> request_network(org, account)
        org -> {:ok, org}
      end
    end
  end

  defp request_network(org, account) do
    with :ok <- NetworkBudget.reserve() do
      org =
        org
        |> Ecto.Changeset.change(network_requested_at: DateTime.utc_now())
        |> Repo.update!()

      actor = Commands.actor(account)
      Commands.put_network(org, actor)
      Commands.add_member(org, account, actor)
      {:ok, org}
    end
  end

  ## Changing one

  @doc "Renames it. Owners only."
  @spec rename(Account.t(), Ecto.UUID.t(), term()) :: {:ok, Org.t()} | {:error, error()}
  def rename(%Account{} = actor, org_id, name) do
    with {:ok, name} <- check_name(name) do
      as_owner(actor, org_id, fn actor, org ->
        org = org |> Ecto.Changeset.change(name: name) |> Repo.update!()
        if org.network_requested_at, do: Commands.rename_network(org, Commands.actor(actor))
        {:ok, org}
      end)
    end
  end

  @doc """
  Makes a member an owner, or an owner a member. Owners only. The last owner
  cannot be made a member. The control API does not know roles, so nothing is
  sent.
  """
  @spec set_role(Account.t(), Ecto.UUID.t(), Ecto.UUID.t(), term()) ::
          {:ok, Org.t()} | {:error, error() | :invalid_role}
  def set_role(%Account{} = actor, org_id, account_id, role) do
    with {:ok, role} <- role(role) do
      as_owner(actor, org_id, fn _actor, org ->
        with :ok <- shared(org),
             {:ok, membership} <- member(org, account_id),
             :ok <- not_last_owner(org, membership, role) do
          membership |> Ecto.Changeset.change(role: role) |> Repo.update!()
          {:ok, org}
        end
      end)
    end
  end

  defp role(role) when role in [:owner, :member], do: {:ok, role}
  defp role("owner"), do: {:ok, :owner}
  defp role("member"), do: {:ok, :member}
  defp role(_other), do: {:error, :invalid_role}

  @doc """
  Takes a member out. Owners only, and not the last owner. The member's
  devices lose their address there, and their shares there are withdrawn.
  """
  @spec remove_member(Account.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, Org.t()} | {:error, error()}
  def remove_member(%Account{} = actor, org_id, account_id) do
    as_owner(actor, org_id, fn actor, org ->
      with :ok <- shared(org),
           {:ok, membership} <- member(org, account_id),
           :ok <- not_last_owner(org, membership, :member) do
        end_membership(org, membership, Commands.actor(actor))
        {:ok, org}
      end
    end)
  end

  @doc "Leaves an organisation. Not a personal one, and not as its last owner."
  @spec leave(Account.t(), Ecto.UUID.t()) :: {:ok, Org.t()} | {:error, error()}
  def leave(%Account{id: account_id}, org_id) do
    Repo.transact(fn ->
      with {:ok, account} <- Accounts.lock_active(account_id),
           {:ok, org} <- lock_existing(org_id),
           :ok <- open(org),
           :ok <- shared(org),
           {:ok, membership} <- member(org, account.id),
           :ok <- not_last_owner(org, membership, :member) do
        end_membership(org, membership, Commands.actor(account))
        {:ok, org}
      end
    end)
  end

  @doc """
  Closes a shared organisation for good. Owners only. Its open invitations stop
  working. Its members keep their place in it here, as they do in the control
  API, so that closing an account later still removes them from it by name.
  """
  @spec close(Account.t(), Ecto.UUID.t()) :: {:ok, Org.t()} | {:error, error()}
  def close(%Account{} = actor, org_id) do
    as_owner(actor, org_id, fn actor, org ->
      with :ok <- shared(org) do
        {:ok, close_here(org, Commands.actor(actor))}
      end
    end)
  end

  @doc """
  Marks an organisation closed, ends its invitations and, if its network may
  exist, closes that. The caller holds the organisation.

  `network: false` says that its network was never made, though it was asked
  for, so that nothing is sent. Other options are `Commands`'.
  """
  @spec close_here(Org.t(), Commands.actor(), keyword()) :: Org.t()
  def close_here(%Org{} = org, actor, opts \\ []) do
    {network?, opts} = Keyword.pop(opts, :network, org.network_requested_at != nil)
    now = DateTime.utc_now()
    org = org |> Ecto.Changeset.change(closed_at: now) |> Repo.update!()

    Repo.update_all(from(i in open_invites(), where: i.org_id == ^org.id),
      set: [revoked_at: now]
    )

    Shares.withdraw_org(org.id, now)
    if network?, do: Commands.close_network(org, actor, opts)
    org
  end

  @doc "Invitations that can still be accepted."
  def open_invites do
    now = DateTime.utc_now()

    from(i in Invite,
      where: is_nil(i.accepted_at) and is_nil(i.revoked_at) and i.expires_at > ^now
    )
  end

  # Ends a membership here, and asks the control API to end it there. The
  # member's shares in it are withdrawn here, and any not sent yet are
  # cancelled; the control API withdraws the rest itself as the membership
  # ends, which follows them in the lane. Coming back restores none of them.
  defp end_membership(org, membership, actor) do
    now = DateTime.utc_now()
    membership |> Ecto.Changeset.change(ended_at: now) |> Repo.update!()
    Shares.withdraw_all(org.id, membership.account_id, now)

    if org.network_requested_at, do: Commands.remove_member(org, membership.account_id, actor)
    :ok
  end

  defp as_owner(%Account{id: actor_id}, org_id, fun) do
    Repo.transact(fn ->
      with {:ok, actor} <- Accounts.lock_active(actor_id),
           {:ok, org} <- lock_existing(org_id),
           :ok <- open(org),
           {:ok, %Membership{role: :owner}} <- member(org, actor.id) do
        fun.(actor, org)
      else
        {:ok, %Membership{}} -> {:error, :not_owner}
        {:error, :not_member} -> {:error, :not_found}
        {:error, _reason} = error -> error
      end
    end)
  end

  defp lock_existing(org_id) do
    case Ecto.UUID.cast(org_id) do
      {:ok, id} ->
        case Repo.one(from(o in Org, where: o.id == ^id, lock: "FOR NO KEY UPDATE")) do
          nil -> {:error, :not_found}
          org -> {:ok, org}
        end

      :error ->
        {:error, :not_found}
    end
  end

  defp open(%Org{closed_at: nil}), do: :ok
  defp open(%Org{}), do: {:error, :org_closed}

  defp shared(%Org{personal: false}), do: :ok
  defp shared(%Org{personal: true}), do: {:error, :personal}

  defp member(org, account_id) do
    with {:ok, id} <- Ecto.UUID.cast(account_id),
         %Membership{} = membership <- live_membership(org.id, id) do
      {:ok, membership}
    else
      _none -> {:error, :not_member}
    end
  end

  # The organisation is held, so two owners who each unmake the other, or
  # leave, at once take turns, and the second finds one owner left.
  defp not_last_owner(org, %Membership{role: :owner}, :member) do
    if owners(org.id) > 1, do: :ok, else: {:error, :last_owner}
  end

  defp not_last_owner(_org, _membership, _role), do: :ok

  ## How it stands

  @typedoc """
  How an organisation's network stands:

    * `:none` - it has not been asked for;
    * `:in_force` - the control API has done everything asked of it;
    * `:taking_effect` - something is still on its way there;
    * `:no_room` - the control API has no prefix for it, and it is asked again;
    * `:held` - nothing is being sent until an operator has looked.
  """
  @type network_status :: :none | :in_force | :taking_effect | :no_room | :held

  @spec network_status(Org.t()) :: network_status()
  def network_status(%Org{network_requested_at: nil}), do: :none

  def network_status(%Org{id: id}) do
    case Commands.lane_status(id) do
      :empty -> :in_force
      status -> status
    end
  end
end
