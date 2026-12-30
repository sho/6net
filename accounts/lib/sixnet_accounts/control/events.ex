defmodule SixnetAccounts.Control.Events do
  @moduledoc """
  Reads the control API's events, and keeps what they say about people's
  devices.

  The feed says which record changed, not what it became. So for each network
  a `nodes` event names, the consumer reads that network's node list, keeps
  the nodes a person owns, and in one transaction replaces the organisation's
  rows of `device_addresses`, adds any device it has not seen, and moves the
  cursor (`SixnetAccounts.Control.Anchor.keep/1`). Reading one event twice
  does no harm, which is what makes a lost answer, a crash between two pages,
  or reading again from the start after a reconciliation, safe. Other
  resources are skipped.

  A device seen for the first time sends its owner one mail, however many
  organisations it appeared in. One that registered while its owner's
  enrolling was held, because a CLI token that may have had join material out
  was ended (`SixnetAccounts.Cli.Tokens`), is removed in the same
  transaction, and the mail says so. One missing from an organisation has only
  lost that address, and with it what it shared there. Its shares there are
  withdrawn (`SixnetAccounts.Cli.Shares.withdraw_unlisted/3`) before the cursor
  moves, so that a page read again finds any still to be done, and each
  organisation's in a transaction that holds nothing else.

  ## A claim, not a node

  A device is one node however many tenants and people have had it, so what
  a person has is a claim on it, and the control API says of each node it
  lists which enrolment made ours and when (`SixnetAccounts.Cli.Devices`).
  A row of `devices` is one claim. A listed node is the claim its row
  already is when both name the same enrolment, and is otherwise a claim new
  to its owner: there is no row, the row is another account's, or it is the
  same account's by an enrolment since taken back. A new claim is written as
  its owner's from now, the owner is sent the mail, and a hold is applied to
  it by the time the control API says it was made, never by the time in the
  node's id, which is when it first joined anything.

  A new claim is given the expiry of its sign-in that the control API says
  the claim has, or the full period from now, to be sent, if it says it has
  none (`SixnetAccounts.Cli.DeviceExpiry`). What the row said before was
  another claim's.

  A row written before claims were named is taken for the claim listed while
  it is live. One that is marked removed cannot be told from a listing read
  a moment before the removal, so the node is read again: there now, it has
  come back, and gone, the listing was old and says nothing.

  Whenever a node is read again, the later answer is the one believed. A
  listing that names a node the control API then says is not there, or is
  somebody else's, is not written for that node.

  A node that goes to another account takes nothing of the last one's with
  it: its addresses are deleted, in every organisation, in the transaction
  that changes its owner.

  A CLI token of the last account's that is still bound to the node is ended
  in that transaction too, so that it does not keep the account that has the
  node now from binding its own (`SixnetAccounts.Cli.Devices`). The tokens
  are looked for once, before the node is read again, and one is ended on
  that later answer. A token bound after that look is left: its binding had
  the control API's word, which may be newer than what was read here. If the
  token ended had a key out, its own account's enrolling is held: that
  window is the last account's, and is set against that account's devices
  and nobody else's.

  A row is marked removed when the node is in none of its owner's
  organisations, read afresh, or when our own removal of that claim was
  delivered (`SixnetAccounts.Control.Lanes`). A device that is only gone has
  no new owner, and its owner's token is left as it is.

  ## A hold covers what was there already

  A hold can begin after a device it covers was seen: the token that asked
  for its key was ended later. So before each poll, every account whose hold
  has begun or widened since its devices were last set against it has its
  personal network read, and each device of theirs that registered in the
  window is removed, seen before or not. A device whose time the control API
  does not give is taken to have registered in it.

  A device can be in another organisation before it is in its owner's own:
  each address is given by a job of its own. So the account's own rows are
  set against the hold as well, by the time each was written with, and one
  that is not in the personal network is read in every organisation it has
  an address in: it is gone only when all of them say so. And a listed claim
  that is the row's, made in its owner's hold, still live and with no
  removal on its way, is removed as a new one would be.

  An account has had more than one hold, and each is a window of its own
  (`SixnetAccounts.Accounts.EnrolmentHold`). A device is held if it
  registered in any of them: one that registered in an earlier window is
  removed however late it is seen, and one the account added between two of
  them, when it could enrol, is its own.

  A window is set against the account's devices as soon as there is one, so
  that what is there goes at once, and again once it is over and nothing more
  can register in it (`SixnetAccounts.Cli.Tokens.settle_seconds/0`), which
  finds whatever registered late in it. It is deleted a month after it ended,
  when that second time is done and the reader has read every event there is.
  Until then it holds whatever is seen to have registered in it.

  One account's devices that the control API answers for with a failure, or
  does not answer for, are that account's alone: its hold stays to be done,
  the reader says which account in the log, and the others are gone on to.

  ## A hold the release before this one wrote

  Holds were once kept on the account's own row, and the release before this
  one still writes them there while this one is being put out. Before each
  poll, one that is there and is no window yet is made one. That release
  joins a new hold onto one on the row that has not been set against the
  account's devices, so the row is told when the window made from it has
  been.

  ## A claim that cannot be let go of

  A claim is let go of by its enrolment and in no other way
  (`SixnetAccounts.Control.Commands`). Where the control API does not say
  which enrolment made a claim that is to be removed, nothing is sent: the
  row is marked (`removal_refused_at`), an operator is told once, by the alarm
  `device_removal_needs_attention`, and the owner is told the device joined,
  not that it is being removed. A marked row is left alone until the control
  API names the claim's enrolment, and is then removed.

  The mark goes when there is nothing left for it to say: the claim is
  removed, by anyone; the row is written as a new claim; the control API
  names the claim's enrolment, so that a removal can be asked for again; or
  the last window the claim was held by is deleted, after which the claim is
  no longer one a hold removes. That last does not take the mark from a
  claim its owner has asked to have removed, where that was refused or is
  still to be done.

  ## Locks

  A removal is written under the owner's account row and their personal
  organisation's, in that order, and both are taken before any device's row
  is written: a lane's worker takes the organisation and then the device's
  row (`SixnetAccounts.Control.Lanes`).

  Every account row a transaction takes is taken before anything else, in
  the order of the accounts' ids: the owners whose devices are removed, and
  the accounts whose tokens are ended. Then the personal organisations, in
  the order of theirs, and then tokens' and devices' rows. Whatever else
  ends a token of another account's takes the rows in the same order
  (`SixnetAccounts.Cli.Tokens.lock_accounts/3`).

  ## One reader

  A reader holds a lease on the one `control_state` row while it polls, as a
  lane's worker does, and writes a page only while the cursor is still the one
  it read from. Two instances can therefore run, and only one reads at a time.

  ## Before each poll

  The last event read must still be there (`SixnetAccounts.Control.Anchor`).
  A changed one, an unknown cursor (410), or a refused credential pauses the
  service: the reader stops, `/readyz` fails, and an operator reconciles
  (`SixnetAccounts.Control.Reconcile`), which sets the cursor back to the
  beginning.
  """

  import Ecto.Query
  import SixnetAccounts.Control.Clock

  require Logger

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.EnrolmentHold
  alias SixnetAccounts.Alarm
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Shares
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control.Anchor
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Mailer
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Repo

  @limit 500
  @wait_seconds 30
  # Longer than a poll can take, the wait and an ordinary call's 15 seconds.
  @lease_seconds 90
  @name_length 64
  # How long after its end a hold's window is kept.
  @kept_days 30

  @type result :: :ok | :busy | :paused | :unknown

  @doc """
  Reads one page of events and deals with it.

    * `:ok` - a page was read, perhaps an empty one after the wait;
    * `:busy` - another reader has the lease;
    * `:paused` - the service is paused, or this paused it;
    * `:unknown` - the control API did not answer, and nothing was written.

  `wait` is how long the control API may hold the poll for news, in seconds.
  `token` is the reader's lease, the same each time.
  """
  @spec poll(keyword()) :: result()
  def poll(opts \\ []) do
    opts = Keyword.validate!(opts, token: Ecto.UUID.generate(), wait: @wait_seconds)
    token = opts[:token]

    with :ok <- admitted(),
         :ok <- take(token) do
      try do
        with :ok <- anchored(), :ok <- reassess(token), do: read(token, opts[:wait])
      after
        give_back(token)
      end
    end
  end

  defp admitted do
    case State.admit() do
      :ok -> :ok
      {:error, {:paused, _reason}} -> :paused
    end
  end

  defp anchored do
    case Anchor.check() do
      :ok -> :ok
      other -> other
    end
  end

  ## The lease

  defp take(token) do
    _exists = State.get()

    query =
      from(s in State,
        where: s.id == 1,
        where:
          is_nil(s.consumer_expires_at) or s.consumer_expires_at < db_now() or
            s.consumer_token == ^token,
        update: [set: [consumer_token: ^token, consumer_expires_at: db_in(@lease_seconds)]]
      )

    case Repo.update_all(query, []) do
      {1, _rows} -> :ok
      {0, _rows} -> :busy
    end
  end

  defp give_back(token) do
    Repo.update_all(from(s in State, where: s.id == 1 and s.consumer_token == ^token),
      set: [consumer_token: nil, consumer_expires_at: nil]
    )
  end

  ## One page

  defp read(token, wait) do
    from = State.get().cursor
    path = "/events?after=#{from}&limit=#{@limit}&wait=#{wait}"

    case Client.call(%{method: :get, path: path}, timeout_ms: (wait + 15) * 1_000) do
      {:ok, %Answer{status: 200, body: %{"events" => events, "cursor" => cursor}}}
      when is_list(events) and is_integer(cursor) ->
        if well_formed?(events, from), do: page(events, from, token), else: unrecognised()

      {:ok, %Answer{status: 410}} ->
        pause("the events cursor is unknown (410)")

      {:ok, %Answer{status: status}} when status in [401, 429] ->
        pause("the credential was refused (#{status})")

      {:ok, %Answer{status: status}} when status >= 500 ->
        :unknown

      {:ok, %Answer{}} ->
        unrecognised()

      {:error, :no_answer} ->
        :unknown

      {:error, {:paused, _reason}} ->
        :paused
    end
  end

  # Positions only go up, from past the cursor.
  defp well_formed?(events, from) do
    positions =
      for %{"position" => position, "network_id" => network, "resource" => resource} <- events,
          is_integer(position) and is_binary(network) and is_binary(resource),
          do: position

    length(positions) == length(events) and positions == Enum.sort(Enum.uniq(positions)) and
      Enum.all?(positions, &(&1 > from))
  end

  defp page(events, from, token) do
    orgs = named_orgs(events)
    asked_at = DateTime.utc_now()

    with {:ok, lists} <- read_lists(orgs),
         {:ok, lists, arrived, late, left} <- confirm(known_owners(lists)),
         {:ok, gone} <- gone_everywhere(lists) do
      held = MapSet.union(held(lists, arrived), late)

      for {org_id, nodes} <- lists,
          do: Shares.withdraw_unlisted(org_id, Map.keys(nodes), asked_at)

      case Repo.transact(fn ->
             write(events, from, token, lists, gone, arrived, held, left)
           end) do
        {:ok, told} ->
          tell(told)
          # Nothing more to read: no event about a device that registered in
          # an old window is still on its way to this reader.
          if events == [], do: prune()
          :ok

        # Another reader dealt with this page, or the cursor was set back.
        {:error, :moved} ->
          :ok
      end
    end
  end

  # Our organisations that a `nodes` event names, once each.
  defp named_orgs(events) do
    ids =
      for %{"resource" => "nodes", "network_id" => id} <- events,
          {:ok, id} <- [Ecto.UUID.cast(id)],
          uniq: true,
          do: id

    Repo.all(from(o in Org, where: o.id in ^ids, order_by: o.id))
  end

  # Each organisation's nodes that people own, by node id.
  defp read_lists(orgs) do
    Enum.reduce_while(orgs, {:ok, %{}}, fn org, {:ok, lists} ->
      case nodes_of(org) do
        {:ok, nodes} -> {:cont, {:ok, Map.put(lists, org.id, nodes)}}
        other -> {:halt, other}
      end
    end)
  end

  defp nodes_of(org) do
    case list(org) do
      {:unknown, _why} -> :unknown
      other -> other
    end
  end

  # As `nodes_of/1`, and saying which kind of not knowing it is: the control
  # API answered and the answer was a failure, or it did not answer at all.
  defp list(org) do
    case Client.call(%{method: :get, path: "/networks/#{org.id}/nodes"}) do
      {:ok, %Answer{status: 200, body: %{"nodes" => nodes}}} when is_list(nodes) ->
        {:ok, for(node <- nodes, person = person(node), into: %{}, do: {person.node_id, person})}

      # Its events name it, so it was made there and should be found.
      {:ok, %Answer{status: 404, error: "not_found"}} ->
        pause("a network we know of was not found")

      {:ok, %Answer{status: status}} when status in [401, 429] ->
        pause("the credential was refused (#{status})")

      {:ok, %Answer{status: status}} when status >= 500 ->
        {:unknown, :failed}

      {:ok, %Answer{}} ->
        unrecognised()

      {:error, :no_answer} ->
        {:unknown, :no_answer}

      {:error, {:paused, _reason}} ->
        :paused
    end
  end

  defp person(%{"node_id" => node, "owner" => %{"kind" => "user", "id" => owner}} = node_map) do
    with {:ok, node} <- Ecto.UUID.cast(node),
         {:ok, owner} <- Ecto.UUID.cast(owner) do
      Map.merge(Devices.claim(node_map), %{
        node_id: node,
        owner: owner,
        name: name(node_map["name"]),
        address: node_map["address"] && to_string(node_map["address"]),
        expires_at: time(node_map["claim_expires_at"])
      })
    else
      _not_one -> nil
    end
  end

  defp person(_machine_or_other), do: nil

  defp time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil

  ## Which claims are new

  # What a listed node is to the row there is for it: the claim the row
  # already is (`:same`), one new to its owner (`:new`), or one the row
  # cannot tell from it. A live row that names no claim is taken for the one
  # listed (`:taken`). A removed one may be this claim going, or the node come
  # back, which only reading the node again can tell (`:ask`).
  defp standing(nil, _node), do: :new
  defp standing(%Device{account_id: owner}, %{owner: other}) when owner != other, do: :new

  defp standing(%Device{} = row, node) do
    case same_claim?(row, node) do
      true -> :same
      false -> :new
      :unknown -> if row.removed_at, do: :ask, else: :taken
    end
  end

  # By the enrolment that made each. Where one side does not name it, by the
  # control API's own time for each, which is one clock and needs no
  # allowance. Otherwise it cannot be said.
  defp same_claim?(%Device{enrollment_id: row}, %{enrollment_id: listed})
       when is_binary(row) and is_binary(listed),
       do: row == listed

  defp same_claim?(%Device{registered_at: %DateTime{} = row}, %{registered_at: %DateTime{} = at}),
    do: DateTime.compare(row, at) == :eq

  defp same_claim?(_row, _node), do: :unknown

  defp rows(nodes) do
    ids = Enum.map(nodes, & &1.node_id)
    Map.new(Repo.all(from(d in Device, where: d.node_id in ^ids, select: {d.node_id, d})))
  end

  defp listed(lists) do
    for({_org, nodes} <- lists, node <- Map.values(nodes), do: node)
    |> Enum.uniq_by(& &1.node_id)
  end

  # The lists as they are to be written, and the nodes in them that are
  # claims new to their owner.
  #
  # A node is read again when the row cannot say whether it is new, when
  # its owner's enrolling is held, since a device is about to be removed on
  # what the answer says, and when another account's CLI token is bound to
  # it, since that token is about to be ended on it. The later answer is the
  # one believed: gone, or not this owner's any more, the node is taken out
  # of every list read; there, its claim is the one that answer names.
  #
  # A live row that names no claim is not taken for a listed one that was
  # made in its owner's hold. Every claim made in a hold is removed when the
  # hold is set against the account's devices, so one that is listed still is
  # either on its way out or has taken the place of the row's.
  #
  # The third answer is the claims that are their rows' and should not be
  # there (`late`): made in their owner's hold, live, and with no removal on
  # its way. The hold was set against the account's devices before this one
  # could be found.
  #
  # The fourth is the tokens to end (`left_behind/1`): those of the new
  # claims. They are looked for once, here, before any node is read again,
  # so each is of a node that was read again after its token was seen. A
  # token bound later than that look is on a node nobody asked about since,
  # and is left: its binding had the control API's word, which may be newer
  # than the list.
  defp confirm(lists) do
    nodes = listed(lists)
    rows = rows(nodes)
    holds = holds(nodes)
    left = left_behind(nodes)
    bound = MapSet.new(left, &elem(&1, 0))
    org_of = for {org_id, in_org} <- lists, id <- Map.keys(in_org), into: %{}, do: {id, org_id}
    none = MapSet.new()

    nodes
    |> Enum.reduce_while({:ok, lists, none, none}, fn node, {:ok, lists, arrived, late} ->
      row = rows[node.node_id]
      standing = standing(row, node)

      cond do
        settled?(row, node, standing, holds) ->
          {:cont, {:ok, lists, arrived, late}}

        standing in [:ask, :taken, :same] or Map.has_key?(holds, node.owner) or
            node.node_id in bound ->
          case again(org_of[node.node_id], node) do
            {:ok, fresh} ->
              lists = replace_claim(lists, fresh)

              cond do
                arrived?(row, fresh, holds) ->
                  {:cont, {:ok, lists, MapSet.put(arrived, node.node_id), late}}

                standing(row, fresh) == :same and in_hold?(fresh, holds) ->
                  {:cont, {:ok, lists, arrived, MapSet.put(late, node.node_id)}}

                true ->
                  {:cont, {:ok, lists, arrived, late}}
              end

            :gone ->
              {:cont, {:ok, drop(lists, node.node_id), arrived, late}}

            :unknown ->
              {:halt, :unknown}
          end

        true ->
          {:cont, {:ok, lists, MapSet.put(arrived, node.node_id), late}}
      end
    end)
    |> case do
      {:ok, lists, arrived, late} ->
        {:ok, lists, arrived, late, Enum.filter(left, &(elem(&1, 0) in arrived))}

      :unknown ->
        :unknown
    end
  end

  # Whether a listed node needs nothing asked of it: it is the claim its row
  # is, and that row is not one a hold should have removed.
  defp settled?(row, node, :same, holds) do
    not is_nil(row.removed_at) or not in_hold?(node, holds) or unremovable?(row, node) or
      Commands.removing_device?(
        Orgs.personal(%Account{id: row.account_id}),
        %Device{
          node_id: row.node_id,
          account_id: row.account_id,
          enrollment_id: row.enrollment_id
        }
      )
  end

  defp settled?(row, node, :taken, holds),
    do: not in_hold?(node, holds) or unremovable?(row, node)

  defp settled?(_row, _node, _new_or_ask, _holds), do: false

  # A removal of the row's claim was refused, and the control API still does
  # not say which enrolment made it.
  defp unremovable?(%Device{removal_refused_at: at}, %{enrollment_id: claim}),
    do: not is_nil(at) and is_nil(claim)

  defp arrived?(row, fresh, holds) do
    case standing(row, fresh) do
      :same -> false
      :taken -> in_hold?(fresh, holds) and not unremovable?(row, fresh)
      _new_or_back -> true
    end
  end

  defp in_hold?(node, holds) do
    case holds[node.owner] do
      nil -> false
      windows -> within?(node.registered_at, windows)
    end
  end

  defp again(org_id, node) do
    case Devices.read_node(org_id, node.node_id) do
      {:ok, read} ->
        case person(read) do
          %{owner: owner} = fresh when owner == node.owner -> {:ok, fresh}
          _another_owner_or_none -> :gone
        end

      {:error, :not_found} ->
        :gone

      {:error, :unknown} ->
        :unknown
    end
  end

  defp replace_claim(lists, fresh) do
    claim = Map.take(fresh, [:enrollment_id, :registered_at, :expires_at])

    Map.new(lists, fn {org_id, nodes} ->
      if Map.has_key?(nodes, fresh.node_id),
        do: {org_id, Map.update!(nodes, fresh.node_id, &Map.merge(&1, claim))},
        else: {org_id, nodes}
    end)
  end

  defp drop(lists, node_id),
    do: Map.new(lists, fn {org_id, nodes} -> {org_id, Map.delete(nodes, node_id)} end)

  # The windows of the nodes' owners' holds, by account. An account with none
  # is not in the answer.
  defp holds(nodes) do
    owners = Enum.map(nodes, & &1.owner)

    Repo.all(
      from(h in EnrolmentHold,
        where: h.account_id in ^owners,
        select: {h.account_id, {h.held_from, h.held_until}}
      )
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # The new claims that were made while their owner's enrolling was held: a
  # CLI token had ended, and join material it asked for may have been what
  # made them.
  defp held(lists, arrived) do
    nodes = Enum.filter(listed(lists), &(&1.node_id in arrived))
    holds = holds(nodes)

    for node <- nodes,
        in_hold?(node, holds),
        into: MapSet.new(),
        do: node.node_id
  end

  # Whether a claim was made in a window, or in any of several. The claim's
  # time is the control API's; the window's is this host's
  # (`Devices.registered_within?/3`). A claim whose time the control API did
  # not give is taken to have been made in the window.
  defp within?(_at, []), do: false
  defp within?(nil, _windows), do: true
  defp within?(%DateTime{} = at, {from, until}), do: Devices.registered_within?(at, from, until)

  defp within?(%DateTime{} = at, windows) when is_list(windows),
    do: Enum.any?(windows, &within?(at, &1))

  # It goes in mails and pages.
  defp name(name) when is_binary(name) do
    if String.valid?(name),
      do: name |> String.replace(~r/\p{C}/u, "") |> String.slice(0, @name_length),
      else: nil
  end

  defp name(_other), do: nil

  # Devices that have lost their address in an organisation just read, and
  # have none left in any other we have rows for. Each one's owner's other
  # organisations are read afresh, and a device found in none is gone.
  defp gone_everywhere(lists) do
    read = Map.keys(lists)
    listed = for {_org, nodes} <- lists, node <- Map.keys(nodes), into: MapSet.new(), do: node

    lost =
      Repo.all(
        from(a in DeviceAddress,
          join: d in Device,
          on: d.node_id == a.node_id,
          where: a.org_id in ^read and is_nil(d.removed_at),
          distinct: true,
          select: {d.node_id, d.account_id}
        )
      )
      |> Enum.reject(fn {node, _owner} -> node in listed end)
      |> Enum.reject(fn {node, _owner} ->
        Repo.exists?(
          from(a in DeviceAddress, where: a.node_id == ^node and a.org_id not in ^read)
        )
      end)

    owners = lost |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    others =
      Repo.all(
        from(o in Org,
          join: m in Membership,
          on: m.org_id == o.id and is_nil(m.ended_at),
          where: m.account_id in ^owners and o.id not in ^read and not is_nil(o.prefix),
          distinct: true,
          order_by: o.id
        )
      )

    with {:ok, fresh} <- read_lists(others) do
      found = for {_org, nodes} <- fresh, node <- Map.keys(nodes), into: MapSet.new(), do: node
      {:ok, for({node, _owner} <- lost, node not in found, do: node)}
    end
  end

  defp write(events, from, token, lists, gone, arrived, held, left) do
    ours =
      from(s in State,
        where: s.id == 1 and s.cursor == ^from and s.consumer_token == ^token,
        lock: "FOR UPDATE"
      )

    if Repo.exists?(ours) do
      now = DateTime.utc_now()
      {new, seen} = Enum.split_with(listed(lists), &(&1.node_id in arrived))
      lock_owners(Enum.filter(new ++ seen, &(&1.node_id in held)), left)

      claim(new, now)
      keep(seen, now)
      for {org_id, nodes} <- lists, do: addresses(org_id, Map.values(nodes), now)

      Repo.update_all(from(d in Device, where: d.node_id in ^gone and is_nil(d.removed_at)),
        set: [removed_at: now, removal_refused_at: nil, updated_at: now]
      )

      end_left(left, now)
      told = for node <- new ++ seen, do: {device(node), outcome(node, arrived, held, now)}

      if events != [], do: Anchor.keep(List.last(events))
      {:ok, told}
    else
      {:error, :moved}
    end
  end

  defp device(node) do
    %{
      node_id: node.node_id,
      account_id: node.owner,
      name: node.name,
      enrollment_id: node.enrollment_id
    }
  end

  # What a written node's owner, or an operator, is to be told of it.
  defp outcome(node, arrived, held, now) do
    case {node.node_id in arrived, node.node_id in held and remove_held(device(node), now)} do
      {true, false} -> :joined
      {true, removal} when removal in [:removing, :already] -> :removing
      {true, :refused} -> :joined_and_stays
      {true, :known} -> :joined
      {false, :removing} -> :removing
      {false, :refused} -> :stays
      {false, _nothing_new} -> :nothing
    end
  end

  # The account rows of the owners whose devices are to be removed and of
  # the accounts whose tokens are to be ended (`left`), and then those
  # owners' personal organisations, each in the order of its id. See "Locks"
  # in the module's documentation.
  defp lock_owners(nodes, left) do
    owners = nodes |> Enum.map(& &1.owner) |> Enum.uniq() |> Enum.sort()
    :ok = Tokens.lock_accounts(owners ++ Enum.map(left, &elem(&1, 1)))

    for id <- owners |> Enum.map(&Orgs.personal(%Account{id: &1}).id) |> Enum.sort(),
        do: Orgs.lock(id)

    :ok
  end

  ## A token left bound to a node that is another account's now

  # A device is one node whoever has it, and a CLI token stays bound to the
  # node it enrolled. When the node is written as another account's claim, a
  # token of the account that had it is still bound to it, and would keep
  # the one that has it now from binding theirs.
  #
  # These are those tokens, each as its node and its account: the ones bound
  # to one of `nodes` that are not the owner's the control API names for it.
  # They are read before any node is read again (`confirm/1`, `covered/3`),
  # and so before the transaction, where their accounts' rows are taken with
  # the others, in order (`lock_owners/2`).
  #
  # A device that is only gone, from every organisation of its owner's, is
  # not another account's: its owner's token is left, as it is when the
  # device leaves 6net by itself.
  defp left_behind(nodes) do
    owners = Map.new(nodes, &{&1.node_id, &1.owner})

    Repo.all(
      from(t in CliToken,
        where: t.node_id in ^Map.keys(owners) and is_nil(t.revoked_at),
        order_by: [t.account_id, t.id],
        select: {t.node_id, t.account_id}
      )
    )
    |> Enum.reject(fn {node_id, account_id} -> owners[node_id] == account_id end)
  end

  # Ends them, under their accounts' rows (`lock_owners/2`), each as ending
  # it always does: an account whose token had a key out is held by a window
  # of its own, which is set against that account's devices and no other's.
  defp end_left(left, now) do
    for {node_id, account_id} <- left, do: :ok = Tokens.end_bound(node_id, [account_id], now)
    :ok
  end

  @doc """
  Ends the tokens that were left bound to devices before the reader ended
  such tokens: every token not ended that is bound to a node whose row, not
  removed, is another account's. A row written before then is the claim it
  already is, so the reader does not come to it again.

  It is done as the reader does it for a node that changes account. Each
  node is read again first, in the organisations its owner has it in, and
  its token is ended only if the control API says there and then that the
  node is that owner's. Then the accounts' rows in the order of their ids,
  then the tokens; an account whose token had a key out is held by a window
  of its own; nobody is sent a mail.

  Returns `{ended, left}`: how many tokens were ended, and how many were
  left because the control API did not say the node is its row's account's.
  Run again, it ends none it ended before.
  """
  @spec end_left_before() :: {non_neg_integer(), non_neg_integer()}
  def end_left_before do
    found = left_on_anothers()

    confirmed =
      for {device, account_id} <- found,
          match?(
            {:ok, _fresh},
            anywhere(places(device), %{node_id: device.node_id, owner: device.account_id})
          ),
          do: {device.node_id, account_id}

    {:ok, ended} =
      Repo.transact(fn ->
        lock_owners([], confirmed)
        still = for {device, account_id} <- left_on_anothers(), do: {device.node_id, account_id}
        left = Enum.filter(confirmed, &(&1 in still))
        end_left(left, DateTime.utc_now())
        {:ok, length(left)}
      end)

    {ended, length(found) - ended}
  end

  # Each token not ended that is bound to a node whose live row is another
  # account's: the row, and the token's account.
  defp left_on_anothers do
    Repo.all(
      from(t in CliToken,
        join: d in Device,
        on: d.node_id == t.node_id,
        where: is_nil(t.revoked_at) and is_nil(d.removed_at) and d.account_id != t.account_id,
        order_by: [t.account_id, t.id],
        select: {d, t.account_id}
      )
    )
  end

  # The organisations to read a device in: every one it has an address in,
  # or its owner's personal one where we have none for it.
  defp places(%Device{node_id: node_id, account_id: owner}) do
    case Repo.all(
           from(a in DeviceAddress,
             where: a.node_id == ^node_id,
             order_by: a.org_id,
             select: a.org_id
           )
         ) do
      [] -> [Orgs.personal(%Account{id: owner}).id]
      org_ids -> org_ids
    end
  end

  # Writes each node as its owner's claim from now, and returns the rows.
  #
  # A row there already is another account's, or this one's by an enrolment
  # since taken back. A node that changes account takes nothing of the last
  # one's with it: its addresses go, in every organisation, before the
  # organisations read now are written again.
  defp claim([], _now), do: []

  defp claim(nodes, now) do
    owners = Map.new(nodes, &{&1.node_id, &1.owner})

    moved =
      for {node_id, owner} <-
            Repo.all(
              from(d in Device,
                where: d.node_id in ^Map.keys(owners),
                select: {d.node_id, d.account_id}
              )
            ),
          owner != owners[node_id],
          do: node_id

    Repo.delete_all(from(a in DeviceAddress, where: a.node_id in ^moved))
    :ok = Tokens.revoke_ended(Map.keys(owners))

    rows =
      for node <- nodes do
        %{
          node_id: node.node_id,
          account_id: node.owner,
          name: node.name,
          enrollment_id: node.enrollment_id,
          registered_at: node.registered_at,
          first_seen_at: now,
          removed_at: nil,
          # What the control API gave the claim as it was made. One made with
          # none is given the full period from now, which is then sent.
          sign_in_expires_at: node.expires_at || DeviceExpiry.lapses_at(now),
          sign_in_expiry_send: if(node.expires_at, do: nil, else: :set),
          removal_refused_at: nil,
          sign_in_shorten_refused_at: nil,
          inserted_at: now,
          updated_at: now
        }
      end

    {_count, written} =
      Repo.insert_all(Device, rows,
        on_conflict:
          {:replace,
           [
             :account_id,
             :name,
             :enrollment_id,
             :registered_at,
             :first_seen_at,
             :removed_at,
             :sign_in_expires_at,
             :sign_in_expiry_send,
             :removal_refused_at,
             :sign_in_shorten_refused_at,
             :updated_at
           ]},
        conflict_target: :node_id,
        returning: [:node_id, :account_id, :name, :enrollment_id]
      )

    written
  end

  # The claims that were here already: a new name is kept, and a live row
  # that does not say which claim it is learns it. A removal of it that was
  # refused for want of that can be asked for again, so the row's mark goes.
  defp keep(nodes, now) do
    for node <- nodes do
      live =
        from(d in Device,
          where: d.node_id == ^node.node_id and d.account_id == ^node.owner,
          where: is_nil(d.removed_at)
        )

      if node.name do
        renamed = from(d in live, where: is_nil(d.name) or d.name != ^node.name)
        Repo.update_all(renamed, set: [name: node.name, updated_at: now])
      end

      if node.enrollment_id do
        Repo.update_all(from(d in live, where: is_nil(d.enrollment_id)),
          set: [enrollment_id: node.enrollment_id, removal_refused_at: nil, updated_at: now]
        )
      end

      if node.registered_at do
        Repo.update_all(from(d in live, where: is_nil(d.registered_at)),
          set: [registered_at: node.registered_at, updated_at: now]
        )
      end
    end

    :ok
  end

  # The organisation's rows as the control API listed them.
  defp addresses(org_id, nodes, now) do
    Repo.delete_all(from(a in DeviceAddress, where: a.org_id == ^org_id))

    rows =
      for node <- nodes, node.address do
        %{
          node_id: node.node_id,
          org_id: org_id,
          address: node.address,
          inserted_at: now,
          updated_at: now
        }
      end

    Repo.insert_all(DeviceAddress, rows)
  end

  # A node whose owner is not an account here is reported to an operator by
  # the reconciliation's report, and left alone.
  defp known_owners(lists) do
    owners =
      for({_org, nodes} <- lists, node <- Map.values(nodes), do: node.owner) |> Enum.uniq()

    known = MapSet.new(Repo.all(from(a in Account, where: a.id in ^owners, select: a.id)))

    Map.new(lists, fn {org_id, nodes} ->
      {org_id, Map.filter(nodes, fn {_id, node} -> node.owner in known end)}
    end)
  end

  # That claim is let go of, from the owner's personal organisation's lane:
  # `:already` when a removal of it is on its way, and otherwise `:removing`.
  # The CLI tokens of its owner's that are bound to the device end with it,
  # as they do when the owner removes it. The node may stay on 6net, for
  # another tenant, and a live token bound to it would keep whoever has it
  # next from binding theirs.
  #
  # One whose enrolment the control API does not name cannot be let go of.
  # Nothing is written for it but the mark on its row: `:refused` the first
  # time, and `:known` after.
  #
  # The caller holds the owner's account row and their personal organisation
  # (`lock_owners/2`).
  defp remove_held(%{node_id: node_id, account_id: owner, enrollment_id: claim}, now) do
    personal = Orgs.personal(%Account{id: owner})
    device = %Device{node_id: node_id, account_id: owner, enrollment_id: claim}

    live =
      from(d in Device,
        where: d.node_id == ^node_id and d.account_id == ^owner and is_nil(d.removed_at)
      )

    cond do
      Commands.removing_device?(personal, device) ->
        :ok = Tokens.end_bound(node_id, [owner], now)
        :already

      is_nil(claim) ->
        unmarked = from(d in live, where: is_nil(d.removal_refused_at))

        case Repo.update_all(unmarked, set: [removal_refused_at: now, updated_at: now]) do
          {0, _rows} -> :known
          {_marked, _rows} -> :refused
        end

      true ->
        Commands.remove_device(personal, device, nil)

        Repo.update_all(from(d in live, where: not is_nil(d.removal_refused_at)),
          set: [removal_refused_at: nil, updated_at: now]
        )

        :ok = Tokens.end_bound(node_id, [owner], now)
        :removing
    end
  end

  ## A hold, and the devices that were there before it

  # Every account with a window its devices are to be set against. See the
  # module's documentation.
  defp reassess(token) do
    adopt()
    now = DateTime.utc_now()

    due =
      Repo.all(
        from(a in Account,
          where: a.state == :active,
          where: a.id in subquery(from(h in due(now), select: h.account_id)),
          order_by: a.id,
          limit: @limit
        )
      )

    Enum.reduce_while(due, :ok, fn account, :ok ->
      case reassess(account, now, token) do
        :ok ->
          {:cont, :ok}

        # One account's devices that cannot be read are no reason to leave
        # every other account's hold unjudged. Its windows stay as they are,
        # and are tried again on the next poll.
        :skipped ->
          Logger.warning(
            "the enrolment hold of account #{account.id} was not set against its devices: " <>
              "the control API failed to answer for them. It is tried again on the next poll"
          )

          {:cont, :ok}

        other ->
          {:halt, other}
      end
    end)
  end

  # The windows that are to be set against their account's devices: one that
  # never was, and one that is over, with nothing more able to register in
  # it, and was last done before that was so.
  defp due(now) do
    settle = Tokens.settle_seconds()

    from(h in EnrolmentHold,
      where:
        is_nil(h.assessed_at) or
          (h.assessed_at <= datetime_add(h.held_until, ^settle, "second") and
             datetime_add(h.held_until, ^settle, "second") < ^now)
    )
  end

  # A hold the release before this one wrote on the account's own row, where
  # holds were kept, and that is no window yet. Not one so old that its
  # window would have been deleted (`prune/0`), so that each is taken up once.
  defp adopt do
    now = DateTime.utc_now()
    horizon = DateTime.add(now, -@kept_days, :day)

    taken =
      from(h in EnrolmentHold,
        where: h.account_id == parent_as(:account).id,
        where: h.held_from == parent_as(:account).enrolment_hold_from,
        where: h.held_until == parent_as(:account).enrolment_hold_until
      )

    written =
      from(a in Account,
        as: :account,
        where: not is_nil(a.enrolment_hold_from) and a.enrolment_hold_until > ^horizon,
        where: not exists(taken),
        select: %{
          id: fragment("gen_random_uuid()"),
          account_id: a.id,
          held_from: a.enrolment_hold_from,
          held_until: a.enrolment_hold_until,
          assessed_at: a.enrolment_hold_assessed_at,
          inserted_at: type(^now, :utc_datetime_usec)
        }
      )

    Repo.insert_all(EnrolmentHold, written)
    :ok
  end

  # Every device of a person's comes to be in their personal network, so its
  # list is nearly all of them. A network that is not in force yet has none.
  # A device can be in another organisation first, so the account's own live
  # rows that are not in that list are taken as well, each to be read where
  # it has an address.
  #
  # The control API answering for this account's devices with a failure, or
  # not answering for them, is this account's, and the others are gone on
  # to: it has just answered for the last event read (`Anchor`), so it is
  # there. Before this, one network that gave no answer stopped every poll
  # before it read an event.
  defp reassess(%Account{} = account, now, token) do
    personal = Orgs.personal(account)

    case if(personal.prefix, do: list(personal), else: {:ok, %{}}) do
      {:ok, nodes} ->
        found = for(node <- Map.values(nodes), do: {[personal.id], node})
        places = found ++ elsewhere(account, Map.keys(nodes))

        windows =
          Repo.all(
            from(h in due(now),
              where: h.account_id == ^account.id,
              select: {h.id, {h.held_from, h.held_until}}
            )
          )

        case covered(account, Enum.map(windows, &elem(&1, 1)), places) do
          {:ok, covered, left} ->
            ids = Enum.map(windows, &elem(&1, 0))

            case Repo.transact(fn -> assess(account, ids, covered, left, token) end) do
              {:ok, told} -> tell(told)
              {:error, :moved} -> :ok
            end

          :unknown ->
            :skipped
        end

      {:unknown, _failed_or_no_answer} ->
        :skipped

      other ->
        other
    end
  end

  # The account's live rows for nodes other than `listed`, each as a node and
  # with the organisations to read it in: every one it has an address in, or
  # the personal one where we have none for it.
  defp elsewhere(account, listed) do
    personal = Orgs.personal(account)

    rows =
      Repo.all(
        from(d in Device,
          where: d.account_id == ^account.id and is_nil(d.removed_at),
          where: d.node_id not in ^listed,
          order_by: d.node_id
        )
      )

    orgs =
      Repo.all(
        from(a in DeviceAddress,
          where: a.node_id in ^Enum.map(rows, & &1.node_id),
          order_by: a.org_id,
          select: {a.node_id, a.org_id}
        )
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    for row <- rows do
      {Map.get(orgs, row.node_id, [personal.id]),
       %{
         node_id: row.node_id,
         owner: row.account_id,
         name: row.name,
         address: nil,
         enrollment_id: row.enrollment_id,
         registered_at: row.registered_at
       }}
    end
  end

  # The account's claims that were made in one of the windows and are still
  # there. One the row says was let go of already is done with. Each of the
  # others is read again before it is removed on what the list or the row
  # said, and the later answer is the one believed, as for a page
  # (`confirm/1`).
  #
  # With them, the tokens of other accounts bound to them, to be ended. As
  # for a page, they are looked for before any node is read again.
  defp covered(account, windows, places) do
    places =
      Enum.filter(places, fn {_orgs, node} ->
        node.owner == account.id and within?(node.registered_at, windows)
      end)

    rows = rows(Enum.map(places, &elem(&1, 1)))
    left = left_behind(Enum.map(places, &elem(&1, 1)))

    places
    |> Enum.reduce_while({:ok, []}, fn {org_ids, node}, {:ok, covered} ->
      row = rows[node.node_id]

      if row && row.removed_at && standing(row, node) == :same do
        {:cont, {:ok, covered}}
      else
        case anywhere(org_ids, node) do
          {:ok, fresh} ->
            if within?(fresh.registered_at, windows),
              do: {:cont, {:ok, [Map.merge(node, fresh) | covered]}},
              else: {:cont, {:ok, covered}}

          :gone ->
            {:cont, {:ok, covered}}

          :unknown ->
            {:halt, :unknown}
        end
      end
    end)
    |> case do
      {:ok, covered} ->
        read = MapSet.new(covered, & &1.node_id)
        {:ok, covered, Enum.filter(left, &(elem(&1, 0) in read))}

      :unknown ->
        :unknown
    end
  end

  # A node read again in each organisation it may be in, until one has it.
  # It is gone only when every one of them said so: it may have left one and
  # still be its owner's in another.
  defp anywhere(org_ids, node) do
    Enum.reduce_while(org_ids, :gone, fn org_id, :gone ->
      case again(org_id, node) do
        :gone -> {:cont, :gone}
        answer -> {:halt, answer}
      end
    end)
  end

  # Under the account's row and its personal organisation, taken before any
  # device's row is written (`lock_owners/2`). A window that began while the
  # network was read is not among `ids`, and is done on the next poll.
  defp assess(account, ids, covered, left, token) do
    ours = from(s in State, where: s.id == 1 and s.consumer_token == ^token, lock: "FOR UPDATE")

    if Repo.exists?(ours) do
      lock_owners([%{owner: account.id}], left)
      now = DateTime.utc_now()
      Repo.update_all(from(h in EnrolmentHold, where: h.id in ^ids), set: [assessed_at: now])
      tell_row(account.id, ids, now)

      rows = rows(covered)
      new = Enum.reject(covered, &(standing(rows[&1.node_id], &1) in [:same, :taken]))
      claim(new, now)
      # A row that named no claim is this one, and says so from now, so that
      # the same claim listed again while it is on its way out is not taken
      # for another.
      keep(Enum.filter(covered, &(standing(rows[&1.node_id], &1) == :taken)), now)
      end_left(left, now)

      # A claim written here for the first time has not been announced.
      arrived = MapSet.new(new, & &1.node_id)
      held = MapSet.new(covered, & &1.node_id)

      {:ok, for(node <- covered, do: {device(node), outcome(node, arrived, held, now)})}
    else
      {:error, :moved}
    end
  end

  # The release before this one keeps a hold on the account's own row, and
  # joins a new hold onto one there that has not been set against the
  # account's devices, however long ago it ended. While that release may
  # still run, the row is told when the window made from it has been, so
  # that it begins the next hold afresh as this one does.
  defp tell_row(account_id, ids, now) do
    made_from_it =
      from(h in EnrolmentHold,
        where: h.id in ^ids and h.account_id == parent_as(:account).id,
        where: h.held_from == parent_as(:account).enrolment_hold_from,
        where: h.held_until == parent_as(:account).enrolment_hold_until
      )

    Repo.update_all(
      from(a in Account, as: :account, where: a.id == ^account_id and exists(made_from_it)),
      set: [enrolment_hold_assessed_at: now]
    )

    :ok
  end

  # Deletes the windows that are done with: over for a month, and set against
  # their account's devices since nothing more could register in them. The
  # reader has just read that there is no event left to read, so none about a
  # device that registered in one of them is still on its way.
  #
  # A claim that one of them held, and that no window holds any more, is no
  # longer one a hold removes. The mark that said its removal was refused
  # goes with the window, unless its owner has asked for it to be removed as
  # well and that is refused or still to be done: the claim is then one that
  # is to go and cannot, hold or no hold.
  defp prune do
    now = DateTime.utc_now()
    horizon = DateTime.add(now, -@kept_days, :day)
    settle = Tokens.settle_seconds()

    done =
      from(h in EnrolmentHold,
        where: h.held_until < ^horizon,
        where: h.assessed_at > datetime_add(h.held_until, ^settle, "second")
      )

    if Repo.exists?(done) do
      {:ok, _count} =
        Repo.transact(fn ->
          owners = Repo.all(from(h in done, distinct: true, select: h.account_id))
          # As ending a token takes it, so that a window is not begun between
          # reading the ones that are left and deleting these.
          for owner <- Enum.sort(owners), do: :ok = Tokens.lock_account(owner)

          windows = Repo.all(from(h in done, where: h.account_id in ^owners))
          ids = Enum.map(windows, & &1.id)
          going = Enum.group_by(windows, & &1.account_id, &{&1.held_from, &1.held_until})

          left =
            Repo.all(
              from(h in EnrolmentHold,
                where: h.account_id in ^owners and h.id not in ^ids,
                select: {h.account_id, {h.held_from, h.held_until}}
              )
            )
            |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

          marked =
            Repo.all(
              from(d in Device,
                where: d.account_id in ^owners and is_nil(d.removed_at),
                where: not is_nil(d.removal_refused_at),
                select: {d.node_id, d.account_id, d.registered_at, d.enrollment_id}
              )
            )

          asked = asked_for(owners)

          freed =
            for {node_id, owner, at, claim} <- marked,
                within?(at, Map.get(going, owner, [])),
                not within?(at, Map.get(left, owner, [])),
                not asked?(asked, owner, node_id, claim),
                do: node_id

          Repo.update_all(
            from(d in Device,
              where: d.node_id in ^freed and d.account_id in ^owners,
              where: not is_nil(d.removal_refused_at)
            ),
            set: [removal_refused_at: nil, updated_at: now]
          )

          {count, _rows} = Repo.delete_all(from(h in EnrolmentHold, where: h.id in ^ids))
          {:ok, count}
        end)
    end

    :ok
  end

  # The removals of devices that these accounts asked for themselves, and
  # that were refused or are still to be done, each as its account, its node
  # and the claim it names. One the reader asked for, for a hold, has no
  # actor.
  defp asked_for(owners) do
    Repo.all(
      from(c in Command,
        where: c.kind == :remove_device and c.account_id in ^owners,
        where: not is_nil(c.actor) and c.state in ^(Command.unfinished() ++ [:refused]),
        select:
          {c.account_id, fragment("?->>'node_id'", c.body),
           fragment("?->>'enrollment_id'", c.body)}
      )
    )
  end

  # Whether one of them is a removal of this claim: it names the claim, or
  # names none, or the row does not say which claim it is
  # (`Commands.removing_device?/2`).
  defp asked?(asked, owner, node_id, claim) do
    Enum.any?(asked, fn {account, node, named} ->
      account == owner and node == node_id and
        (is_nil(named) or is_nil(claim) or named == claim)
    end)
  end

  # Tells owners and an operator what was written, once it is committed.
  defp tell(told) do
    by = Enum.group_by(told, &elem(&1, 1), &elem(&1, 0))
    tell_owners(Map.get(by, :joined, []) ++ Map.get(by, :joined_and_stays, []), &joined/2)
    tell_owners(Map.get(by, :removing, []), &Mailer.send_device_removed_while_held/2)

    for device <- Map.get(by, :joined_and_stays, []) ++ Map.get(by, :stays, []) do
      Alarm.sound(:device_removal_needs_attention,
        account: device.account_id,
        node: device.node_id
      )
    end

    :ok
  end

  defp joined(email, name), do: Mailer.send_device_joined(email, name)

  defp tell_owners([], _mail), do: :ok

  defp tell_owners(devices, mail) do
    owners =
      Repo.all(
        from(a in Account,
          where: a.id in ^Enum.map(devices, & &1.account_id) and a.state == :active,
          select: {a.id, a.email}
        )
      )
      |> Map.new()

    for device <- devices, email = owners[device.account_id] do
      mail.(email, device.name)
    end

    :ok
  end

  defp unrecognised, do: pause("an answer was not recognised")

  defp pause(reason) do
    State.pause(reason)
    :paused
  end
end
