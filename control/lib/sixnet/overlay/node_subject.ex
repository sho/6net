defmodule Sixnet.Overlay.NodeSubject do
  @moduledoc """
  Does the machine, user or case runtime named here belong to the scope's
  organization?

  Every overlay aggregate is created for exactly one subject, and the id
  arrives as a parameter. An enrollment leads to a grant and a grant belongs
  to one tenant, so a scope in org A must not be able to put org B's machine
  on org A's overlay by naming its id — and a node, though it carries no
  `organization_id` of its own, is enrolled by a scope that has one.

  Each kind answers tenancy its own way:

    * **machine** — `machines.organization_id`, the column itself.
    * **user** — a live membership, through `Sixnet.Accounts.Memberships`,
      the one door. A soft-deleted membership is not a member: someone who
      left and rejoined has a dead row sitting beside the live one.
    * **case runtime** — an `agent_runs` row, whose `organization_id` is on the
      row rather than reached through its case. That is deliberate and
      `Sixnet.Transcripts.AgentRun`'s moduledoc says why: a looper run has
      no case, and the transcript's change hints need an org without a join.

  `Sixnet.Overlay.Enrollments.mint/2` and `Sixnet.Overlay.Nodes.enroll/2`
  both ask before they append, so a refusal costs no aggregate. It is one
  helper rather than two checks because the two writers must not be able to
  drift apart.

  Deliberately **not** exported from `Sixnet.Overlay`: this is the context's
  own check, not a question the rest of the app asks.
  """

  import Ecto.Query

  alias Sixnet.Subjects.Subject
  alias Sixnet.Subjects
  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo

  @subject_keys [:machine_id, :user_id, :case_runtime_id]

  @doc "Locks machine admission before reading persisted liveness, inside the caller's transaction."
  def lock(%Actor{network_id: org_id}, %{machine_id: id})
      when not is_nil(id),
      do: lock_machine_organizations([org_id])

  def lock(%Actor{}, %{user_id: id}) when not is_nil(id), do: UserGrants.lock(id)

  def lock(%Actor{}, _attrs), do: :ok

  @doc """
  Locks the complete organization set before machine deletion or admission takes subject locks.

  `beside` are organizations whose enrollments the caller neither reads nor
  writes, but whose places it may end. Their grants' ledgers are locked in the
  one sorted pass with the rest.
  """
  def lock_machine_organizations(org_ids, beside \\ []) do
    result =
      org_ids
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.reduce_while(:ok, fn org_id, :ok ->
        case Ledger.lock_organization_now(EnrollmentEvent.ledger_spec(), org_id, Repo) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with :ok <- result do
      Grants.lock_organizations(org_ids ++ beside)
    end
  end

  @doc """
  `:ok` when every subject `attrs` names belongs to the scope's organization.

  A subject key that is absent or `nil` is not this function's business: "an
  enrollment is for exactly one machine, user or case runtime" is a CHECK
  constraint, and answering it twice in two places is how the two answers
  start to differ.
  """
  @spec in_organization(Actor.t(), map()) :: :ok | {:error, :subject_not_in_organization}
  def in_organization(%Actor{network_id: org_id}, attrs) do
    attrs
    |> Map.take(@subject_keys)
    |> Enum.reject(fn {_key, id} -> is_nil(id) end)
    |> Enum.all?(fn {key, id} -> in_organization?(key, id, org_id) end)
    |> case do
      true -> :ok
      false -> {:error, :subject_not_in_organization}
    end
  end

  defp in_organization?(:machine_id, machine_id, org_id) do
    Repo.exists?(
      from(machine in Subject,
        where:
          machine.id == ^machine_id and machine.organization_id == ^org_id and
            is_nil(machine.removed_at)
      )
    )
  end

  defp in_organization?(:user_id, user_id, org_id),
    do: not is_nil(Subjects.live_membership(org_id, user_id))

  defp in_organization?(:case_runtime_id, run_id, org_id) do
    Repo.exists?(
      from(run in Subject,
        where: run.id == ^run_id and run.organization_id == ^org_id and is_nil(run.removed_at)
      )
    )
  end
end
