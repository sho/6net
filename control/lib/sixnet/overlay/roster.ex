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

  A machine made for a computer is `{:error, :computer_machine}`: the
  computer is removed instead.

  ## A membership

  `add_membership/2` adds the person to an open network, or restores a
  membership that had ended, and queues the pass that gives their nodes an
  address there. A closed network answers `{:error, :organization_closed}`.

  `end_membership/2` ends the person's live membership of a network and
  withdraws the addresses their nodes held there. While the network is
  closed there is no live membership: the close ended them all at one
  instant, and a reopen restores exactly those. Ending one then moves its
  end from that instant to now, so a reopen leaves it ended.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Repo
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject

  require Logger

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

  @doc "Takes, now, the network locks `remove_machine/2` will take for `machine`."
  @spec lock_machine_removal(Subject.t()) :: :ok | {:error, term()}
  def lock_machine_removal(%Subject{kind: "machine"} = machine),
    do: machine |> removal_networks() |> Overlay.lock_machine_organizations()

  @spec add_membership(Subject.t(), Network.t()) ::
          {:ok, Membership.t()} | {:error, :organization_closed | term()}
  def add_membership(%Subject{kind: "user", id: user_id}, %Network{id: network_id}) do
    AfterCommit.transact(fn ->
      with :ok <- open_for_members(network_id),
           :ok <- Overlay.lock_user_admission(user_id),
           {:ok, added} <- Subjects.add_member(network_id, user_id),
           {:ok, _job} <- Overlay.enqueue_user_grant_reconciliation(user_id) do
        {:ok, added}
      end
    end)
  end

  # Held until commit, so a close cannot pass a join that has read it open.
  defp open_for_members(network_id) do
    query = from(n in Network, where: n.id == ^network_id, select: n.closed_at, lock: "FOR SHARE")

    case Repo.all(query) do
      [%DateTime{}] -> {:error, :organization_closed}
      _open_or_absent -> :ok
    end
  end

  @spec end_membership(Subject.t(), Network.t()) ::
          {:ok, Membership.t()} | {:error, :membership_not_found | term()}
  def end_membership(%Subject{kind: "user", id: user_id} = user, %Network{id: network_id}) do
    AfterCommit.transact(fn ->
      with :ok <- Overlay.lock_user_admission(user_id),
           :ok <- Overlay.lock_user_organizations(user_id, [network_id]),
           {:ok, ended} <- end_row(network_id, user_id, closed_at(network_id)),
           {:ok, _reconciled} <- Overlay.reconcile_locked_user_grants(user),
           {:ok, _job} <- Overlay.enqueue_user_grant_reconciliation(user_id) do
        {:ok, ended}
      end
    end)
  end

  # Read after the person's lock, which a close holds until it commits.
  defp closed_at(network_id),
    do: Repo.one(from(n in Network, where: n.id == ^network_id, select: n.closed_at))

  defp end_row(network_id, user_id, nil) do
    Membership
    |> where([m], m.organization_id == ^network_id and m.user_id == ^user_id)
    |> where([m], is_nil(m.ended_at))
    |> stamp()
  end

  defp end_row(network_id, user_id, %DateTime{} = closed_at) do
    Membership
    |> where([m], m.organization_id == ^network_id and m.user_id == ^user_id)
    |> where([m], m.ended_at == ^closed_at)
    |> stamp()
  end

  defp stamp(query) do
    now = DateTime.utc_now()

    case Repo.update_all(select(query, [m], m), set: [ended_at: now, updated_at: now]) do
      {1, [membership]} -> {:ok, membership}
      {0, []} -> {:error, :membership_not_found}
    end
  end

  defp nodes(machine_id) do
    Repo.all(
      from(n in Node, where: n.machine_id == ^machine_id and n.status != :revoked, order_by: n.id)
    )
  end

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
    Enum.reduce_while(nodes(removed.id), {:ok, removed}, fn node, acc ->
      case Overlay.revoke_node_under_locks(actor, node, "machine removed", seeded) do
        {:ok, _revoked} -> {:cont, acc}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
