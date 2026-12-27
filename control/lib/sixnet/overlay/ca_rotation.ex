defmodule Sixnet.Overlay.CARotation do
  @moduledoc """
  Replacing the internal CA's root without re-enrolling the fleet: what an
  operator runs, in the order they run it.

  `Sixnet.Overlay.CA` knows roots — which one signs, which ones nodes are
  told to trust, and the moves between those. This knows the fleet: who is
  owed a render when what nodes are told to trust changes, and which nodes
  verify the gateway against a given root. `Sixnet.Release` is the front
  door (`ca_status/0`, `ca_stage/0`, `ca_activate/2`, `ca_reverse/2`,
  `ca_retire/1`, `ca_rerender/0`), and `README.md` has the procedure.

  ## Why the order is stage, wait, activate, retire

  A node verifies the gateway against the roots its client has in hand, and
  the only way it is given new ones is in a config document, through the
  gateway. So:

    1. `stage/0` adds a second root to every node's document while the gateway
       goes on presenting a certificate under the first. Every node that polls
       picks the second root up over a connection it can still verify.
    2. `activate/2` moves issuance to it, once the nodes hold it. A gateway is
       given a certificate under it the next time it asks: when it starts,
       when its certificate is two thirds through its life, and when it is
       given an address its certificate does not name. A node holding both
       roots accepts either.
    3. `retire/1` takes the first root out of every node's document and erases
       its key, once the gateway has been given a certificate under the second.

  A node that was away from before step 1 until after the gateway changed
  certificate holds only the first root. It cannot verify the gateway, so it
  cannot be given the document that would fix that, and it has to join again.
  That is what `activate/2` refuses to do to a node without being told to.

  ## Holding a root is what the node's client says it verifies with

  A document that has been rendered is not a document a node has, and a
  document a node has is not a pool its client is using: a client can take a
  document, write the roots down, and go on verifying with the pool it
  started with. So a node holds a root only when its own poll says so — the
  fingerprints of the certificates in the pool that poll was made with
  (`Sixnet.Overlay.TrustReport`).

  A node whose client says nothing does not hold it. That is every client
  from before clients said this, and it stays so until the client is replaced
  with one that does: for those, `activate/2` needs `force: true`.

  The gateway's own node is not asked. It reaches this service beside the
  overlay and verifies nothing against these roots.

  **This rests on clients telling the truth.** Nothing here can check what a
  client verifies with.

  ## The question is asked while nothing can change the answer

  `Sixnet.Overlay.CA.activate/3` takes both of the CA's locks before it
  reads anything, finds the root the operator named, and runs the question
  here between finding it and moving to it. A second move, or the root being
  abandoned, cannot fall between. Neither can a node: whatever makes one holds
  the fleet lock shared, so it has either committed and is counted, or waits
  until issuance has moved.

  One thing is outside what a lock can hold. Join material carries the roots
  as they were when it was made, and a node verifies the gateway with it when
  it redeems it, up to `Sixnet.Overlay.EnrollmentFlow.preauth_ttl_seconds/0`
  later. It cannot be made at redemption: it is what redemption is verified
  with. So `activate/2` refuses a root staged less than that long ago, with
  five minutes over, unless forced.

  ## Every render is owed in the transaction that changes the roots

  Nothing in an overlay ledger moves when a root is staged or retired, so
  `Sixnet.Overlay.ReconcileWorker` would never find a node's document behind.
  `stage/0` and `retire/1` queue a render of every active node in the same
  transaction as the change, before the change, so the jobs commit with it or
  not at all, and `overlay:ca` stays a lock under which nothing else is taken
  (`Sixnet.Overlay.CA`, "The locks").

  **And once more after it commits.** A render already waiting for a node
  takes the place of the one queued here — that is what the queue's unique key
  is for — and it may start before this transaction commits, read the roots as
  they were, and finish. For a fact in a ledger the reconciler would notice;
  for this, nothing would. Queued again after the commit, the node either has a
  job that has not started, which will read the new roots, or is given one.
  What that leaves is a crash between the commit and the second pass, and a
  render discarded after five failures: `status/0` shows either as a node
  whose newest document does not match the roots, and `rerender/0` queues it
  again.
  """

  import Ecto.Query

  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.TrustReport
  alias Sixnet.Repo

  # Clocks, and the moment between material being read and being handed over.
  @join_material_margin_seconds 300

  @typedoc """
  A node that does not hold a root, and why.

    * `:no_document` — nothing has been rendered for it. `render` is how its
      last render ended: `:ungranted`, `:awaiting_gateway`, or `nil` for a node
      no render has reached.
    * `:not_rendered` — its newest document does not carry the root. A render
      is queued, or its renders end without writing (`render` says how:
      `:closed` and `:awaiting_gateway` keep the document a node had).
    * `:not_reported` — its last poll did not say what it trusts, or it has
      not polled. `version` is the client it last said it runs.
    * `:not_installed` — it says it trusts `reported`, and the root is not
      among them; `rendered_revision` carries it.
  """
  @type behind :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          reason: :no_document | :not_rendered | :not_reported | :not_installed,
          render: atom() | nil,
          reported: [String.t()] | nil,
          rendered_revision: non_neg_integer() | nil,
          version: String.t() | nil,
          last_seen_at: DateTime.t() | nil
        }

  @typedoc """
  A node that still trusts a retired root, or is still told to.

  `:reports_it` — its last poll named the root. `:rendered_with_it` — its
  newest document carries it, so its render was lost.
  """
  @type trusting :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          reason: :reports_it | :rendered_with_it,
          last_seen_at: DateTime.t() | nil
        }

  @doc """
  The roots; for each live one the nodes that do not hold it; and for each
  retired one the nodes that still trust it or are still told to.

  Writes nothing. `nodes` is how many active nodes verify the gateway, which
  is all of them but the gateway's own. `live` is in the order nodes are given
  the certificates.
  """
  @spec status() :: %{
          roots: [CA.root()],
          nodes: non_neg_integer(),
          live: [%{root: CA.root(), behind: [behind()]}],
          retired: [%{root: CA.root(), trusted_by: [trusting()]}]
        }
  def status do
    roots = CA.roots()

    %{
      roots: roots,
      nodes: Repo.aggregate(fleet(), :count),
      live: for(root <- roots, root.state != :retired, do: %{root: root, behind: behind(root)}),
      retired:
        for(root <- roots, root.state == :retired, do: %{root: root, trusted_by: trusting(root)})
    }
  end

  @doc """
  Mints a second root and queues a render of every active node, so that each
  is told to trust it beside the one that issues.

  `{:error, :rotation_in_progress}` when two roots are already live.
  """
  @spec stage() ::
          {:ok, %{root: CA.root(), queued: non_neg_integer()}}
          | {:error, :rotation_in_progress | term()}
  def stage do
    Repo.transact(fn ->
      queued = enqueue_fleet()

      with {:ok, root} <- CA.stage(), do: {:ok, %{root: root, queued: queued}}
    end)
    |> requeued()
  end

  @doc """
  Moves issuance to the staged root whose certificate has `fingerprint`, if
  every node holds it and it was staged long enough ago.

  `{:error, {:not_converged, behind}}` names the nodes that do not hold it,
  and `{:error, {:staged_recently, until}}` says when join material made
  before it was staged stops being redeemable. `force: true` moves issuance
  past both, and the answer carries them: `stranded` is the nodes, each of
  which has to join again unless its client takes the root on before the
  gateway changes certificate, and `unredeemed_until` is that time, or `nil`.

  `opts` is `[]` or `[force: true]`. Anything else, `force: false` and
  `force: "true"` included, is `{:error, {:invalid_options, opts}}`: an
  option that did not say what was meant must not be read as either answer.

  The other refusals are `Sixnet.Overlay.CA.activate/3`'s. A root that has
  issued before is `{:error, {:root_is, :superseded}}` here: moving back to it
  is `reverse/2`.

  The gateway is not told. See the moduledoc for when it asks.
  """
  @spec activate(String.t(), keyword()) ::
          {:ok,
           %{
             issuing: CA.root(),
             superseded: CA.root(),
             stranded: [behind()],
             unredeemed_until: DateTime.t() | nil
           }}
          | {:error,
             {:not_converged, [behind()]}
             | {:staged_recently, DateTime.t()}
             | {:invalid_options, term()}
             | :unknown_root
             | {:root_is, atom()}
             | :expired}
  def activate(fingerprint, opts \\ []), do: move(fingerprint, :staged, opts)

  @doc """
  Moves issuance back to the superseded root whose certificate has
  `fingerprint`: the way out of a move that has gone wrong, for as long as
  neither root has been retired.

  It asks what `activate/2` asks, of the root it moves back to, and takes the
  same `opts`. A node that joined since issuance moved was handed both roots,
  so the answer is usually yes.
  """
  @spec reverse(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def reverse(fingerprint, opts \\ []), do: move(fingerprint, :superseded, opts)

  defp move(fingerprint, from, opts) do
    with {:ok, force} <- force(opts),
         {:ok, moved} <- CA.activate(fingerprint, from, &gate(&1, force)) do
      {gate, moved} = Map.pop!(moved, :gate)

      {:ok, Map.merge(moved, gate)}
    end
  end

  defp force([]), do: {:ok, false}
  defp force(force: true), do: {:ok, true}
  defp force(other), do: {:error, {:invalid_options, other}}

  # Runs inside `CA.activate/3`, under both locks.
  defp gate(root, force) do
    behind = behind(root)
    until = redeemable_until(root)

    cond do
      force -> {:ok, %{stranded: behind, unredeemed_until: until}}
      behind != [] -> {:error, {:not_converged, behind}}
      until -> {:error, {:staged_recently, until}}
      true -> {:ok, %{stranded: [], unredeemed_until: nil}}
    end
  end

  # When join material made before `root` existed stops being redeemable, if
  # that is still to come.
  defp redeemable_until(%{inserted_at: staged_at}) do
    until =
      DateTime.add(
        staged_at,
        EnrollmentFlow.preauth_ttl_seconds() + @join_material_margin_seconds,
        :second
      )

    if DateTime.before?(DateTime.utc_now(), until), do: until
  end

  @doc """
  Retires the live root whose certificate has `fingerprint`, erases its key,
  and queues a render of every active node so that each stops being told to
  trust it.

  See `Sixnet.Overlay.CA.retire/1` for the refusals. A retirement is not
  finished when this answers: `status/0` lists the nodes that still trust the
  root or are still told to, and it is finished when there are none.
  """
  @spec retire(String.t()) ::
          {:ok, %{root: CA.root(), queued: non_neg_integer()}}
          | {:error, :unknown_root | {:root_is, atom()} | :gateway_not_reissued}
  def retire(fingerprint) do
    Repo.transact(fn ->
      queued = enqueue_fleet()

      with {:ok, root} <- CA.retire(fingerprint), do: {:ok, %{root: root, queued: queued}}
    end)
    |> requeued()
  end

  @doc """
  Queues a render of every active node. A node whose document would not
  change gets no new revision, so this is safe to run again.
  """
  @spec rerender() :: {:ok, %{queued: non_neg_integer()}}
  def rerender, do: {:ok, %{queued: enqueue_fleet()}}

  # See "And once more after it commits".
  defp requeued({:ok, _changed} = changed) do
    enqueue_fleet()
    changed
  end

  defp requeued(refused), do: refused

  defp enqueue_fleet do
    {:ok, jobs} =
      from(node in Node, where: node.status == :active, order_by: node.id, select: node.id)
      |> Repo.all()
      |> RenderWorker.enqueue()

    length(jobs)
  end

  # The nodes that verify the gateway: every active node but the gateway's
  # own. A gateway is a node whose `gateway` listener the platform approved,
  # which is not something a tenant can say of its own node.
  defp fleet do
    gateway =
      from(service in NodeService,
        where:
          service.node_id == parent_as(:node).id and service.kind == :gateway and
            service.status == :approved
      )

    from(node in Node, as: :node, where: node.status == :active and not exists(gateway))
  end

  # Each node of the fleet with what it was last rendered and what it last
  # said, as far as `root` goes. A bundle is certificates one after another,
  # so a document carrying a root is one containing its PEM.
  defp standing(%{certificate_pem: certificate_pem, fingerprint: fingerprint}) do
    newest =
      from(revision in NodeConfigRevision,
        where: revision.node_id == parent_as(:node).id,
        order_by: [desc: revision.revision],
        limit: 1,
        select: %{
          revision: revision.revision,
          ca_pem: fragment("?->'gateway'->>'ca_pem'", revision.rendered)
        }
      )

    from(node in fleet(),
      left_lateral_join: newest in subquery(newest),
      on: true,
      left_join: report in TrustReport,
      on: report.node_id == node.id,
      left_join: presence in NodePresence,
      on: presence.node_id == node.id,
      left_join: mark in RenderMark,
      on: mark.node_id == node.id,
      order_by: node.id,
      select: %{
        node_id: node.id,
        name: node.name,
        rendered_revision: newest.revision,
        rendered:
          fragment(
            "coalesce(strpos(?, ?) > 0, false)",
            newest.ca_pem,
            type(^certificate_pem, :string)
          ),
        reported: report.roots,
        held: fragment("coalesce(? = ANY(?), false)", type(^fingerprint, :string), report.roots),
        version: presence.version,
        last_seen_at: presence.last_seen_at,
        render: mark.outcome
      }
    )
    |> Repo.all()
  end

  defp behind(root) do
    for node <- standing(root), not node.held do
      node
      |> Map.drop([:held, :rendered])
      |> Map.put(:reason, reason(node))
    end
  end

  defp reason(%{rendered_revision: nil}), do: :no_document
  defp reason(%{rendered: false}), do: :not_rendered
  defp reason(%{reported: nil}), do: :not_reported
  defp reason(_node), do: :not_installed

  defp trusting(root) do
    for node <- standing(root), node.held or node.rendered do
      %{
        node_id: node.node_id,
        name: node.name,
        reason: if(node.held, do: :reports_it, else: :rendered_with_it),
        last_seen_at: node.last_seen_at
      }
    end
  end
end
