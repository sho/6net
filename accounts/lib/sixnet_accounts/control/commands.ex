defmodule SixnetAccounts.Control.Commands do
  @moduledoc """
  Writes the commands that make the control API match what was decided here,
  and says what calls each one is.

  Write a command in the transaction that makes the change. Either neither
  exists afterwards, or the command does and will be delivered. Once the
  transaction has committed, `SixnetAccounts.Control.deliver/1` starts it at
  once; a job written beside it makes sure of it.

  The organisation's row is locked as a command is written, and the lane hands
  out its numbers one transaction at a time, so a lane's order is the order
  its changes were committed in.
  """

  import Ecto.Query
  import SixnetAccounts.Control.Clock

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.DeliverWorker
  alias SixnetAccounts.Control.Lane
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Share
  alias SixnetAccounts.Repo

  @unfinished Command.unfinished()

  @type actor :: %{String.t() => String.t()} | nil

  @doc """
  The account as the actor of a change. It is stored with the command and sent
  the same every time, because the control API counts a different actor as a
  different call.
  """
  @spec actor(Account.t()) :: actor()
  def actor(%Account{id: id, label: label}),
    do: %{"kind" => "user", "id" => id, "display" => String.replace(label, ~r/\p{C}/u, "")}

  ## Writing

  @typedoc """
  `reconciling: true` is for an operator's reconciliation, which runs without
  the job system: the sweep finds what it wrote.
  """
  @type opts :: [reconciling: boolean()]

  @doc "Makes the organisation's network, with its name and slug."
  @spec put_network(Org.t(), actor(), opts()) :: Command.t()
  def put_network(%Org{} = org, actor, opts \\ []) do
    write(:put_network, org, nil, actor, %{"name" => org.name, "slug" => org.slug}, opts)
  end

  @doc """
  Renames the organisation's network. It goes after the network's creation in
  the lane, and sends no slug: the control API keeps the one it was made with,
  which may not be the one asked for first (`replace_slug/2`), and refuses a
  different one.
  """
  @spec rename_network(Org.t(), actor(), opts()) :: Command.t()
  def rename_network(%Org{} = org, actor, opts \\ []) do
    write(:put_network, org, nil, actor, %{"name" => org.name}, opts)
  end

  @spec add_member(Org.t(), Account.t(), actor(), opts()) :: Command.t()
  def add_member(%Org{} = org, %Account{} = account, actor, opts \\ []) do
    body =
      if account.email,
        do: %{"label" => account.label, "handle" => account.email},
        else: %{"label" => account.label}

    write(:add_member, org, account.id, actor, body, opts)
  end

  @spec remove_member(Org.t(), Ecto.UUID.t(), actor(), opts()) :: Command.t()
  def remove_member(%Org{} = org, account_id, actor, opts \\ []) do
    write(:remove_member, org, account_id, actor, %{}, opts)
  end

  @spec close_network(Org.t(), actor(), opts()) :: Command.t()
  def close_network(%Org{} = org, actor, opts \\ []) do
    write(:close_network, org, nil, actor, %{}, opts)
  end

  @doc """
  Lets go of a device, in every network: of the claim the account has on it,
  and of no other. `personal` is its owner's personal organisation.

  The command names the claim by the enrolment that made it, where the row
  says which that was. A node is one device whoever has it, and by the time
  the command is delivered it may be another account's: the control API then
  finds this claim over already and leaves theirs alone. A row that does not
  say has its claim read first (`steps/1`).
  """
  @spec remove_device(Org.t(), Device.t(), actor(), opts()) :: Command.t()
  def remove_device(%Org{personal: true} = personal, %Device{} = device, actor, opts \\ []) do
    body =
      if device.enrollment_id,
        do: %{"node_id" => device.node_id, "enrollment_id" => device.enrollment_id},
        else: %{"node_id" => device.node_id}

    write(:remove_device, personal, device.account_id, actor, body, opts)
  end

  @doc """
  Whether a removal of this claim on the device is still on its way in its
  owner's lane: one that names the same claim, or one that names none and
  will let go of whichever the account has when it is delivered.
  """
  @spec removing_device?(Org.t(), Device.t()) :: boolean()
  def removing_device?(%Org{id: lane}, %Device{node_id: node_id, enrollment_id: claim}) do
    removals =
      from(c in Command,
        where: c.lane == ^lane and c.kind == :remove_device and c.state in @unfinished,
        where: fragment("?->>'node_id'", c.body) == ^node_id
      )

    removals =
      if claim,
        do:
          where(
            removals,
            [c],
            is_nil(fragment("?->>'enrollment_id'", c.body)) or
              fragment("?->>'enrollment_id'", c.body) == ^claim
          ),
        else: removals

    Repo.exists?(removals)
  end

  @spec share_port(Org.t(), Share.t(), actor(), opts()) :: Command.t()
  def share_port(%Org{id: id} = org, %Share{org_id: id} = share, actor, opts \\ []) do
    write(:share_port, org, share.account_id, actor, share_body(share), opts)
  end

  @spec unshare_port(Org.t(), Share.t(), actor(), opts()) :: Command.t()
  def unshare_port(%Org{id: id} = org, %Share{org_id: id} = share, actor, opts \\ []) do
    write(:unshare_port, org, share.account_id, actor, share_body(share), opts)
  end

  defp share_body(share) do
    %{
      "share_id" => share.id,
      "node_id" => share.node_id,
      "port" => share.port,
      "kind" => share.kind
    }
  end

  @doc """
  Removes a person for good. It is in a lane of its own, and waits until no
  unfinished command anywhere names the account.
  """
  @spec remove_person(Ecto.UUID.t(), actor(), opts()) :: Command.t()
  def remove_person(account_id, actor, opts \\ []) do
    write(:remove_person, nil, account_id, actor, %{}, opts)
  end

  defp write(kind, org, account_id, actor, body, opts) do
    true = Repo.in_transaction?()
    opts = Keyword.validate!(opts, reconciling: false)
    if org, do: Orgs.lock(org.id)
    lane = if org, do: org.id, else: account_id

    command =
      Repo.insert!(%Command{
        lane: lane,
        seq: next_seq(lane),
        kind: kind,
        org_id: org && org.id,
        account_id: account_id,
        actor: actor,
        body: body,
        reconciling: opts[:reconciling]
      })

    if not opts[:reconciling], do: DeliverWorker.queue(lane)
    command
  end

  # The lane's row is held until the transaction ends, so whoever takes the
  # next number has also committed next.
  defp next_seq(lane) do
    {1, [%{next_seq: next}]} =
      Repo.insert_all(Lane, [%{lane: lane, next_seq: 2}],
        on_conflict: [inc: [next_seq: 1]],
        conflict_target: :lane,
        returning: [:next_seq]
      )

    next - 1
  end

  @doc """
  Puts a network's creation in the place of one whose slug was taken, as a new
  command with a new slug. The caller holds the organisation and the lane.
  """
  @spec replace_slug(Command.t(), Org.t()) :: Command.t()
  def replace_slug(%Command{kind: :put_network} = old, %Org{} = org) do
    org = org |> Ecto.Changeset.change(slug: Orgs.Slug.new(org.name)) |> Repo.update!()

    Repo.insert!(%Command{
      lane: old.lane,
      seq: old.seq,
      kind: :put_network,
      org_id: old.org_id,
      actor: old.actor,
      body: %{old.body | "slug" => org.slug},
      reconciling: old.reconciling,
      attempts: old.attempts + 1
    })
  end

  ## Sending

  @typedoc "One HTTP call of a command. `name` is the last part of its key."
  @type step :: %{
          name: String.t(),
          role: SixnetAccounts.Control.Verdict.role(),
          method: atom(),
          path: String.t(),
          body: map() | nil,
          confirm: (map() -> boolean())
        }

  @doc """
  The calls a command is, in order. Each is made from the answer to the one
  before, and is `nil` when that left nothing to do, or `{:refuse, alarm}`
  when it showed that the command must not be carried out: it is refused,
  and the alarm of that name is sounded.
  """
  @spec steps(Command.t()) :: [(map() | nil -> step() | nil | {:refuse, atom()})]
  def steps(%Command{kind: :put_network, org_id: org_id, body: body}) do
    [fn _first -> step("network", :network, :put, "/networks/#{org_id}", body, named(org_id)) end]
  end

  def steps(%Command{kind: :add_member, org_id: org_id, account_id: person, body: body}) do
    [
      fn _first -> step("person", :person, :put, "/people/#{person}", body, named(person)) end,
      fn _person ->
        path = "/networks/#{org_id}/members/#{person}"
        step("member", :other, :put, path, %{}, member(org_id, person))
      end
    ]
  end

  def steps(%Command{kind: :remove_member, org_id: org_id, account_id: person}) do
    path = "/networks/#{org_id}/members/#{person}"
    [fn _first -> step("member", :removal, :delete, path, nil, member(org_id, person)) end]
  end

  def steps(%Command{kind: :close_network, org_id: org_id}) do
    path = "/networks/#{org_id}/closure"
    [fn _first -> step("closure", :closure, :put, path, %{}, named(org_id)) end]
  end

  # The claim the command names is taken back by its enrolment, which ends
  # that claim and leaves a later one alone.
  def steps(%Command{kind: :remove_device, body: %{"node_id" => node, "enrollment_id" => claim}})
      when is_binary(claim) do
    [fn _first -> release(claim, node) end]
  end

  # One that names none reads the account's claim first, in its personal
  # network, where every device of a person's is and nobody else's. Not
  # there, or not theirs: there is nothing of theirs to let go of.
  #
  # A claim is let go of by its enrolment and in no other way. A control API
  # that does not say which enrolment made the claim is one from before it
  # could, and deleting the node there would take it from whoever has it by
  # the time the call lands. So nothing is removed, and an operator is told
  # (`SixnetAccounts.Control.Lanes`).
  def steps(%Command{kind: :remove_device, org_id: org_id, account_id: owner, body: body}) do
    %{"node_id" => node} = body
    path = "/networks/#{org_id}/nodes/#{node}"

    [
      fn _first -> step("find", :lookup, :get, path, nil, &(&1["node_id"] == node)) end,
      fn
        %{"owner" => %{"kind" => "user", "id" => ^owner}, "enrollment_id" => claim}
        when is_binary(claim) ->
          release(claim, node)

        %{"owner" => %{"kind" => "user", "id" => ^owner}} ->
          {:refuse, :device_removal_needs_attention}

        _not_theirs ->
          nil
      end
    ]
  end

  def steps(%Command{kind: :share_port, org_id: org_id, body: body}) do
    %{"node_id" => node, "port" => port, "kind" => kind} = body

    [
      fn _first ->
        path = "/networks/#{org_id}/nodes/#{node}/services/#{port}"
        step("service", :share, :put, path, %{"kind" => kind}, &uuid?(&1["id"]))
      end,
      fn %{"id" => service} ->
        path = "/networks/#{org_id}/services/#{service}/approval"
        step("approval", :share, :put, path, %{}, named(service))
      end
    ]
  end

  # The service's id comes from the share's own answer. If that was lost and
  # the share then replaced by a reconciliation, it is looked for.
  def steps(%Command{kind: :unshare_port, org_id: org_id, body: body}) do
    %{"node_id" => node, "port" => port} = body

    remove =
      &step("service", :removal, :delete, "/networks/#{org_id}/services/#{&1}", nil, named(&1))

    case service_id(body) do
      nil ->
        [
          fn _first ->
            path = "/networks/#{org_id}/services?node_id=#{node}"
            step("find", :closure, :get, path, nil, &is_list(&1["services"]))
          end,
          fn %{"services" => services} ->
            case Enum.find(services, &(&1["port"] == port and &1["state"] != "removed")) do
              %{"id" => service} -> remove.(service)
              nil -> nil
            end
          end
        ]

      service ->
        [fn _first -> remove.(service) end]
    end
  end

  def steps(%Command{kind: :remove_person, account_id: person}) do
    [fn _first -> step("person", :removal, :delete, "/people/#{person}", nil, named(person)) end]
  end

  defp step(name, role, method, path, body, confirm),
    do: %{name: name, role: role, method: method, path: path, body: body, confirm: confirm}

  defp release(claim, node) do
    confirm = &(&1["id"] == claim and &1["node_id"] in [node, nil])
    step("claim", :removal, :delete, "/enrollments/#{claim}", nil, confirm)
  end

  defp named(id), do: &(&1["id"] == id)

  defp member(org_id, person),
    do: &(&1["network_id"] == org_id and &1["person_id"] == person)

  defp uuid?(value), do: match?({:ok, _id}, Ecto.UUID.cast(value))

  defp service_id(%{"share_id" => id}),
    do: Repo.one(from(s in Share, where: s.id == ^id, select: s.service_id))

  @doc "What a step's key is. It is the same for every try until the key's age changes its epoch."
  @spec key(Command.t(), step()) :: String.t()
  def key(%Command{id: id, key_epoch: epoch}, %{name: name}), do: "cmd:#{id}:#{epoch}:#{name}"

  ## What we know

  @doc "The facts a verdict needs, read now."
  @spec facts(Command.t()) :: SixnetAccounts.Control.Verdict.facts()
  def facts(%Command{} = command) do
    %{
      account_active: account_active?(command.account_id),
      org_closed:
        command.org_id != nil and
          Repo.exists?(from(o in Org, where: o.id == ^command.org_id and not is_nil(o.closed_at))),
      known: known?(command),
      lost_answer: command.lost_answer,
      reconciling: command.reconciling
    }
  end

  defp account_active?(nil), do: true

  defp account_active?(id),
    do: Repo.exists?(from(a in Account, where: a.id == ^id and a.state == :active))

  # Whether what this removes has been there, and not been removed since.
  defp known?(%Command{kind: :remove_member} = c) do
    from(d in delivered(),
      where: d.lane == ^c.lane and d.account_id == ^c.account_id,
      where: d.kind in [:add_member, :remove_member],
      order_by: [desc: d.seq],
      limit: 1,
      select: d.kind
    )
    |> Repo.one() == :add_member
  end

  defp known?(%Command{kind: :remove_person, account_id: account_id}) do
    named = from(d in delivered(), where: d.account_id == ^account_id)

    Repo.exists?(from(d in named, where: d.kind == :add_member)) and
      not Repo.exists?(from(d in named, where: d.kind == :remove_person))
  end

  # An event named it: the node, and the claim on it where the command names
  # one.
  defp known?(%Command{kind: :remove_device, body: %{"node_id" => node} = body}) do
    case body["enrollment_id"] do
      nil ->
        Repo.exists?(from(d in Device, where: d.node_id == ^node)) and
          not removed_before?(:remove_device, "node_id", node)

      claim ->
        Repo.exists?(from(d in Device, where: d.node_id == ^node and d.enrollment_id == ^claim)) and
          not removed_before?(:remove_device, "enrollment_id", claim)
    end
  end

  defp known?(%Command{kind: :unshare_port, body: %{"share_id" => share} = body}),
    do: service_id(body) != nil and not removed_before?(:unshare_port, "share_id", share)

  defp known?(_not_a_removal), do: false

  defp removed_before?(kind, field, id) do
    Repo.exists?(
      from(d in delivered(), where: d.kind == ^kind and fragment("?->>?", d.body, ^field) == ^id)
    )
  end

  defp delivered, do: from(d in Command, where: d.state == :delivered)

  @doc "The first command in a lane that still has something to do."
  @spec next(Ecto.UUID.t()) :: Command.t() | nil
  def next(lane) do
    Repo.one(
      from(c in Command,
        where: c.lane == ^lane and c.state in @unfinished,
        order_by: c.seq,
        limit: 1
      )
    )
  end

  @doc "Whether any unfinished command in an organisation's lane names the account."
  @spec named_in_a_lane?(Ecto.UUID.t()) :: boolean()
  def named_in_a_lane?(account_id) do
    Repo.exists?(
      from(c in Command,
        where: c.account_id == ^account_id and c.state in @unfinished and c.kind != :remove_person
      )
    )
  end

  @doc "How an organisation's lane stands. See `t:SixnetAccounts.Orgs.network_status/0`."
  @spec lane_status(Ecto.UUID.t()) :: :empty | :taking_effect | :no_room | :held
  def lane_status(lane) do
    case next(lane) do
      nil ->
        :empty

      command ->
        stopped? =
          Repo.exists?(from(l in Lane, where: l.lane == ^lane and not is_nil(l.stopped_at)))

        cond do
          stopped? or State.paused?() -> :held
          command.state == :waiting -> :no_room
          true -> :taking_effect
        end
    end
  end

  @doc "How long the oldest removal that is not in force yet has waited, in seconds, or `nil`."
  @spec oldest_removal_seconds() :: non_neg_integer() | nil
  def oldest_removal_seconds do
    oldest =
      Repo.one(
        from(c in Command,
          where: c.state in @unfinished and c.kind in ^Command.removals(),
          select: min(c.inserted_at)
        )
      )

    oldest && max(DateTime.diff(DateTime.utc_now(), oldest), 0)
  end

  @doc "Lanes that an operator has to look at."
  @spec stopped_lanes() :: non_neg_integer()
  def stopped_lanes,
    do: Repo.aggregate(from(l in Lane, where: not is_nil(l.stopped_at)), :count)

  @doc "Lanes nobody is working on whose first command is due."
  @spec due_lanes() :: [Ecto.UUID.t()]
  def due_lanes do
    now = DateTime.utc_now()

    firsts =
      from(c in Command,
        where: c.state in @unfinished,
        distinct: c.lane,
        order_by: [c.lane, c.seq],
        select: %{lane: c.lane, next_attempt_at: c.next_attempt_at}
      )

    Repo.all(
      from(f in subquery(firsts),
        join: l in Lane,
        on: l.lane == f.lane,
        where: is_nil(l.stopped_at),
        where: is_nil(l.lease_expires_at) or l.lease_expires_at < db_now(),
        where: is_nil(f.next_attempt_at) or f.next_attempt_at <= ^now,
        select: f.lane
      )
    )
  end
end
