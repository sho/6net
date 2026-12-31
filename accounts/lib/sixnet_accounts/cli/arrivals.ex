defmodule SixnetAccounts.Cli.Arrivals do
  @moduledoc """
  How each of a person's devices stands in an organisation they have just
  joined, for that person, who asked for it as they joined.

  The devices are the account's own, by this service's rows. How each stands is
  the control API's to say, and is read in the person's name.

  ## How long, and how often

  The join is done by now, and nothing here can change that. All of it, the
  waits included, takes three seconds at most. A read that has no answer by then
  is given up, and what it would have said is `:unknown`.

  The control API gives a device its place a moment after it has the membership.
  So while any device is `:not_yet`, the network's nodes are read again, four
  times in all at most. Every read is of a whole list, so there are as many of
  them for one device as for a hundred.
  """

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Cli.Absences
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Control.Direct
  alias SixnetAccounts.Orgs.Approval
  alias SixnetAccounts.Orgs.Org

  @limit_ms 3_000
  # Before the second, the third and the fourth reading of the nodes.
  @pauses_ms [250, 500, 1_000]

  @typedoc """
  The first of these that holds:

    * `:kept_out` - its person keeps it out;
    * `:expired` - it has its place, and its sign-in has expired;
    * `:in` - it is in;
    * `:taken_out` - an owner took it out, and it stays out until one lets it in;
    * `:waiting` - it waits for an owner to let it in;
    * `:not_yet` - none of these, at the moment it was read. It has not finished
      joining 6net, or its place is still to be made;
    * `:unknown` - the control API did not say.
  """
  @type state :: :kept_out | :expired | :in | :taken_out | :waiting | :not_yet | :unknown

  @type arrival :: %{node_id: Ecto.UUID.t(), name: String.t() | nil, state: state()}

  @doc """
  The account's devices, the first seen first, and how each stands in the
  organisation. One that is being removed is left out. `:unknown` where the
  devices themselves could not be read in time.

  `in_force?` is whether the control API is known to have the membership. Where
  it is not, only what the person keeps out can be told, and that alone is read.
  """
  @spec read(Account.t(), Org.t(), boolean()) :: [arrival()] | :unknown
  def read(%Account{} = account, %Org{} = org, in_force?) do
    deadline = now() + @limit_ms

    case ask([fn -> devices(account) end], deadline) do
      [[_one | _more] = devices] -> stand(account, org, devices, in_force?, deadline)
      [none_or_unknown] -> none_or_unknown
    end
  end

  defp devices(account) do
    for %{removing: false} = device <- Devices.list(account, live: false),
        do: Map.take(device, [:node_id, :name])
  end

  defp stand(account, org, devices, false, deadline) do
    [kept_out] = ask([fn -> Absences.kept_out_of(account, org) end], deadline)
    tell(devices, %{kept_out: kept_out, nodes: :unknown, removed: :unknown, waiting: :unknown})
  end

  defp stand(account, org, devices, true, deadline) do
    [kept_out, nodes, removed, waiting] =
      ask(
        [
          fn -> Absences.kept_out_of(account, org) end,
          fn -> nodes(account, org) end,
          fn -> Approval.theirs_on(:removed, account, org) end,
          fn -> Approval.theirs_on(:waiting, account, org) end
        ],
        deadline
      )

    said = %{kept_out: kept_out, nodes: nodes, removed: removed, waiting: waiting}
    settle(devices, said, fn -> nodes(account, org) end, @pauses_ms, deadline)
  end

  # A reading of the nodes that has no answer leaves the one before it.
  defp settle(devices, said, nodes, pauses, deadline) do
    told = tell(devices, said)

    with [pause | pauses] <- pauses,
         true <- Enum.any?(told, &(&1.state == :not_yet)),
         true <- left(deadline) > pause do
      Process.sleep(pause)
      [now] = ask([nodes], deadline)
      said = if now == :unknown, do: said, else: %{said | nodes: now}
      settle(devices, said, nodes, pauses, deadline)
    else
      _done -> told
    end
  end

  defp tell(devices, said), do: Enum.map(devices, &Map.put(&1, :state, state(&1.node_id, said)))

  # Where it is not known what the person keeps out, nothing else is told: a
  # device they keep out would be told of as one that is on its way.
  defp state(_node_id, %{kept_out: :unknown}), do: :unknown

  defp state(node_id, %{kept_out: kept_out} = said) do
    cond do
      node_id in kept_out -> :kept_out
      said.nodes == :unknown -> :unknown
      is_map_key(said.nodes, node_id) -> said.nodes[node_id]
      said.removed == :unknown -> :unknown
      node_id in said.removed -> :taken_out
      said.waiting == :unknown -> :unknown
      node_id in said.waiting -> :waiting
      true -> :not_yet
    end
  end

  # The network's nodes, each with how it stands if it is the account's. One row
  # that cannot be read is a device that would be missing.
  defp nodes(%Account{id: id} = account, org) do
    with {:ok, %{"nodes" => rows}} when is_list(rows) <-
           Direct.read(account, "/networks/#{org.id}/nodes"),
         read = Enum.map(rows, &node(&1, id)),
         false <- :unread in read do
      Map.new(read)
    else
      _not_said -> :unknown
    end
  end

  defp node(%{"node_id" => node_id} = row, account_id) do
    case Ecto.UUID.cast(node_id) do
      {:ok, node_id} -> {node_id, place(row, account_id)}
      :error -> :unread
    end
  end

  defp node(_other, _account_id), do: :unread

  # One whose sign-in has expired is listed still, with the address it keeps.
  defp place(%{"owner" => %{"kind" => "user", "id" => id}} = row, id) do
    case row do
      %{"claim_lapsed" => true} -> :expired
      %{"address" => address} when is_binary(address) -> :in
      _unreadable -> :unknown
    end
  end

  defp place(_anothers, _account_id), do: :unknown

  # Asks all of these at once, and gives each one's answer in their order:
  # `:unknown` for one that failed, or that has none by the deadline.
  defp ask(questions, deadline) do
    tasks =
      Enum.map(questions, &Task.Supervisor.async_nolink(SixnetAccounts.TaskSupervisor, &1))

    for {task, answer} <- Task.yield_many(tasks, left(deadline)) do
      case answer || Task.shutdown(task, :brutal_kill) do
        {:ok, said} -> said
        _none -> :unknown
      end
    end
  end

  defp left(deadline), do: max(deadline - now(), 0)
  defp now, do: System.monotonic_time(:millisecond)
end
