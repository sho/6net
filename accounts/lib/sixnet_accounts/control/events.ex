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
  lost that address.

  ## A device that comes to a person

  A device is one node however many tenants and people have had it, so its id
  may be known here before it is this person's: it was another account's, or
  this one's until it was removed, and has since been given to the person
  again without joining again. Such a device is new to its owner. It is
  written as theirs from now, they are sent the mail, and the hold is applied
  to it, by the time the control API says the person came to have it
  (`registered_at`), never by the time in its id, which is when it first
  joined anything. `new_to_owner/1` decides. It is marked removed when it is in none of its owner's
  organisations, read afresh, or when our own removal of it was delivered
  (`SixnetAccounts.Control.Lanes`).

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

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Control.Anchor
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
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
        with :ok <- anchored(), do: read(token, opts[:wait])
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

    with {:ok, lists} <- read_lists(orgs),
         {:ok, gone} <- gone_everywhere(lists),
         {:ok, held} <- registered_while_held(lists) do
      case Repo.transact(fn -> write(events, from, token, lists, gone, held) end) do
        {:ok, new_devices} ->
          {removed, joined} = Enum.split_with(new_devices, &(&1.node_id in held))
          tell_owners(joined, &Mailer.send_device_joined/2)
          tell_owners(removed, &Mailer.send_device_removed_while_held/2)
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
    case Client.call(%{method: :get, path: "/networks/#{org.id}/nodes"}) do
      {:ok, %Answer{status: 200, body: %{"nodes" => nodes}}} when is_list(nodes) ->
        {:ok, for(node <- nodes, person = person(node), into: %{}, do: {person.node_id, person})}

      # Its events name it, so it was made there and should be found.
      {:ok, %Answer{status: 404, error: "not_found"}} ->
        pause("a network we know of was not found")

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

  defp person(%{"node_id" => node, "owner" => %{"kind" => "user", "id" => owner}} = node_map) do
    with {:ok, node} <- Ecto.UUID.cast(node),
         {:ok, owner} <- Ecto.UUID.cast(owner) do
      %{
        node_id: node,
        owner: owner,
        name: name(node_map["name"]),
        address: node_map["address"] && to_string(node_map["address"]),
        registered_at: registered_at(node_map)
      }
    else
      _not_one -> nil
    end
  end

  defp person(_machine_or_other), do: nil

  # When the person came to have it, where the control API says.
  defp registered_at(%{"registered_at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _other -> nil
    end
  end

  defp registered_at(_node), do: nil

  # The nodes that are new to their owner: not written here at all, written
  # as another account's, or written as this one's and removed before the
  # person came to have the node again.
  #
  # A removed row with no later `registered_at` is left as it is. Our own
  # removal marks the row while a list read a moment before may still name
  # the node, and that is the same device going, not one coming.
  defp new_to_owner(nodes) do
    ids = Enum.map(nodes, & &1.node_id)

    rows =
      Repo.all(from(d in Device, where: d.node_id in ^ids, select: {d.node_id, d}))
      |> Map.new()

    Enum.filter(nodes, fn node ->
      case rows[node.node_id] do
        nil -> true
        %Device{account_id: owner} when owner != node.owner -> true
        %Device{removed_at: nil} -> false
        %Device{removed_at: removed} -> came_after?(node.registered_at, removed)
      end
    end)
  end

  defp came_after?(nil, _removed), do: false
  defp came_after?(at, removed), do: Devices.registered_since?(at, removed)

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

  # Devices not seen before whose owner's enrolling was held when they
  # registered: a CLI token had ended, and join material it asked for may have
  # been what they joined with. When a device registered is read from the
  # control API's node itself (`SixnetAccounts.Cli.Devices.registered_at/1`),
  # never from when an event about it happened, which can be after the hold.
  defp registered_while_held(lists) do
    nodes =
      for {org_id, nodes} <- lists, node <- Map.values(nodes), uniq: true, do: {org_id, node}

    new =
      nodes
      |> Enum.map(fn {_org, node} -> node end)
      |> new_to_owner()
      |> MapSet.new(& &1.node_id)

    holds =
      Repo.all(
        from(a in Account,
          where: a.id in ^Enum.map(nodes, fn {_org, node} -> node.owner end),
          where: not is_nil(a.enrolment_hold_from) and not is_nil(a.enrolment_hold_until),
          select: {a.id, {a.enrolment_hold_from, a.enrolment_hold_until}}
        )
      )
      |> Map.new()

    nodes
    |> Enum.uniq_by(fn {_org, node} -> node.node_id end)
    |> Enum.filter(fn {_org, node} ->
      node.node_id in new and Map.has_key?(holds, node.owner)
    end)
    |> Enum.reduce_while({:ok, []}, fn {org_id, node}, {:ok, held} ->
      case Devices.read_node(org_id, node.node_id) do
        {:ok, read} ->
          if within?(Devices.registered_at(read), holds[node.owner]),
            do: {:cont, {:ok, [node.node_id | held]}},
            else: {:cont, {:ok, held}}

        # Gone already: there is nothing to remove.
        {:error, :not_found} ->
          {:cont, {:ok, held}}

        {:error, :unknown} ->
          {:halt, :unknown}
      end
    end)
  end

  # The node's time is the control API's, to the millisecond; the hold's is
  # this host's, to the microsecond (`Devices.registered_within?/3`).
  defp within?({:ok, at}, {from, until}), do: Devices.registered_within?(at, from, until)

  # A node whose time cannot be read is treated as registered in the window.
  defp within?(:error, _hold), do: true

  defp write(events, from, token, lists, gone, held) do
    ours =
      from(s in State,
        where: s.id == 1 and s.cursor == ^from and s.consumer_token == ^token,
        lock: "FOR UPDATE"
      )

    if Repo.exists?(ours) do
      now = DateTime.utc_now()

      new =
        Enum.flat_map(lists, fn {org_id, nodes} -> replace(org_id, Map.values(nodes), now) end)

      Repo.update_all(from(d in Device, where: d.node_id in ^gone and is_nil(d.removed_at)),
        set: [removed_at: now, updated_at: now]
      )

      new = Enum.uniq_by(new, & &1.node_id)
      for device <- new, device.node_id in held, do: remove_held(device)

      if events != [], do: Anchor.keep(List.last(events))
      {:ok, new}
    else
      {:error, :moved}
    end
  end

  # The organisation's rows as the control API listed them. Returns the
  # devices first seen now.
  defp replace(org_id, nodes, now) do
    nodes = known_owners(nodes)
    arrived = new_to_owner(nodes)
    seen = Enum.map(nodes -- arrived, & &1.node_id)

    new =
      for node <- arrived do
        %{
          node_id: node.node_id,
          account_id: node.owner,
          name: node.name,
          first_seen_at: now,
          removed_at: nil,
          inserted_at: now,
          updated_at: now
        }
      end

    # A row there already is one that was another account's or was removed:
    # it is this owner's from now.
    {_count, inserted} =
      Repo.insert_all(Device, new,
        on_conflict: {:replace, [:account_id, :name, :first_seen_at, :removed_at, :updated_at]},
        conflict_target: :node_id,
        returning: [:node_id, :account_id, :name]
      )

    for node <- nodes, node.node_id in seen, node.name != nil do
      renamed =
        from(d in Device,
          where: d.node_id == ^node.node_id,
          where: is_nil(d.name) or d.name != ^node.name
        )

      Repo.update_all(renamed, set: [name: node.name, updated_at: now])
    end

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
    inserted
  end

  # A node whose owner is not an account here is reported to an operator by
  # the reconciliation's report, and left alone.
  defp known_owners(nodes) do
    owners = nodes |> Enum.map(& &1.owner) |> Enum.uniq()
    known = Repo.all(from(a in Account, where: a.id in ^owners, select: a.id))
    Enum.filter(nodes, &(&1.owner in known))
  end

  # Revoked in every network, from the owner's personal organisation's lane.
  defp remove_held(%{node_id: node_id, account_id: owner}) do
    personal = Orgs.personal(%Account{id: owner})
    device = %Device{node_id: node_id, account_id: owner}
    Commands.remove_device(personal, device, nil)
  end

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
