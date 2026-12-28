defmodule SixnetAccounts.Cli.Devices do
  @moduledoc """
  A person's devices: listing them, binding a CLI token to the one it
  enrolled, and removing one.

  A device belongs to its person. Only they can remove it, from the web or
  from the device itself, and removing it takes it out of every network of
  ours at once (`DELETE /networks/N/nodes/D`, in the personal organisation's
  lane). The CLI token bound to it ends with it.

  A machine may be on 6net for another service as well, with the same key.
  Removing it here ends only what we gave it: the control API revokes the
  node itself when nobody else has it, and does not tell us which it was.

  When a device was last seen is not kept here: the control API does not say
  in its events, so a copy would go stale. It is read from the personal
  network's node list when somebody asks, and left out if the control API
  does not answer.

  ## A claim, and when it was made

  A node is one device however many accounts and tenants have had it, so
  what an account has is a claim on it. The control API says of each node it
  lists which enrolment made our claim on it (`enrollment_id`) and when
  (`registered_at`): `claim/1` reads both. The enrolment names the claim.
  Two readings of a node are the same claim when they name the same
  enrolment, and a removal takes that enrolment back, which ends that claim
  and no later one (`SixnetAccounts.Control.Commands`).

  The time is never taken from anywhere else. The time in a node's id is
  when it first registered with anybody, which for a machine that was on
  6net already is long before the account came to have it. A node whose
  `registered_at` is missing or unreadable has no known time, and whatever
  asks treats it as the worse case: a binding is refused, and a hold covers
  it.

  That time is by another host's clock, while the times it is set against
  here are by this one's. So it is compared with `registered_since?/2` and
  `registered_within?/3`, which cut both to the millisecond and allow five
  seconds either way.

  ## A token the last account left on the node

  A CLI token stays bound to the node it enrolled, and the node may be
  another account's since. Such a token is ended when the account that has
  the node now binds its own (`bind/3`) or signs in from the device
  (`SixnetAccounts.Cli.DeviceAuth`), and when the events reader writes the
  node as that account's (`SixnetAccounts.Control.Events`).

  Each of those ends it only on what the control API says of the node in
  answer to that request, never on a row kept here: ending a token may hold
  its account's enrolling, and one account is not to do that to another on
  a row that may be out of date. Removing a device ends the remover's own
  tokens and nobody else's.

  Ending a token takes its account's row. So each of these looks first at
  which accounts have a token bound to the node
  (`SixnetAccounts.Cli.Tokens.holders/1`), and takes those accounts' rows
  together with its own, in the order of their ids, before it takes any
  token's row. A token bound in between by an account whose row is not held
  is left as it is.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Cli.Shares
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Repo

  @read_ms 5_000

  ## Listing

  @type listed :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          first_seen_at: DateTime.t(),
          sign_in_expires_at: DateTime.t() | nil,
          expired: boolean(),
          removing: boolean(),
          needs_attention: boolean(),
          last_seen_at: String.t() | nil,
          shares: [SixnetAccounts.Cli.Shares.live()],
          addresses: [
            %{org_id: Ecto.UUID.t(), slug: String.t(), name: String.t(), address: String.t()}
          ]
        }

  @doc """
  The account's devices, the first seen first, each with its address in each
  organisation, and, as the control API has them now, when it last saw each
  and the ports each shares. `live: false` leaves out the calls that ask.
  `sign_in_expires_at` is when its sign-in lapses, and `expired` whether it
  has (`SixnetAccounts.Cli.DeviceExpiry`).

  `needs_attention` is a device that was to be removed and could not be
  (`SixnetAccounts.Orgs.Device`): it is still on 6net, and an operator has
  been told.
  """
  @spec list(Account.t(), keyword()) :: [listed()]
  def list(%Account{id: id} = account, opts \\ []) do
    devices =
      Repo.all(
        from(d in Device,
          where: d.account_id == ^id and is_nil(d.removed_at),
          order_by: [d.first_seen_at, d.node_id]
        )
      )

    ids = Enum.map(devices, & &1.node_id)

    addresses =
      Repo.all(
        from(a in DeviceAddress,
          join: o in Org,
          on: o.id == a.org_id,
          # Only where the account is a member now: an address is a fact about
          # an organisation, and is its members' to read.
          join: m in Membership,
          on: m.org_id == o.id and m.account_id == ^id and is_nil(m.ended_at),
          where: a.node_id in ^ids and is_nil(o.closed_at),
          order_by: [desc: o.personal, asc: o.name, asc: o.id],
          select: {a.node_id, %{org_id: o.id, slug: o.slug, name: o.name, address: a.address}}
        )
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    removing = removing(id)

    {seen, shares} =
      if devices != [] and Keyword.get(opts, :live, true),
        do: live(account, ids),
        else: {%{}, %{}}

    now = DateTime.utc_now()

    for device <- devices do
      removing = removing?(removing, device)

      %{
        node_id: device.node_id,
        name: device.name,
        first_seen_at: device.first_seen_at,
        sign_in_expires_at: device.sign_in_expires_at,
        expired: DeviceExpiry.lapsed?(device.sign_in_expires_at, now),
        removing: removing,
        needs_attention: not removing and not is_nil(device.removal_refused_at),
        last_seen_at: seen[device.node_id],
        shares: Map.get(shares, device.node_id, []),
        addresses: Map.get(addresses, device.node_id, [])
      }
    end
  end

  # The removals still on their way for the account: each one's node, and the
  # claim on it that it names, if it names one.
  defp removing(account_id) do
    Repo.all(
      from(c in Command,
        where: c.account_id == ^account_id and c.kind == :remove_device,
        where: c.state in ^Command.unfinished(),
        select: {fragment("?->>'node_id'", c.body), fragment("?->>'enrollment_id'", c.body)}
      )
    )
  end

  # As `SixnetAccounts.Control.Commands.removing_device?/2` has it: a removal
  # is of this device when it names the claim the row is, or names none, or
  # the row does not say which claim it is. One that names an earlier claim
  # on the same node is not a removal of this one.
  defp removing?(removing, %Device{node_id: node_id, enrollment_id: claim}) do
    Enum.any?(removing, fn {node, named} ->
      node == node_id and (is_nil(named) or is_nil(claim) or named == claim)
    end)
  end

  # Each organisation's node list, read once: when each device was last seen
  # (every device of a person's is in their personal network), and what it
  # shares in each.
  defp live(account, ids) do
    listings = Shares.listings(account)
    personal = Orgs.personal(account)

    seen =
      for %{"node_id" => node, "presence" => %{"last_seen_at" => at}} <-
            Map.get(listings, personal.id, []),
          is_binary(node) and is_binary(at),
          into: %{},
          do: {node, at}

    {seen, Shares.live(listings, ids)}
  end

  ## Reading one node

  @doc """
  One node of a network, as the control API has it now:
  `{:error, :not_found}` when it is not there, and `{:error, :unknown}` when
  the control API did not answer.
  """
  @spec read_node(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, map()} | {:error, :not_found | :unknown}
  def read_node(org_id, node_id) do
    case Client.call(%{method: :get, path: "/networks/#{org_id}/nodes/#{node_id}"},
           timeout_ms: @read_ms
         ) do
      {:ok, %Answer{status: 200, body: %{"node_id" => ^node_id} = node}} -> {:ok, node}
      {:ok, %Answer{status: 404, error: "not_found"}} -> {:error, :not_found}
      _other -> {:error, :unknown}
    end
  end

  @doc """
  Whether the control API says, now, that the node is the account's: in its
  personal network, and owned by it. `:unknown` when it does not answer.
  """
  @spec owns?(Account.t(), Ecto.UUID.t()) :: boolean() | :unknown
  def owns?(%Account{id: account_id} = account, node_id) do
    case read_node(Orgs.personal(account).id, node_id) do
      {:ok, node} -> owner(node) == account_id
      {:error, :not_found} -> false
      {:error, :unknown} -> :unknown
    end
  end

  @typedoc "Our claim on a node, as the control API lists it. See the module's documentation."
  @type claim :: %{enrollment_id: Ecto.UUID.t() | nil, registered_at: DateTime.t() | nil}

  @doc """
  The claim a listed node is: the enrolment that made it and when, each nil
  where the control API does not say or what it says cannot be read.
  """
  @spec claim(map()) :: claim()
  def claim(%{} = node) do
    %{
      enrollment_id: uuid(node["enrollment_id"]),
      registered_at:
        case registered_at(node) do
          {:ok, at} -> at
          :error -> nil
        end
    }
  end

  defp uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  @doc """
  When the account came to have a node, by the control API's clock: its
  `registered_at`, and nothing else. `:error` when it does not say.
  """
  @spec registered_at(map()) :: {:ok, DateTime.t()} | :error
  def registered_at(%{"registered_at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      # However many digits it was written with: it is kept to the microsecond.
      {:ok, %DateTime{microsecond: {us, _digits}} = at, _offset} ->
        {:ok, %{at | microsecond: {us, 6}}}

      _other ->
        :error
    end
  end

  def registered_at(_other), do: :error

  # How far the control API's clock may be from this one's.
  @skew_seconds 5

  @doc "How far the control API's clock may be from this one's, in seconds."
  @spec skew_seconds() :: pos_integer()
  def skew_seconds, do: @skew_seconds

  @doc """
  Whether a node registered at `registered`, by the control API's clock, did
  so no earlier than `since`, by this one's.
  """
  @spec registered_since?(DateTime.t(), DateTime.t()) :: boolean()
  def registered_since?(registered, since),
    do: DateTime.compare(ms(registered), DateTime.add(ms(since), -@skew_seconds)) != :lt

  @doc """
  Whether a node registered at `registered`, by the control API's clock, did
  so between `from` and `until`, by this one's.
  """
  @spec registered_within?(DateTime.t(), DateTime.t(), DateTime.t()) :: boolean()
  def registered_within?(registered, from, until) do
    registered_since?(registered, from) and
      DateTime.compare(ms(registered), DateTime.add(ms(until), @skew_seconds)) != :gt
  end

  defp ms(at), do: DateTime.truncate(at, :millisecond)

  defp owner(%{"owner" => %{"kind" => "user", "id" => id}}), do: id
  defp owner(_node), do: nil

  ## Binding a token

  @doc """
  Binds the token to the device it enrolled, once. The personal network's
  node must be owned by the account, bound to no other live token of the
  account's, and have come to the account after this token's first enrolment
  began: registered with its key, or, for a machine that was on 6net
  already, attached with its nonce. The control API's `registered_at` says
  when either happened, and a node it gives no time for is not bound
  (`:unknown`).

  A token of another account's that is still bound to the node is ended:
  the node was that account's, and the control API has just said, to this
  request, that it is this one's. When the control API does not answer
  (`:unknown`), or says the node is nobody's or somebody else's
  (`:not_found`), nothing is ended.

  ## A node the account has, that its network does not list yet

  A machine that was on 6net already is the account's as soon as the control
  API accepts its attach, and is listed in the personal network only once
  the job that gives it an address there has run. A binding asked for in
  between is `:not_listed_yet`, which the CLI is told to ask again, and not
  `:not_found`, which is a refusal (`awaited/2`).

  The two are told apart by the account's own claim and nothing else. The
  control API is asked for the node by itself, and the answer is used only
  when it says the node is this account's, live and in force. A node that is
  another account's, was this account's once, or is nobody's is answered
  `:not_found` as before, whatever else the control API said of it.
  """
  @spec bind(Account.t(), CliToken.t(), term()) ::
          {:ok, :bound | :already_bound}
          | {:error,
             :invalid_node
             | :already_joined
             | :not_enrolled
             | :not_found
             | :not_listed_yet
             | :unknown
             | :too_early
             | :bound_elsewhere
             | :token_ended
             | :account_closed}
  def bind(%Account{} = account, %CliToken{} = token, node_id) do
    with {:ok, node_id} <- cast(node_id),
         :ok <- unbound(token, node_id),
         {:ok, enrolled_at} <- enrolled_at(token),
         {:ok, node} <- listed(account, node_id),
         true <- owner(node) == account.id || {:error, :not_found},
         {:ok, registered} <- registered_at(node) |> or_error(:unknown),
         true <- registered_since?(registered, enrolled_at) || {:error, :too_early} do
      write_binding(account, token, node_id)
    else
      {:already_bound, _node} -> {:ok, :already_bound}
      {:error, _reason} = error -> error
    end
  end

  defp cast(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid_node}
    end
  end

  # The node as the personal network lists it. One it does not list is asked
  # after once more, by itself, to say whether asking again is any use.
  defp listed(%Account{} = account, node_id) do
    with {:error, :not_found} <- read_node(Orgs.personal(account).id, node_id),
         do: {:error, awaited(account, node_id)}
  end

  # Why the personal network does not list the node: `:not_listed_yet` when
  # the account has it and its address is still to come, `:not_found` when
  # there is nothing to wait for, and `:unknown` when the control API does
  # not say.
  #
  # `GET /nodes/N` answers for a node the tenant has or had, in any network
  # or none, with whose it is by the tenant's own claim. That tenant is every
  # account here, so the answer may be about somebody else's device. Only one
  # thing in it is used: that the claim is this account's, the node and the
  # claim are live, and the claim has not lapsed. Every other answer for a
  # node, whoever has it, is the `:not_found` that no node at all is, so a
  # caller learns of a node only that it is their own.
  #
  # A lapsed claim's device has lost its addresses and gets them back by
  # signing in again, not by waiting; one whose networks are all closed gets
  # none. Neither is waited for. A field the control API leaves out is not
  # taken for the answer that waits.
  defp awaited(%Account{id: account_id}, node_id) do
    case Client.call(%{method: :get, path: "/nodes/#{node_id}"}, timeout_ms: @read_ms) do
      {:ok,
       %Answer{
         status: 200,
         body: %{
           "id" => ^node_id,
           "status" => "active",
           "owner" => %{"kind" => "user", "id" => ^account_id},
           "claim_lapsed" => false,
           "control_closed" => false
         }
       }} ->
        :not_listed_yet

      {:ok, %Answer{status: 200, body: %{"id" => ^node_id}}} ->
        :not_found

      {:ok, %Answer{status: 404, error: "not_found"}} ->
        :not_found

      _other ->
        :unknown
    end
  end

  defp or_error(:error, reason), do: {:error, reason}
  defp or_error(ok, _reason), do: ok

  defp unbound(%CliToken{node_id: nil}, _node_id), do: :ok
  defp unbound(%CliToken{node_id: node_id}, node_id), do: {:already_bound, node_id}
  defp unbound(%CliToken{}, _other), do: {:error, :already_joined}

  # When this token's first enrolment that was given a key began.
  defp enrolled_at(token) do
    case Repo.one(
           from(e in Enrolment,
             where: e.cli_token_id == ^token.id and not is_nil(e.minted_at),
             select: min(e.started_at)
           )
         ) do
      nil -> {:error, :not_enrolled}
      at -> {:ok, at}
    end
  end

  # A token of another account's that is still bound to the node is ended
  # here, and only here on the control API's word: `bind/3` has just read
  # that the node is this account's. That account's row is taken with this
  # one's, in the order of their ids and before any token's
  # (`Tokens.lock_accounts/3`), since ending a token may hold its account's
  # enrolling.
  defp write_binding(account, token, node_id) do
    others = Tokens.holders(node_id) -- [account.id]

    Repo.transact(fn ->
      with {:ok, _account} <- Tokens.lock_accounts(account.id, others, &Accounts.lock_active/1),
           {:ok, token} <- Tokens.lock_live(token.id),
           :ok <- unbound(token, node_id),
           :ok <- Tokens.lock_binding(node_id),
           :ok <- free(node_id, others) do
        Repo.update_all(from(t in CliToken, where: t.id == ^token.id), set: [node_id: node_id])
        {:ok, :bound}
      else
        # The same binding, made by the same request sent again at once.
        {:already_bound, _node} -> {:ok, :already_bound}
        {:error, _reason} = error -> error
      end
    end)
  rescue
    # Another token was bound to it at the same moment.
    error in Postgrex.Error ->
      if error.postgres[:code] == :unique_violation,
        do: {:error, :bound_elsewhere},
        else: reraise(error, __STACKTRACE__)
  end

  # `Tokens.lock_binding/1` takes one binding to a device at a time. Without
  # it, two tokens binding the same device at once could each find it free,
  # and the second's revoking of tokens that ended by themselves would, on
  # reading the first's committed row again, revoke the first.

  # The tokens of `others` that are bound to the device end: the node was
  # theirs, and is this account's now. A live token that is left keeps the
  # device: this account's own, or one bound since `others` was read, by an
  # account whose row is not held here. Nothing is ended then, since the
  # transaction is undone.
  #
  # A token that ended by itself still names the device until it is revoked,
  # and is revoked here.
  defp free(node_id, others) do
    :ok = Tokens.end_bound(node_id, others, DateTime.utc_now())

    if Repo.exists?(from(t in Tokens.live(), where: t.node_id == ^node_id)) do
      {:error, :bound_elsewhere}
    else
      live = from(t in Tokens.live(), where: t.node_id == ^node_id, select: t.id)

      Repo.update_all(
        from(t in CliToken,
          where: t.node_id == ^node_id and is_nil(t.revoked_at) and t.id not in subquery(live)
        ),
        set: [revoked_at: DateTime.utc_now()]
      )

      :ok
    end
  end

  ## Removing

  @doc """
  Removes one of the account's devices, from the web: it is revoked in every
  network, and the account's token bound to it ends. Returns the lane to
  deliver.

  A token another account has bound to the node is left, with no hold: the
  row that says the device is this account's may be out of date, and the
  node that account's by now.
  """
  @spec remove(Account.t(), term()) ::
          {:ok, Ecto.UUID.t()} | {:error, :not_found | :account_closed}
  def remove(%Account{id: account_id}, node_id) do
    with {:ok, node_id} <- cast(node_id) |> or_not_found() do
      Repo.transact(fn ->
        with {:ok, account} <- lock_for_removal(account_id),
             %Device{} = device <-
               Repo.one(
                 from(d in Device,
                   where:
                     d.node_id == ^node_id and d.account_id == ^account_id and
                       is_nil(d.removed_at)
                 )
               ) || {:error, :not_found} do
          revoke(account, device)
        end
      end)
    end
  end

  defp or_not_found({:error, :invalid_node}), do: {:error, :not_found}
  defp or_not_found(ok), do: ok

  @doc """
  Removes the token's own device, and ends the token: `6net logout`. A token
  bound to no device is only ended.

  The device's row is read under a lock, taken after the account's row and
  its personal organisation's, and it is removed, its shares withdrawn and
  its other tokens ended only if this account is its owner. A
  token still bound to a node that is another account's now lets go of what
  this account has on it, which is nothing unless the control API says
  otherwise, and ends itself.
  """
  @spec remove_own(Account.t(), CliToken.t()) ::
          {:ok, Ecto.UUID.t() | nil} | {:error, :token_ended | :account_closed}
  def remove_own(%Account{id: account_id}, %CliToken{} = token) do
    Repo.transact(fn ->
      with {:ok, account} <- lock_for_removal(account_id),
           {:ok, token} <- Tokens.lock_live(token.id) do
        case token.node_id do
          nil ->
            Tokens.end_token(token, DateTime.utc_now())
            {:ok, nil}

          node_id ->
            # The organisation before the device's row, as a lane's worker
            # and the events reader take them. The removal is written in
            # this organisation's lane whoever the row's owner turns out
            # to be.
            Orgs.lock(Orgs.personal(account).id)

            case Repo.one(from(d in Device, where: d.node_id == ^node_id, lock: "FOR UPDATE")) do
              %Device{account_id: owner} when owner != account_id ->
                let_go(account, token, node_id)

              device ->
                revoke(account, device || %Device{node_id: node_id, account_id: account_id})
            end
        end
      end
    end)
  end

  # The account's row as an ending of a token takes it, and active.
  defp lock_for_removal(account_id) do
    Tokens.lock_account(account_id)

    case Repo.get!(Account, account_id) do
      %Account{state: :active} = account -> {:ok, account}
      _closing -> {:error, :account_closed}
    end
  end

  # For a binding left from before the node was another account's. The
  # removal is of this account's claim and names nothing of the owner's: the
  # control API finds no such claim, unless the node has come back to this
  # account since the row was written. The row, the shares on the node and
  # any other token bound to it are the owner's, and are left.
  defp let_go(account, token, node_id) do
    personal = Orgs.personal(account)
    mine = %Device{node_id: node_id, account_id: account.id}

    if not Commands.removing_device?(personal, mine),
      do: Commands.remove_device(personal, mine, Commands.actor(account))

    Tokens.end_token(token, DateTime.utc_now())
    {:ok, personal.id}
  end

  # The account's own tokens bound to the device end with it, under its
  # row, which the caller holds. Nobody else's does: one account does not
  # end another's token, or hold its enrolling, on the row kept here.
  defp revoke(account, device) do
    personal = Orgs.personal(account)
    now = DateTime.utc_now()

    if not Commands.removing_device?(personal, device),
      do: Commands.remove_device(personal, device, Commands.actor(account))

    Shares.withdraw_device(device.node_id, now)
    :ok = Tokens.end_bound(device.node_id, [account.id], now)
    {:ok, personal.id}
  end
end
