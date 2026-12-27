defmodule Sixnet.Overlay.Config do
  @moduledoc """
  What a node is told about itself: the config document, read at a revision.

  `Sixnet.Overlay.Render` composes it and `Sixnet.Overlay.Render.Store`
  writes it; this is the read the node's own endpoint serves
  (`GET /overlay/self/config?since=<rev>`, master §2.2). Nothing here renders,
  and that is the point — a document the renderer has not written is a document
  nothing can reconcile against, so a node that has none is told it has none
  rather than handed one composed on the way past.

  ## Always the whole document

  `since` is a cursor for **deciding**, never for diffing: a revision that is
  not the current one gets the full document, whether it is older, unknown
  (compacted away) or from a future this deploy has not caught up with. Master
  §2.2 pins it, and the reason is that a config document is small and a node
  applying a partial one has to be able to say what it merged into — which is a
  second piece of state on the node, in the one place this design is trying not
  to keep any.

  Three answers, and each of them is a different thing for the endpoint to say:

    * `{:ok, document}` — here it is, at `document["revision"]`;
    * `:unchanged` — `since` is the current revision. The endpoint's 304, and
      the long poll's answer when its window closes with nothing to say;
    * `{:error, :not_rendered}` — nothing has been rendered for this node yet.
      A node serves nothing until it holds a config document (master §2.5), and
      this is the honest way to say it does not have one: the render is queued
      and the document arrives within the minute.

  ## The long poll subscribes before it reads

  `await/3` is `read/2` with a window on the front of it: subscribe, read, and
  only then wait. That order is the whole of its correctness — a render that
  lands between a read and a subscription is a wake nobody was listening for,
  and the node would sit out the rest of its window holding a document that was
  already stale.

  The wake is a **hint**, exactly like every other one in this app: it says
  this node's config moved and carries no document, and `await/3` answers by
  re-reading. So a spurious wake costs one read and a coalesced one loses
  nothing, which is why the writer is free to send one hint per transaction
  rather than one per revision.
  """

  alias Sixnet.Overlay.TrustReport
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Events

  @doc """
  The node's config document, unless `since` already names it.

  See the moduledoc for the three answers. `since` is `nil` for a node that
  holds no document — a fresh exchange, or one that lost its state — and that
  is always the full document.
  """
  @spec read(Node.t(), non_neg_integer() | nil) ::
          {:ok, map()} | :unchanged | {:error, :not_rendered}
  def read(%Node{id: node_id}, since) do
    case Store.latest_config(node_id) do
      %NodeConfigRevision{revision: ^since} -> :unchanged
      %NodeConfigRevision{rendered: rendered} -> {:ok, rendered}
      nil -> {:error, :not_rendered}
    end
  end

  @doc """
  `read/2`, but waits up to `timeout_ms` for an answer that is not the one the
  node already has.

  The same three answers, and each of them can arrive either immediately or at
  the end of the window: a node that is up to date gets `:unchanged` when its
  window closes, and a node the renderer has still not reached gets
  `{:error, :not_rendered}` when its window closes. Neither is a failure —
  both mean "come back", which is what a long poll is for.

  The window is a **budget**, honoured whatever wakes arrive inside it: a wake
  that turns out to carry nothing new (another node's, or a render that wrote
  the same revision back) costs a read and leaves the deadline where it was,
  so a busy installation cannot hold a request open past what its caller was
  told.

  The subscription is taken before the first read and given back on every path
  out — see "The long poll subscribes before it reads".

  What the node says it trusts is noted on the way in
  (`Sixnet.Overlay.TrustReport`), before it is answered, so it is about the
  document the node had and never about the one this hands it. `trust` is the
  poll's `trust` as it arrived, or `nil` for a poll that carried none, and
  `trust_from` is its `trust_from`: the revision the node says those roots
  are from. `since` says nothing about what a node trusts and is not kept.
  """
  @spec await(Node.t(), non_neg_integer() | nil, non_neg_integer(), term(), term()) ::
          {:ok, map()} | :unchanged | {:error, :not_rendered}
  def await(%Node{id: node_id} = node, since, timeout_ms, trust \\ nil, trust_from \\ nil)
      when is_integer(timeout_ms) do
    :ok = TrustReport.record(node, TrustReport.parse(trust), TrustReport.parse_from(trust_from))
    :ok = Store.subscribe_config(node_id)

    answer = poll(node, since, System.monotonic_time(:millisecond) + timeout_ms)

    # On the way out of every branch, and not in an `after`: a process killed
    # mid-window takes its subscription with it — Phoenix.PubSub monitors its
    # subscribers — so the only path this has to cover is the one that returns.
    :ok = Store.unsubscribe_config(node_id)
    answer
  end

  defp poll(%Node{} = node, since, deadline) do
    case read(node, since) do
      {:ok, document} -> {:ok, document}
      settled -> wait(node, since, deadline, settled)
    end
  end

  defp wait(%Node{id: node_id} = node, since, deadline, settled) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      settled
    else
      receive do
        {:resource_changed, %Events{table: "node_config_revisions", id: ^node_id}} ->
          poll(node, since, deadline)
      after
        remaining -> settled
      end
    end
  end
end
