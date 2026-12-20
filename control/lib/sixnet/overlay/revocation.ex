defmodule Sixnet.Overlay.Revocation do
  @moduledoc """
  Ends a case runtime's overlay life — its node, its runtime tokens and every
  reach grant it holds — together, in one transaction, inside the two-second
  SLA master §4 sets.

  Design §10: *"Revocation at runtime end kills node and token together."* It
  composes the aggregate writers rather than reaching past them:

    * `Sixnet.Overlay.Grants.withdraw_for_runtime_end/2` withdraws the
      runtime's own `org_egress_selection` exit paths and stamps them with the
      "case runtime ended" reason, so an operator reading the row can tell a
      finished case from a seized node;
    * `Sixnet.Overlay.Nodes.release/5` ends the runtime's claim on the node.
      No other tenant has a runtime's node, so that is its revocation:
      `node_events.revoked`, whose
      projection revokes every runtime token the node holds, deactivates every
      grant it holds (which withdraws the node's `platform_default` edges to the
      gateway), and enqueues the render that reconverges the head.

  Withdrawal runs first so the exit paths carry the runtime-ended reason rather
  than the grant-deactivation one `Nodes.revoke/3` would stamp — and so it reads
  the still-active node while it can.

  ## What it does NOT do: finalize the run

  `completed_at` on the `agent_runs` row is the run's own host's to write —
  the single finalize. This revocation touches only the overlay's own rows.

  ## The head is told outside the transaction

  `Nodes.revoke/3` atomically records the removal and enqueues
  `Sixnet.Overlay.HeadRemovalWorker`. That worker performs the DELETE after
  commit, including for older heads that cannot read removal events. HTTP
  failures retry without holding up the owner request or its socket disconnect.
  No database transaction is held across the worker's network call.

  ## Idempotent

  A runtime with no live node — never joined, or already revoked — is
  `{:ok, :already_revoked}`. Revoking twice is a no-op, not an error: the
  queued retry and the immediate attempt can both reach the same runtime.
  """

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.Nodes
  alias Sixnet.AfterCommit
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  # The reason stamped on the node revocation. Distinct from a grant
  # deactivation's reason for the same reason `Sixnet.Overlay.Grants` keeps
  # `@runtime_ended_reason` separate: the row an operator reads should say the
  # case finished, not that its node was seized.
  @reason "the case runtime ended"

  @doc """
  Revokes a case runtime's overlay artifacts — node, tokens and reach grants —
  in one transaction, then tells the head out of band. See the moduledoc.

  Uses the platform's own `:overlay_egress` system principal as the actor, the
  same one `Sixnet.Overlay.Grants.derive_for_runtime_start/3` earns the exit
  with, so a runtime's exit is opened and closed under one identity.
  """
  @spec revoke_runtime(Subject.t()) :: {:ok, map()} | {:ok, :already_revoked} | {:error, term()}
  def revoke_runtime(%Subject{kind: "runtime"} = run) do
    actor = Actor.system(:overlay_egress)
    attempts = if Repo.in_transaction?(), do: 1, else: 3
    revoke_runtime_attempt(actor, run, attempts)
  end

  defp revoke_runtime_attempt(actor, run, attempts) do
    case AfterCommit.transact(fn -> revoke_in_transaction(actor, run) end) do
      {:ok, :already_revoked} ->
        {:ok, :already_revoked}

      {:ok, result} ->
        {:ok, result}

      {:error, {:revocation_orgs_changed, _node_id}} when attempts > 1 ->
        revoke_runtime_attempt(actor, run, attempts - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp revoke_in_transaction(actor, %Subject{kind: "runtime"} = run) do
    case active_node(run) do
      nil ->
        {:ok, :already_revoked}

      %Node{} = node ->
        # The org locks in the context's canonical order up front, so
        # withdrawing the runtime's reach grants (which takes `reach_grant_events`)
        # before `Nodes.revoke/3` reaches `node_grant_events` does not invert the
        # lock order (`Sixnet.Overlay` moduledoc). The set is the SAME seed
        # `Nodes.revoke/3` locks — the node's grants plus its durable enrollment
        # binding (`Sixnet.Overlay.Nodes.revocation_org_ids/1`) — so this
        # runtime revocation serializes against a concurrent revoke identically,
        # and `Nodes.revoke/3` finds every one of these locks re-entrant. For a
        # case node that is the runtime's own org; taking the seed rather than
        # `[run.organization_id]` keeps it correct for any node this ever revokes.
        seeded = MapSet.new(Nodes.revocation_org_ids(node.id))

        with :ok <- Grants.lock_organizations(MapSet.to_list(seeded)),
             {:ok, _withdrawn} <- Grants.withdraw_for_runtime_end(actor, run),
             {:ok, revoked} <- Nodes.release(actor, node, run.tenant_id, @reason, seeded) do
          {:ok, %{node: revoked, runtime: run}}
        end
    end
  end

  # The runtime's live node, if it still has one. A node revoked earlier folds
  # to `:revoked` and is excluded, which is what makes a second revocation a
  # `{:ok, :already_revoked}` rather than a doomed append onto a revoked stream.
  defp active_node(%Subject{kind: "runtime", id: run_id}),
    do: :case_runtime_id |> NodeClaims.active_nodes(run_id) |> List.first()
end
