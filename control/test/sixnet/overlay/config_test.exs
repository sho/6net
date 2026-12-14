defmodule Sixnet.Overlay.ConfigTest do
  @moduledoc """
  Reading a node's config document at a revision (master §2.2, §2.5).

  Three answers and no fourth, because the endpoint above this has three things
  to say: here it is, you already have it, and there is nothing yet. The one
  worth arguing about is the last — a node serves nothing until it holds a
  config document, and saying so is more honest than composing one on the way
  past that the renderer has never written and nothing can reconcile against.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store

  setup do
    scope = overlay_scope_fixture()
    {node, _grant} = user_node_fixture(scope)

    %{scope: scope, node: node}
  end

  defp render(node, body) do
    {:ok, revision} = Store.put_config(Repo, node.id, Render.renderer_version(), body)
    revision
  end

  test "a node the renderer has not reached holds nothing", ctx do
    assert {:error, :not_rendered} = Overlay.node_config(ctx.node, nil)
    assert {:error, :not_rendered} = Overlay.node_config(ctx.node, 1)
  end

  test "a node with no revision of its own gets the whole document", ctx do
    revision = render(ctx.node, %{"renderer_version" => 1, "capver_floor" => 1})

    assert {:ok, document} = Overlay.node_config(ctx.node, nil)
    assert document == revision.rendered
  end

  test "the current revision is unchanged", ctx do
    revision = render(ctx.node, %{"renderer_version" => 1})

    assert :unchanged = Overlay.node_config(ctx.node, revision.revision)
  end

  test "any other revision gets the whole document, never a diff", ctx do
    _first = render(ctx.node, %{"revision" => "first"})
    second = render(ctx.node, %{"revision" => "second"})

    # Older, unknown (compacted away) and ahead of this deploy all get the same
    # answer: the document is small, and a node applying a partial one would
    # have to keep a second copy of its own state to merge into.
    for since <- [second.revision - 1, 999_999] do
      assert {:ok, document} = Overlay.node_config(ctx.node, since)
      assert document == second.rendered
    end
  end

  test "it reads the newest revision and never an older one", ctx do
    _first = render(ctx.node, %{"revision" => "first"})
    second = render(ctx.node, %{"revision" => "second"})

    assert {:ok, %{"revision" => "second"}} = Overlay.node_config(ctx.node, nil)
    assert second.revision == 2
  end

  test "one node's document is not another's", ctx do
    {other, _grant} = user_node_fixture(ctx.scope)
    render(ctx.node, %{"whose" => "mine"})

    assert {:error, :not_rendered} = Overlay.node_config(other, nil)
    assert {:ok, %{"whose" => "mine"}} = Overlay.node_config(ctx.node, nil)
  end

  describe "await/3, the long poll" do
    # The window is the node's, so every one of these is short. What is being
    # asserted is which of the three answers comes back and whether it took a
    # wake or a deadline to get there — never how long the wait was.
    @window_ms 200

    # `await/3` re-reads on a wake and never on a timer, so a task that
    # finishes before its deadline can only have been woken. This is how a test
    # knows the wake is what it is waiting to cause: the subscription exists in
    # the pubsub registry from the moment `await/3` takes it, which is before
    # its first read.
    defp await_subscribed(node, deadline \\ nil) do
      deadline = deadline || System.monotonic_time(:millisecond) + 2_000

      cond do
        subscribers(node) > 0 -> :ok
        System.monotonic_time(:millisecond) > deadline -> flunk("nothing subscribed to the node")
        true -> await_subscribed(node, deadline)
      end
    end

    # `Sixnet.Events` puts its own prefix on whatever key it
    # is handed, so the pubsub topic is not the scope string.
    defp subscribers(node) do
      topic = Sixnet.Events.topic(Store.config_scope(node.id))

      Registry.count_match(Sixnet.PubSub, topic, :_)
    end

    defp awaiting(node, since, timeout_ms) do
      parent = self()

      task =
        Task.async(fn ->
          Sandbox.allow(Repo, parent, self())
          Overlay.await_node_config(node, since, timeout_ms)
        end)

      await_subscribed(node)
      task
    end

    test "a document the node does not have yet needs no waiting at all", ctx do
      revision = render(ctx.node, %{"renderer_version" => 1})

      # A whole minute of window and none of it spent: the read comes first.
      assert {:ok, document} = Overlay.await_node_config(ctx.node, nil, 60_000)
      assert document == revision.rendered
    end

    test "a render inside the window is what ends the wait", ctx do
      first = render(ctx.node, %{"revision" => "first"})
      task = awaiting(ctx.node, first.revision, 5_000)

      render(ctx.node, %{"revision" => "second"})

      # Five seconds of budget and it came back inside two, which it can only
      # do by being woken — nothing here polls.
      assert {:ok, %{"revision" => "second"}} = Task.await(task, 2_000)
    end

    test "a window that closes with nothing to say is :unchanged", ctx do
      revision = render(ctx.node, %{"renderer_version" => 1})

      assert :unchanged = Overlay.await_node_config(ctx.node, revision.revision, @window_ms)
    end

    test "a node the renderer has still not reached is told so, not told 304", ctx do
      # The difference matters on the wire: 304 says the node is up to date
      # with a document it does not have.
      assert {:error, :not_rendered} = Overlay.await_node_config(ctx.node, nil, @window_ms)
    end

    test "another node's render is not this node's wake", ctx do
      {other, _grant} = user_node_fixture(ctx.scope)
      revision = render(ctx.node, %{"whose" => "mine"})
      task = awaiting(ctx.node, revision.revision, @window_ms)

      render(other, %{"whose" => "theirs"})

      assert :unchanged = Task.await(task, 2_000)
    end

    test "the subscription is given back on the way out", ctx do
      revision = render(ctx.node, %{"renderer_version" => 1})

      assert :unchanged = Overlay.await_node_config(ctx.node, revision.revision, 0)
      assert subscribers(ctx.node) == 0

      # And nothing is left in the mailbox for the next poll on this process to
      # mistake for its own wake.
      render(ctx.node, %{"renderer_version" => 1})
      refute_received {:resource_changed, _event}
    end
  end
end
