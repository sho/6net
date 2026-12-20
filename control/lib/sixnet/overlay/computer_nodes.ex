defmodule Sixnet.Overlay.ComputerNodes do
  @moduledoc """
  Whether a node is a computer's own, and on which runner (T-642 J5): one
  answer, shared by the DERP lease, the node's World and head's register check.

  ## The predicate, over an enrollment

  `computer/1` answers `{:computer, runner_id}` only when all four hold, and
  `:none` otherwise:

  1. the enrollment carries `computer_id`, so a computer's join trade minted
     it (`Sixnet.Overlay.EnrollmentFlow.begin_for_computer/3`, the one door
     that writes it). One a manager minted for the same machine carries none;
  2. its machine was made for that computer (the machine subject's
     `computer_id`);
  3. the computer is live (its subject is not removed);
  4. it is placed on a configured runner (the computer subject's `runner`,
     `Sixnet.Overlay.ComputerRunners`).

  It reads no enrollment state: head's register callback asks it of an
  `issued` enrollment. `of/1` asks it of the one enrollment of a node's that
  carries the mark: a computer's node is never attached to a second tenant,
  nor a computer's enrollment to another node
  (`Sixnet.Overlay.EnrollmentFlow.attach/2`). It asks only while that is `registered` or
  `exchanged` and the node is active. Revoking the node is what ends it: a
  bound enrollment has no later state.

  ## A dead computer's machine (check 3)

  `ended?/1` goes by the machine, not the mark: no node of a machine made for
  a computer that is not live gets a lease, whoever enrolled it. Retirement
  revokes the nodes first, so this is the backstop for one it missed.

  ## The World follows the lease

  The lease asks the predicate live. A World holds the answer of its last
  render, and a computer's status, a runner's report and the runner list all
  move it without an overlay fact. `mismatched_node_ids/1` finds those Worlds
  by comparing, and `Sixnet.Overlay.ReconcileWorker` renders them, so a
  World's `computer` is at most one pass and one render behind the lease.

  This module is the one reader of computer subjects. It only reads.
  """

  import Ecto.Query

  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Repo

  require Logger

  @bound [:registered, :exchanged]

  @type answer :: {:computer, String.t()} | :none

  @doc "The predicate over one enrollment. See the moduledoc."
  @spec computer(Enrollment.t()) :: answer()
  def computer(%Enrollment{computer_id: computer_id, machine_id: machine_id})
      when is_binary(computer_id) and is_binary(machine_id) do
    with %Subject{kind: "machine", computer_id: ^computer_id} <- Repo.get(Subject, machine_id),
         %Subject{kind: "computer", removed_at: nil, runner: runner} <-
           Repo.get(Subject, computer_id) do
      placed(computer_id, runner)
    else
      _other -> :none
    end
  end

  def computer(%Enrollment{}), do: :none

  @doc "An active node's answer: its enrollment's, while that enrollment is bound."
  @spec of(Node.t()) :: answer()
  def of(%Node{id: node_id, machine_id: machine_id, status: :active})
      when is_binary(machine_id) do
    marked =
      from(enrollment in Enrollment,
        where: enrollment.node_id == ^node_id and not is_nil(enrollment.computer_id),
        order_by: [asc: enrollment.inserted_at, asc: enrollment.id],
        limit: 1
      )

    case Repo.one(marked) do
      %Enrollment{} = enrollment -> bound(enrollment)
      nil -> :none
    end
  end

  def of(%Node{}), do: :none

  @doc "Whether the node's machine was made for a computer that is not live."
  @spec ended?(Node.t()) :: boolean()
  def ended?(%Node{machine_id: machine_id}) when is_binary(machine_id) do
    case Repo.get(Subject, machine_id) do
      %Subject{kind: "machine", computer_id: computer_id} when is_binary(computer_id) ->
        not live?(computer_id)

      _not_a_computers ->
        false
    end
  end

  def ended?(%Node{}), do: false

  @doc """
  The active nodes whose latest World disagrees with `of/1`, oldest node id
  first, at most `limit` of them. A node with no World yet has nothing to
  disagree with. Every marked enrollment is compared, whatever its state: one
  that left `registered` is the one whose World is now wrong.
  """
  @spec mismatched_node_ids(pos_integer()) :: [Ecto.UUID.t()]
  def mismatched_node_ids(limit) do
    latest =
      from(world in WorldRevision,
        where: world.node_id == parent_as(:node).id,
        order_by: [desc: world.revision],
        limit: 1,
        select: %{computer: world.rendered["computer"]}
      )

    from(enrollment in Enrollment,
      join: node in Node,
      as: :node,
      on: node.id == enrollment.node_id and node.status == :active,
      inner_lateral_join: world in subquery(latest),
      on: true,
      where: not is_nil(enrollment.computer_id),
      order_by: node.id,
      select: {enrollment, node.id, world.computer}
    )
    |> Repo.all()
    |> Enum.filter(fn {enrollment, _node_id, written} ->
      computers? = bound(enrollment) != :none
      computers? != (written == true)
    end)
    |> Enum.take(limit)
    |> Enum.map(fn {_enrollment, node_id, _written} -> node_id end)
  end

  defp bound(%Enrollment{state: state} = enrollment) when state in @bound,
    do: computer(enrollment)

  defp bound(%Enrollment{}), do: :none

  defp live?(computer_id) do
    match?(%Subject{kind: "computer", removed_at: nil}, Repo.get(Subject, computer_id))
  end

  defp placed(_computer_id, nil), do: :none

  # A runner this deployment does not know is a configuration fault, not the
  # guest's: the node is no more than its machine's. A warning and not an
  # error, because the reconcile pass asks this every minute.
  defp placed(computer_id, runner) do
    if ComputerRunners.configured?(runner) do
      {:computer, runner}
    else
      Logger.warning(
        "Computer placed on an unconfigured runner - computer_id: #{computer_id}, runner: #{runner}"
      )

      :none
    end
  end
end
