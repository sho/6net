defmodule Sixnet.Overlay.Roster do
  @moduledoc """
  A membership added, a membership ended, a machine removed: what the network
  does when a client says who and what is in it.

  A removal takes the locks an admission of the same subject takes, in the
  same order, so a removal and a join of one machine or one person cannot
  pass each other.

  ## A machine

  `remove_machine/2` locks every network the machine's nodes hold an address
  in, then the nodes, marks the machine removed, refuses its open
  enrolments and revokes its nodes. If a node gained an address in another
  network after the locks were chosen, nothing is written and the answer is
  `{:error, :machine_access_changed}`; the caller tries again.

  A machine made for a computer is `{:error, :computer_machine}`:
  `remove_subject/2` removes it.

  ## A computer, its machine, or a runtime

  `remove_subject/2` marks the subject removed, ends the enrolments nobody has
  used and lets go of the nodes, all in one transaction or not at all: a
  computer's are those of every machine made for it, in its own network. A node
  another tenant has too would stay that one's. The keys of the enrolments it
  ended are withdrawn from the head once it has committed, and control refuses
  them whether or not the head could be told.

  The subject's row comes before every other lock, as an enrolment for a
  computer takes it (`Sixnet.Overlay.enroll_computer/5`): an enrolment that is
  under way is waited for and then ended, and none begins after. The enrolments
  and the nodes are read once the networks are locked, and a registration takes
  its network's lock too, so a device that is registering is either among them or
  refused.

  A subject that is removed already is gone through again, and keeps the time it
  was removed. Of two removals at once the second waits for the first, and keeps
  the first's time.

  A live claim of another tenant than the subject's is a row nothing writes. It
  is logged and answered as a failure, `{:error, :claim_of_another_tenant}`, by
  this and by `remove_machine/2`, and never as a subject that is not there.

  ## A membership

  `add_membership/2` adds the person to an open network, or restores a
  membership that had ended, and queues the pass that gives their nodes an
  address there. A closed network answers `{:error, :organization_closed}`.

  `end_membership/2` ends the person's live membership of a network and
  withdraws the addresses their nodes held there by it. A device that another
  network exports there over a link keeps its address, as the link's, with
  nothing that was opened for it while it was there in its own right
  (`Sixnet.Overlay.UserGrants`, "A place that is a link's"). While the
  network is closed there is no live membership: the close ended them all at one
  instant, and a reopen restores exactly those. Ending one then moves its
  end from that instant to now, so a reopen leaves it ended.

  `remove_person/1` ends all they hold and marks them removed, in one
  transaction that takes its locks once. What a close had ended is ended
  again after it, as `end_membership/2` does, so no reopen restores them.

  ## A network

  `close_network/1` stops the network carrying anything: every live
  membership ends at the instant of the close, and every node with an
  address there is rendered again without it. No node is revoked and no
  address withdrawn, so `reopen_network/1` restores the memberships the
  close ended and the network is as it was. A reopen gives each machine and
  runtime registered there its place, if it has none
  (`Sixnet.Overlay.GrantWorker`, "At a reopen"). A node whose every network
  of its own is closed is refused on the control channel until one reopens;
  one it is in by a link is not its own. The platform's own network is never
  closed: that is `{:error, :platform_network}`.

  Both take the network's row, then each member's lock in ascending id, then
  the network locks of every network those members are in: the order a join
  and a removal take them in.

  ## A network it has not locked

  Every call here locks all the networks it may need at once, in order, and
  none after that. A person's device can be attached to another tenant while
  the call runs, under locks that are not this call's, and so be in a network
  that was not there to lock. If what is being done needs that network the call
  starts again from the beginning, at most three times. It cannot where it is
  part of a caller's transaction, whose locks it cannot let go: there, or after
  the third, the answer is `{:error, :machine_access_changed}`, nothing is
  written and the caller tries again.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.Repo
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject

  require Logger

  @platform_id Network.platform_id()
  @open_states [:minting, :issued, :registered, :exchanged]

  @spec remove_machine(Actor.t(), Subject.t()) ::
          {:ok, Subject.t()}
          | {:error, :computer_machine | :tenant_mismatch | :machine_access_changed | term()}
  def remove_machine(%Actor{}, %Subject{kind: "machine", computer_id: computer_id})
      when is_binary(computer_id),
      do: {:error, :computer_machine}

  def remove_machine(
        %Actor{network_id: id} = actor,
        %Subject{kind: "machine", organization_id: id} = machine
      ) do
    AfterCommit.transact(fn ->
      seeded = removal_networks(machine)

      with :ok <- Overlay.lock_machine_organizations(seeded),
           :ok <- lock_nodes(machine.id),
           :ok <- unchanged(machine, seeded),
           {:ok, removed} <- machine |> Repo.reload!() |> Subjects.remove(),
           :ok <- end_enrollments(actor, machine.id) do
        revoke_nodes(actor, removed, MapSet.new(seeded))
      end
    end)
  end

  def remove_machine(%Actor{}, %Subject{kind: "machine"}), do: {:error, :tenant_mismatch}

  @doc "Removes a computer, a computer's machine or a runtime, with all it holds. See the moduledoc."
  @spec remove_subject(Actor.t(), Subject.t()) ::
          {:ok, Subject.t()} | {:error, :tenant_mismatch | :machine_access_changed | term()}
  def remove_subject(
        %Actor{network_id: network_id} = actor,
        %Subject{kind: kind, organization_id: network_id} = subject
      )
      when kind in ["computer", "machine", "runtime"] do
    reason = "#{kind} removed"

    transact(fn ->
      with {:ok, removed} <- subject |> held_row() |> Subjects.remove(),
           {owner, ids} = holders(removed),
           seeded = held_networks(removed, held_nodes(owner, ids)),
           :ok <- Overlay.lock_machine_organizations(seeded),
           :ok <- EnrollmentFlow.end_unused(actor, owner, ids, reason),
           # Before or after the enrolments: no node is made meanwhile, since a
           # registration waits for the network's lock, which is held by now.
           nodes = held_nodes(owner, ids),
           :ok <- each(nodes, &Ledger.lock_now(NodeEvent.ledger_spec(), &1.id, Repo)),
           :ok <- each(nodes, &release(actor, &1, removed, reason, MapSet.new(seeded))) do
        {:ok, removed}
      end
    end)
  end

  def remove_subject(%Actor{}, %Subject{}), do: {:error, :tenant_mismatch}

  # Read under its own lock, so a removal that waited for another of the same
  # subject finds it removed, and keeps the first `removed_at`. It is the lock
  # the update takes anyway, and waits for an enrolment that holds the row
  # (`Sixnet.Subjects.hold_live/1`).
  defp held_row(%Subject{id: id}),
    do: Repo.one!(from(s in Subject, where: s.id == ^id, lock: "FOR NO KEY UPDATE"))

  # Whose claims a subject's nodes are held by.
  defp holders(%Subject{kind: "computer"} = computer),
    do: {:machine_id, Repo.all(from(m in Subjects.machines_of(computer), select: m.id))}

  defp holders(%Subject{kind: "machine", id: id}), do: {:machine_id, [id]}
  defp holders(%Subject{kind: "runtime", id: id}), do: {:case_runtime_id, [id]}

  # In the order their locks are taken.
  defp held_nodes(owner, ids),
    do: ids |> Enum.flat_map(&NodeClaims.active_nodes(owner, &1)) |> Enum.sort_by(& &1.id)

  defp held_networks(%Subject{organization_id: home}, nodes),
    do: Enum.uniq([home | Enum.flat_map(nodes, &Overlay.node_revocation_org_ids(&1.id))])

  # The end of a node the subject had is always an event at home, also of one that
  # has its only places elsewhere: home is where the subject was. The caller holds
  # the lock a place is given under.
  defp release(actor, node, %Subject{organization_id: home} = removed, reason, locked) do
    told = told_at_home?(node.id, removed)

    with {:ok, _released} <-
           Overlay.release_node_under_locks(actor, node, removed.tenant_id, reason, locked) do
      if told, do: :ok, else: ResourceChanges.announce(home, "nodes", node.id)
    else
      # Found by its live claim, so this is no absence, and is not answered as one.
      {:error, :node_not_claimed} ->
        Logger.error(
          "Removal refused: a live claim is not of its subject's tenant, and nothing writes " <>
            "such a claim - node_id: #{node.id}, subject_id: #{removed.id}"
        )

        {:error, :claim_of_another_tenant}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Whether the release tells of the node at home: by the end of its place there,
  # or because it has none in the tenant's networks
  # (`Sixnet.Overlay.Nodes.release/5`). The platform's own subject has no tenant.
  defp told_at_home?(node_id, %Subject{organization_id: home, tenant_id: nil}),
    do: home in Grants.active_organization_ids(node_id)

  defp told_at_home?(node_id, %Subject{organization_id: home, tenant_id: tenant_id}) do
    places = Grants.active_organization_ids(node_id, tenant_id)
    places == [] or home in places
  end

  @doc "Takes, now, the network locks `remove_machine/2` will take for `machine`."
  @spec lock_machine_removal(Subject.t()) :: :ok | {:error, term()}
  def lock_machine_removal(%Subject{kind: "machine"} = machine),
    do: machine |> removal_networks() |> Overlay.lock_machine_organizations()

  @spec add_membership(Subject.t(), Network.t()) ::
          {:ok, Membership.t()} | {:error, :organization_closed | term()}
  def add_membership(%Subject{kind: "user", id: user_id}, %Network{id: network_id}) do
    AfterCommit.transact(fn ->
      with :ok <- hold_open(network_id),
           :ok <- Overlay.lock_user_admission(user_id),
           {:ok, added} <- Subjects.add_member(network_id, user_id),
           {:ok, _job} <- Overlay.enqueue_user_grant_reconciliation(user_id) do
        {:ok, added}
      end
    end)
  end

  @spec close_network(Network.t()) ::
          {:ok, Network.t()} | {:error, :already_closed | :platform_network | term()}
  def close_network(%Network{id: @platform_id}), do: {:error, :platform_network}

  def close_network(%Network{id: network_id}) do
    transact(fn ->
      with :ok <- lock_network(network_id),
           {:ok, locked} <- lock_members(live_member_ids(network_id), network_id),
           {:ok, closed} <- mark_closed(network_id),
           :ok <- end_for_close(closed, locked),
           {:ok, _jobs} <- Overlay.enqueue_network_render(network_id),
           {:ok, _jobs} <- OrgLinks.enqueue_consumers(network_id) do
        {:ok, closed}
      end
      |> unless_already(:already_closed)
    end)
    |> already()
  end

  @spec reopen_network(Network.t()) :: {:ok, Network.t()} | {:error, :not_closed | term()}
  def reopen_network(%Network{id: network_id}) do
    transact(fn ->
      with :ok <- lock_network(network_id),
           %DateTime{} = closed_at <- closed_at(network_id) || {:error, :not_closed},
           {:ok, locked} <- lock_members(ended_by_close_ids(network_id, closed_at), network_id),
           {:ok, reopened} <- mark_reopened(network_id),
           :ok <- restore_ended_by_close(network_id, closed_at, locked),
           {:ok, _jobs} <- network_id |> GrantWorker.owed() |> GrantWorker.enqueue_owed(),
           {:ok, _jobs} <- Overlay.enqueue_network_render(network_id),
           {:ok, _jobs} <- OrgLinks.enqueue_consumers(network_id) do
        {:ok, reopened}
      end
      |> unless_already(:not_closed)
    end)
    |> already()
  end

  # For a transaction that locks networks and then reconciles under them.
  defp transact(fun) do
    case Nodes.with_fresh_orgs(fn -> AfterCommit.transact(fun) end) do
      {:error, {:revocation_orgs_changed, _node_id}} -> {:error, :machine_access_changed}
      result -> result
    end
  end

  # A network that is already so has had nothing written, so its transaction
  # ends and is not rolled back. A rollback would take with it the transaction
  # of a caller that answers this as done.
  defp unless_already({:error, reason}, reason), do: {:ok, {:already, reason}}
  defp unless_already(result, _reason), do: result

  defp already({:ok, {:already, reason}}), do: {:error, reason}
  defp already(result), do: result

  # A join reads the row `FOR SHARE` and waits behind this.
  defp lock_network(network_id) do
    query =
      from(n in Network, where: n.id == ^network_id, select: n.id, lock: "FOR NO KEY UPDATE")

    if Repo.all(query) == [network_id], do: :ok, else: {:error, :not_found}
  end

  defp live_member_ids(network_id) do
    Repo.all(
      from(m in Membership,
        where: m.organization_id == ^network_id and is_nil(m.ended_at),
        order_by: m.user_id,
        select: m.user_id
      )
    )
  end

  defp ended_by_close_ids(network_id, closed_at) do
    Repo.all(
      from(m in Membership,
        where: m.organization_id == ^network_id and m.ended_at == ^closed_at,
        order_by: m.user_id,
        select: m.user_id
      )
    )
  end

  # The row lock keeps a join out, so the members read before these locks are
  # the members after them; a membership ended meanwhile is simply not found
  # live by the update that follows.
  defp lock_members(user_ids, network_id) do
    with :ok <- each(user_ids, &Overlay.lock_user_admission/1),
         org_ids = [network_id | Overlay.organization_ids_for_users(user_ids)],
         :ok <- Overlay.lock_machine_organizations(org_ids) do
      {:ok, MapSet.new(org_ids)}
    end
  end

  defp mark_closed(network_id) do
    now = DateTime.utc_now()

    from(n in Network, where: n.id == ^network_id and is_nil(n.closed_at), select: n)
    |> Repo.update_all(set: [closed_at: now, updated_at: now])
    |> case do
      {1, [closed]} -> {:ok, closed}
      {0, []} -> {:error, :already_closed}
    end
  end

  defp mark_reopened(network_id) do
    from(n in Network, where: n.id == ^network_id and not is_nil(n.closed_at), select: n)
    |> Repo.update_all(set: [closed_at: nil, updated_at: DateTime.utc_now()])
    |> case do
      {1, [reopened]} -> {:ok, reopened}
      {0, []} -> {:error, :not_closed}
    end
  end

  # Stamped with the close's own instant, which is how a reopen finds them.
  defp end_for_close(%Network{id: network_id, closed_at: closed_at}, locked) do
    {_count, user_ids} =
      from(m in Membership,
        where: m.organization_id == ^network_id and is_nil(m.ended_at),
        select: m.user_id
      )
      |> Repo.update_all(set: [ended_at: closed_at, updated_at: closed_at])

    reconcile(user_ids, locked)
  end

  # After `closed_at` is cleared, so each pass reads the membership as live
  # in an open network.
  defp restore_ended_by_close(network_id, closed_at, locked) do
    {_count, user_ids} =
      from(m in Membership,
        where: m.organization_id == ^network_id and m.ended_at == ^closed_at,
        select: m.user_id
      )
      |> Repo.update_all(set: [ended_at: nil, updated_at: DateTime.utc_now()])

    reconcile(user_ids, locked)
  end

  defp reconcile(user_ids, locked) do
    user_ids
    |> Enum.sort()
    |> each(&reconcile_person(Subjects.get(&1), locked))
  end

  defp reconcile_person(%Subject{id: user_id} = user, locked) do
    with {:ok, _reconciled} <- Overlay.reconcile_locked_user_grants(user, locked),
         {:ok, _job} <- Overlay.enqueue_user_grant_reconciliation(user_id) do
      :ok
    end
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  `:ok` while the network is open, held until the caller's transaction commits,
  so a close cannot pass a join that has read it open. Taken before any
  advisory lock, as a close takes it.
  """
  @spec hold_open(Ecto.UUID.t()) :: :ok | {:error, :organization_closed}
  def hold_open(network_id) do
    query = from(n in Network, where: n.id == ^network_id, select: n.closed_at, lock: "FOR SHARE")

    case Repo.all(query) do
      [%DateTime{}] -> {:error, :organization_closed}
      _open_or_absent -> :ok
    end
  end

  @spec end_membership(Subject.t(), Network.t()) ::
          {:ok, Membership.t()} | {:error, :membership_not_found | term()}
  def end_membership(%Subject{kind: "user", id: user_id} = user, %Network{id: network_id}) do
    transact(fn ->
      with :ok <- Overlay.lock_user_admission(user_id),
           {:ok, locked} <- Overlay.lock_user_organizations(user_id, [network_id]),
           {:ok, ended} <- end_row(network_id, user_id, closed_at(network_id)),
           :ok <- reconcile_person(user, locked) do
        {:ok, ended}
      end
    end)
  end

  @spec remove_person(Subject.t()) :: {:ok, Subject.t()} | {:error, term()}
  def remove_person(%Subject{kind: "user", id: user_id} = user) do
    transact(fn ->
      with :ok <- Overlay.lock_user_admission(user_id),
           {:ok, locked} <- Overlay.lock_user_organizations(user_id),
           :ok <- end_rows(user),
           :ok <- reconcile_person(user, locked) do
        Subjects.remove(user)
      end
    end)
  end

  # Both reads follow the person's lock, which a close and a reopen take, so a
  # membership is live or a close's, and stays the one it is.
  defp end_rows(%Subject{id: user_id} = user) do
    live = for %Network{id: network_id} <- Subjects.networks_of(user), do: {network_id, nil}

    (live ++ ended_by_close(user_id))
    |> Enum.sort_by(fn {network_id, _closed_at} -> network_id end)
    |> each(fn {network_id, closed_at} ->
      with {:ok, _ended} <- end_row(network_id, user_id, closed_at), do: :ok
    end)
  end

  defp ended_by_close(user_id) do
    Repo.all(
      from(m in Membership,
        join: n in Network,
        on: n.id == m.organization_id and n.closed_at == m.ended_at,
        where: m.user_id == ^user_id,
        select: {n.id, n.closed_at}
      )
    )
  end

  # Read after the person's lock, which a close holds until it commits.
  defp closed_at(network_id),
    do: Repo.one(from(n in Network, where: n.id == ^network_id, select: n.closed_at))

  defp end_row(network_id, user_id, nil) do
    Membership
    |> where([m], m.organization_id == ^network_id and m.user_id == ^user_id)
    |> where([m], is_nil(m.ended_at))
    |> stamp(DateTime.utc_now())
  end

  # A reopen restores whatever ended at `closed_at` exactly, so this end is
  # after it even where this host's clock is behind the one that closed it.
  defp end_row(network_id, user_id, %DateTime{} = closed_at) do
    after_close = DateTime.add(closed_at, 1, :microsecond)

    Membership
    |> where([m], m.organization_id == ^network_id and m.user_id == ^user_id)
    |> where([m], m.ended_at == ^closed_at)
    |> stamp(Enum.max([DateTime.utc_now(), after_close], DateTime))
  end

  defp stamp(query, now) do
    case Repo.update_all(select(query, [m], m), set: [ended_at: now, updated_at: now]) do
      {1, [membership]} -> {:ok, membership}
      {0, []} -> {:error, :membership_not_found}
    end
  end

  defp nodes(machine_id),
    do: :machine_id |> NodeClaims.active_nodes(machine_id) |> Enum.sort_by(& &1.id)

  defp removal_networks(machine) do
    [
      machine.organization_id
      | Enum.flat_map(nodes(machine.id), &Overlay.node_revocation_org_ids(&1.id))
    ]
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp lock_nodes(machine_id) do
    Enum.reduce_while(nodes(machine_id), :ok, fn node, :ok ->
      case Ledger.lock_now(NodeEvent.ledger_spec(), node.id, Repo) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp unchanged(machine, seeded) do
    current = MapSet.new(removal_networks(machine))

    if MapSet.subset?(current, MapSet.new(seeded)) do
      :ok
    else
      Logger.error(
        "Machine removal network set changed - machine_id: #{machine.id}, network_count: #{MapSet.size(current)}"
      )

      {:error, :machine_access_changed}
    end
  end

  defp end_enrollments(actor, machine_id) do
    from(e in Enrollment,
      where: e.machine_id == ^machine_id and e.state in ^@open_states,
      order_by: e.id
    )
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn enrollment, :ok ->
      case Overlay.refuse_enrollment(actor, enrollment, "machine removed") do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp revoke_nodes(actor, removed, seeded) do
    with :ok <- each(nodes(removed.id), &release(actor, &1, removed, "machine removed", seeded)),
         do: {:ok, removed}
  end
end
