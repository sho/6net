defmodule Sixnet.Overlay.PendingRevocationTest do
  @moduledoc """
  A node the head has registered but not yet been granted is still revocable,
  and revoking it neutralises the grant its `GrantWorker` still owes.

  A2 defers a first registration's grant to `Sixnet.Overlay.GrantWorker`, so
  between the register commit and the job running the node is `registered` and
  enrolled but holds **no grant row**. `Sixnet.Overlay.Nodes.granted_in/2`
  alone would make it unrevocable — the very case the register-then-revoke
  matrix exercises — so `Sixnet.Overlay.revoke_node/4` authorizes on the
  **union** of a grant row OR a durable enrollment binding
  (`Sixnet.Overlay.Nodes.revocable_in/2`), and the revoke seeds its lock set
  with the enrollment's org so the queued grant lands `:obsolete` rather than
  stranded.

  These are the deterministic halves; the true grant-vs-revoke races live in
  `Sixnet.Overlay.ProvisioningRevocationConcurrencyTest`.
  """

  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant

  @grant_telemetry [:sixnet, :overlay, :grant]

  setup do
    stub_head!()

    %{scope: overlay_scope_fixture()}
  end

  defp unique, do: System.unique_integer([:positive])

  defp issued(scope) do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:#{unique()}"})

    {:ok, enrollment} =
      Overlay.issue_enrollment(
        scope,
        enrollment,
        "pk-#{unique()}",
        DateTime.add(DateTime.utc_now(), 600, :second)
      )

    enrollment
  end

  defp callback(%Enrollment{} = enrollment) do
    %{
      preauth_key_id: enrollment.preauth_key_id,
      node_key: "nodekey:#{unique()}",
      machine_key: "mkey:#{unique()}",
      head_node_id: "hn-#{unique()}"
    }
  end

  # A registered-but-ungranted node: the head's callback ran, the grant is queued
  # on `:overlay` and NOT drained. Returns the enrollment and the node.
  defp registered_pending(scope) do
    enrollment = issued(scope)
    assert {:ok, %{node_id: node_id, world: nil}} = EnrollmentFlow.register(callback(enrollment))

    node = Repo.get!(Node, node_id)
    assert node.status == :active
    refute grant_of(node, scope), "the grant must still be deferred, not drained"

    {Repo.get!(Enrollment, enrollment.id), node}
  end

  defp grant_of(%Node{id: node_id}, scope),
    do: Repo.get_by(NodeGrant, node_id: node_id, organization_id: scope.network_id)

  defp slots(scope),
    do: Repo.all(from(slot in Slot, where: slot.organization_id == ^scope.network_id))

  # Drains `:overlay` and returns the `GrantWorker` outcome its telemetry names,
  # so `:obsolete` (a revoked/gone node) can be asserted directly rather than
  # inferred from the absence of a grant.
  defp drain_capturing_outcome do
    ref = make_ref()
    test = self()

    :telemetry.attach(
      "grant-outcome-#{inspect(ref)}",
      @grant_telemetry,
      fn _event, _measure, %{outcome: outcome}, _cfg -> send(test, {ref, outcome}) end,
      nil
    )

    Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)
    :telemetry.detach("grant-outcome-#{inspect(ref)}")

    receive do
      {^ref, outcome} -> outcome
    after
      0 -> :no_grant_job_ran
    end
  end

  test "a pending node is revoked before provisioning, and the grant job goes obsolete", ctx do
    {_enrollment, node} = registered_pending(ctx.scope)

    # No grant row, so `granted_in/2` would refuse — the union authorizes on the
    # durable enrollment binding instead.
    assert {:ok, revoked} =
             Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "cancelled before join")

    assert revoked.status == :revoked

    # The queued GrantWorker now finds a revoked node: `:obsolete`, mapped to
    # `:ok`, spending no slot — the node ends revoked and ungranted.
    assert drain_capturing_outcome() == :obsolete
    refute grant_of(node, ctx.scope)
    assert Repo.get!(Node, node.id).status == :revoked
  end

  test "a node compromised in the pending window is still revocable, job obsolete", ctx do
    {enrollment, node} = registered_pending(ctx.scope)

    # A compromise in the pending window terminalizes the enrollment WITHOUT
    # revoking the node or cancelling its grant job (enrollment_flow.ex:947). The
    # binding is kept in the terminal state, so the node stays revocable.
    {:ok, compromised} =
      Overlay.compromise_enrollment(ctx.scope, enrollment, "someone else presented the key")

    assert compromised.state == :compromised

    assert {:ok, revoked} =
             Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "seized")

    assert revoked.status == :revoked

    assert drain_capturing_outcome() == :obsolete
    refute grant_of(node, ctx.scope)
  end

  test "a granted node with no enrollment stays revocable in a second org", ctx do
    # A laptop granted into a second org through `grant_address/3`, with NO
    # enrollment there: the `granted_in/2` half of the union must keep it
    # revocable by that tenant — the enrollment binding supplements, never
    # replaces, the grant row.
    elsewhere = bound_to(ctx.scope, Sixnet.AccountsFixtures.organization_fixture())

    {node, here} = machine_node_fixture(ctx.scope)
    {:ok, there} = Overlay.grant_address(elsewhere, node, network_of(elsewhere))

    assert Repo.get_by(NodeGrant, node_id: node.id, organization_id: elsewhere.network_id)

    assert {:ok, revoked} =
             Overlay.revoke_node(elsewhere, node, network_of(elsewhere), "the laptop was lost")

    assert revoked.status == :revoked

    # Terminal everywhere: both grants go inactive, revoked through the second
    # org's door.
    assert Repo.get!(NodeGrant, here.id).status == :inactive
    assert Repo.get!(NodeGrant, there.id).status == :inactive
  end

  test "grant-then-revoke (order i): the fresh grant is cascaded, none strands active", ctx do
    {_enrollment, node} = registered_pending(ctx.scope)

    # `ensure/4` commits the grant first (as a GrantWorker would).
    assert {:ok, %NodeGrant{status: :active} = grant} =
             Grants.ensure(ctx.scope, node, network_of(ctx.scope))

    # The revoke that follows re-reads the grants under `node_events`, finds this
    # one in its seeded org set, and cascades it — no active grant on the revoked
    # node, and the slot it spent stays (slots never recycle) but is not orphaned.
    assert {:ok, %Node{status: :revoked}} =
             Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "seized")

    assert Repo.get!(NodeGrant, grant.id).status == :inactive
    assert grant_of(node, ctx.scope).status == :inactive
    assert length(slots(ctx.scope)) == 1
  end

  test "revoke-then-grant (order ii): ensure/4 is obsolete, no grant, no slot", ctx do
    {_enrollment, node} = registered_pending(ctx.scope)

    assert {:ok, %Node{status: :revoked}} =
             Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "seized")

    # The grant now finds a revoked node under `node_events`: `:obsolete`, no
    # append, no slot spent after the revocation.
    assert Grants.ensure(ctx.scope, node, network_of(ctx.scope)) == {:error, :obsolete}

    refute grant_of(node, ctx.scope)
    assert slots(ctx.scope) == []
  end

  test "a node with neither a grant nor an enrollment there is not revocable", ctx do
    # The enrollment binding is in the scope's own org, not the stranger's — so
    # the stranger, who neither granted nor enrolled it, cannot revoke it.
    {_enrollment, node} = registered_pending(ctx.scope)

    stranger = bound_to(ctx.scope, Sixnet.AccountsFixtures.organization_fixture())

    assert Overlay.revoke_node(stranger, node, network_of(stranger), "not mine") ==
             {:error, :node_not_in_organization}

    assert Repo.get!(Node, node.id).status == :active
  end
end
