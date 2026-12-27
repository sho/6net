defmodule Sixnet.Overlay.CARotation do
  @moduledoc """
  Replacing the internal CA's root without re-enrolling the fleet: what an
  operator runs, in the order they run it.

  `Sixnet.Overlay.CA` knows roots — which one signs, which ones nodes are
  told to trust, and the three moves between those. This knows the fleet: who
  is owed a render when what nodes are told to trust changes, and which nodes
  hold a document that carries a given root. `Sixnet.Release` is the front
  door (`ca_status/0`, `ca_stage/0`, `ca_activate/1`, `ca_retire/0`,
  `ca_rerender/0`), and `README.md` has the procedure.

  ## Why the order is stage, wait, activate, retire

  A node verifies the gateway against the roots in the config document it last
  applied, and the only way it is given a document is through the gateway. So:

    1. `stage/0` adds a second root to every node's document while the gateway
       goes on presenting a certificate under the first. Every node that polls
       picks the second root up over a connection it can still verify.
    2. `activate/1` moves issuance to it, once the nodes hold it. The gateway is
       given a certificate under it the next time it asks, which is at its next
       restart or renewal. A node holding both roots accepts either.
    3. `retire/0` takes the first root out of every node's document and erases
       its key, once the gateway has been given a certificate under the second.

  A node that was away from before step 1 until after the gateway changed
  certificate holds only the first root. It cannot verify the gateway, so it
  cannot be given the document that would fix that, and it has to join again.
  That is what `activate/1` refuses to do to a node without being told to.

  ## Holding a root is the node's word, not the renderer's

  A document that has been rendered is not a document a node has. Whether a
  node holds a root is read off the document at the revision the node itself
  last named when it polled (`Sixnet.Overlay.ConfigCursor`): if that
  document's `gateway.ca_pem` contains the root's certificate, the node has
  applied it.

  A node that has not polled since this was installed has said nothing, and is
  counted as not holding the root. So is a node naming a revision that has
  been pruned. Both are on the cautious side, and both end at the node's next
  poll.

  ## Every render is owed in the transaction that changes the roots

  Nothing in an overlay ledger moves when a root is staged or retired, so
  `Sixnet.Overlay.ReconcileWorker` would never find a node's document behind.
  `stage/0` and `retire/0` queue a render of every active node in the same
  transaction as the change, before the change, so the jobs commit with it or
  not at all, and `overlay:ca` stays a lock under which nothing else is taken
  (`Sixnet.Overlay.CA`, "The lock").

  **And once more after it commits.** A render already waiting for a node
  takes the place of the one queued here — that is what the queue's unique key
  is for — and it may start before this transaction commits, read the roots as
  they were, and finish. For a fact in a ledger the reconciler would notice;
  for this, nothing would. Queued again after the commit, the node either has a
  job that has not started, which will read the new roots, or is given one.
  What that leaves is a crash between the commit and the second pass, and a
  render discarded after five failures: `status/0` shows either as a node
  whose newest document does not carry the root, and `rerender/0` queues it
  again.
  """

  import Ecto.Query

  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.ConfigCursor
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  @typedoc """
  A node that does not hold a root, and why.

    * `:no_document` — nothing has been rendered for it. `render` is how its
      last render ended: `:ungranted`, `:awaiting_gateway`, or `nil` for a node
      no render has reached.
    * `:not_rendered` — its newest document does not carry the root. A render
      is queued, or its renders end without writing (`render` says how:
      `:closed` and `:awaiting_gateway` keep the document a node had).
    * `:not_heard` — it has not named a revision since this was installed.
    * `:not_fetched` — it holds `held_revision`, which does not carry the
      root; `rendered_revision` does.
  """
  @type behind :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          reason: :no_document | :not_rendered | :not_heard | :not_fetched,
          render: atom() | nil,
          held_revision: non_neg_integer() | nil,
          rendered_revision: non_neg_integer() | nil,
          last_seen_at: DateTime.t() | nil
        }

  @doc """
  The roots, and for each live one the active nodes that do not hold it.

  Writes nothing. `live` is in the order nodes are given the certificates.
  """
  @spec status() :: %{
          roots: [CA.root()],
          active_nodes: non_neg_integer(),
          live: [%{root: CA.root(), behind: [behind()]}]
        }
  def status do
    roots = CA.roots()

    %{
      roots: roots,
      active_nodes: Repo.aggregate(from(node in Node, where: node.status == :active), :count),
      live: for(root <- roots, root.state != :retired, do: %{root: root, behind: behind(root)})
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
  Moves issuance to the other live root, if every active node holds it.

  `{:error, {:not_converged, behind}}` names the nodes that do not. With
  `force: true` issuance moves anyway and `stranded` is those nodes: each one
  that does not fetch its document before the gateway changes certificate has
  to join again.

  The gateway is not told. It asks for a certificate when it starts and when
  the one it has is two thirds through its life, so until one of those it goes
  on presenting a certificate the superseded root signed, which every node
  still accepts.
  """
  @spec activate(keyword()) ::
          {:ok, %{issuing: CA.root(), superseded: CA.root(), stranded: [behind()]}}
          | {:error, {:not_converged, [behind()]} | :nothing_to_activate | :expired}
  def activate(opts \\ []) do
    force = Keyword.get(opts, :force, false)

    Repo.transact(fn ->
      case Enum.filter(CA.roots(), &(&1.state in [:staged, :superseded])) do
        [next] ->
          behind = behind(next)

          if behind == [] or force do
            with {:ok, moved} <- CA.activate(), do: {:ok, Map.put(moved, :stranded, behind)}
          else
            {:error, {:not_converged, behind}}
          end

        _none ->
          {:error, :nothing_to_activate}
      end
    end)
  end

  @doc """
  Retires the live root that is not issuing, erases its key, and queues a
  render of every active node so that each stops being told to trust it.

  See `Sixnet.Overlay.CA.retire/0` for the two refusals.
  """
  @spec retire() ::
          {:ok, %{root: CA.root(), queued: non_neg_integer()}}
          | {:error, :nothing_to_retire | :gateway_not_reissued}
  def retire do
    Repo.transact(fn ->
      queued = enqueue_fleet()

      with {:ok, root} <- CA.retire(), do: {:ok, %{root: root, queued: queued}}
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

  # The active nodes whose held document does not carry `root`'s certificate.
  # A bundle is certificates one after another, so carrying one is containing
  # its PEM.
  defp behind(%{certificate_pem: certificate_pem}) do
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

    from(node in Node,
      as: :node,
      left_lateral_join: newest in subquery(newest),
      on: true,
      left_join: cursor in ConfigCursor,
      on: cursor.node_id == node.id,
      left_join: held in NodeConfigRevision,
      on: held.node_id == node.id and held.revision == cursor.revision,
      left_join: presence in NodePresence,
      on: presence.node_id == node.id,
      left_join: mark in RenderMark,
      on: mark.node_id == node.id,
      where: node.status == :active,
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
        held_revision: cursor.revision,
        held:
          fragment(
            "coalesce(strpos(?->'gateway'->>'ca_pem', ?) > 0, false)",
            held.rendered,
            type(^certificate_pem, :string)
          ),
        last_seen_at: presence.last_seen_at,
        render: mark.outcome
      }
    )
    |> Repo.all()
    |> Enum.reject(& &1.held)
    |> Enum.map(fn node ->
      node
      |> Map.drop([:held, :rendered])
      |> Map.put(:reason, reason(node))
    end)
  end

  defp reason(%{rendered_revision: nil}), do: :no_document
  defp reason(%{rendered: false}), do: :not_rendered
  defp reason(%{held_revision: nil}), do: :not_heard
  defp reason(_node), do: :not_fetched
end
