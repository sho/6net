defmodule Sixnet.Overlay.ChangeStreamTest do
  @moduledoc """
  The long poll behind `GET /overlay/head/changes` (master §2.3), without a
  socket in front of it.

  `stream/4` is a reducer over emissions, so everything about WHEN an event or
  a heartbeat is owed can be asserted here and the SSE framing stays in
  `SixnetWeb.Overlay.HeadController`.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.ChangeStream
  alias Sixnet.Overlay.Render.Store

  setup do
    scope = overlay_scope_fixture()
    {laptop, _grant} = user_node_fixture(scope)
    {server, _grant} = machine_node_fixture(scope)

    %{scope: scope, laptop: laptop, server: server}
  end

  defp write(node, revision \\ 1) do
    {:ok, {_world, change}} = Store.put_world(Repo, node.id, 1, %{"v" => revision})
    change
  end

  # A change nobody announced: what a write on another node looks like from
  # here. The row is in the table, and the PubSub it announced itself on — an
  # operator's eval container, a second app instance — is not this one's, so no
  # `{:resource_changed, _}` reaches the loop.
  defp unannounced(node, revision \\ 2) do
    {:ok, change} =
      Repo.insert(
        Change.changeset(%Change{}, %{
          seq: Store.tail() + 1,
          node_id: node.id,
          world_revision: revision
        })
      )

    change
  end

  # Collects every emission and reports it to the test process, so an assertion
  # can be made while the loop is still running.
  defp collector do
    parent = self()

    fn emission, acc ->
      send(parent, {:emitted, emission})
      {:ok, [emission | acc]}
    end
  end

  defp emissions({:ok, acc}), do: Enum.reverse(acc)

  describe "admit/1" do
    test "an empty stream admits its own end" do
      assert ChangeStream.admit(ChangeStream.tail()) == :ok
    end

    test "a cursor past the end is refused", ctx do
      change = write(ctx.laptop)

      assert ChangeStream.admit(change.seq) == :ok
      assert ChangeStream.admit(change.seq + 1) == {:error, {:behind_horizon, change.seq}}
    end

    test "a cursor that has missed a compacted event is refused", ctx do
      for revision <- 1..5, do: write(ctx.laptop, revision)

      # Compaction keeps the latest change per node; the laptop's first four
      # go, so the stream's floor rises to 5.
      {:ok, 4} = Store.compact_changes(Repo, DateTime.add(DateTime.utc_now(), 60, :second))

      assert ChangeStream.admit(4) == :ok
      assert ChangeStream.admit(3) == {:error, {:behind_horizon, 5}}
    end
  end

  describe "keepalive_ms/0" do
    # `Sixnet.Overlay.LiveFire.MissedEvent` sizes its hold off this, so it
    # is part of the module's surface rather than an internal number.
    test "is the interval a quiet stream heartbeats and re-reads at" do
      assert ChangeStream.keepalive_ms() == 15_000
    end
  end

  describe "tail/0" do
    test "is where a head with no cursor starts", ctx do
      assert ChangeStream.tail() == 0

      change = write(ctx.laptop)

      assert ChangeStream.tail() == change.seq
    end
  end

  describe "stream/4" do
    test "replays the changes after the cursor, in seq order, named by head node id", ctx do
      first = write(ctx.laptop)
      second = write(ctx.server)

      assert [{:change, one}, {:change, two}] =
               0
               |> ChangeStream.stream([], collector(), deadline_ms: 0)
               |> emissions()

      assert one == %{
               seq: first.seq,
               head_node_id: ctx.laptop.head_node_id,
               world_revision: 1,
               kind: "world"
             }

      assert two.seq == second.seq
      assert two.head_node_id == ctx.server.head_node_id
    end

    test "a cursor past everything replays nothing", ctx do
      change = write(ctx.laptop)

      assert [] =
               change.seq
               |> ChangeStream.stream([], collector(), deadline_ms: 0)
               |> emissions()
    end

    test "a cursor below the horizon refuses rather than resuming with a hole", ctx do
      for revision <- 1..3, do: write(ctx.laptop, revision)
      {:ok, 2} = Store.compact_changes(Repo, DateTime.add(DateTime.utc_now(), 60, :second))

      assert ChangeStream.stream(1, [], collector(), deadline_ms: 0) ==
               {:error, :behind_horizon}
    end

    test "quiet time is filled with heartbeats until the deadline" do
      assert emissions =
               0
               |> ChangeStream.stream([], collector(), deadline_ms: 120, keepalive_ms: 20)
               |> emissions()

      assert :keepalive in emissions
      assert Enum.all?(emissions, &(&1 == :keepalive))
    end

    test "a reader that has gone away ends the loop", ctx do
      write(ctx.laptop)
      write(ctx.server)

      # The first emission fails; the second must never be attempted.
      emit = fn emission, _acc ->
        send(self(), {:attempted, emission})
        {:error, :closed}
      end

      assert {:ok, []} = ChangeStream.stream(0, [], emit, deadline_ms: 5_000)
      assert_received {:attempted, {:change, _first}}
      refute_received {:attempted, _second}
    end

    # The wake, not the keepalive: the heartbeat interval here is twice the
    # window the assertion allows, so a second event arriving after the loop
    # has drained proves the announcement reached it and not that a re-read
    # eventually found it.
    test "a change written while the loop is waiting is delivered", ctx do
      parent = self()
      # Built HERE and not inside the task: the collector reports to whoever
      # created it.
      collect = collector()

      task =
        Task.async(fn ->
          Sandbox.allow(Repo, parent, self())
          ChangeStream.stream(0, [], collect, deadline_ms: 5_000, keepalive_ms: 4_000)
        end)

      # Once the first change has been emitted the loop has drained and is
      # waiting, so the second one can only arrive by being announced.
      first = write(ctx.laptop)
      assert_receive {:emitted, {:change, %{seq: seq}}} when seq == first.seq, 2_000

      second = write(ctx.server)
      assert_receive {:emitted, {:change, %{seq: seq}}} when seq == second.seq, 2_000

      Task.shutdown(task, :brutal_kill)
    end

    # A request process is reused, and a subscription that outlives its stream
    # would leave the NEXT stream on the same process reading a mailbox full of
    # wakes it never asked for — one spurious drain per leftover message, and
    # one more leaked subscription every time.
    test "unsubscribes and drains its own wakes on the way out", ctx do
      write(ctx.laptop)

      # A write from inside the loop, once: the announcement lands in this
      # process's mailbox precisely because `stream/4` subscribed it.
      emit = fn _emission, acc ->
        unless Process.get(:already_wrote) do
          Process.put(:already_wrote, true)
          write(ctx.server)
        end

        {:ok, acc}
      end

      assert {:ok, _acc} = ChangeStream.stream(0, [], emit, deadline_ms: 0)
      refute_received {:resource_changed, _event}

      # And the subscription is gone with it: a change written now reaches
      # nobody here.
      write(ctx.laptop, 2)
      refute_receive {:resource_changed, _event}, 100

      # A second stream on the same process starts from the same clean state.
      Process.delete(:already_wrote)

      assert {:ok, _acc} = ChangeStream.stream(0, [], emit, deadline_ms: 0)
      refute_received {:resource_changed, _event}
    end

    # The keepalive is also a re-read, which is the only thing that serves a
    # write this process was never told about. Without it such a change waits
    # for the 15-minute deadline and the head's reconnect.
    test "a change written with no announcement is served on the next keepalive", ctx do
      parent = self()
      collect = collector()

      task =
        Task.async(fn ->
          Sandbox.allow(Repo, parent, self())
          ChangeStream.stream(0, [], collect, deadline_ms: 5_000, keepalive_ms: 50)
        end)

      # The first keepalive proves the loop has drained and is waiting, so what
      # arrives after it can only have been found by a re-read.
      assert_receive {:emitted, :keepalive}, 2_000

      change = unannounced(ctx.laptop)

      assert_receive {:emitted, {:change, %{seq: seq}}} when seq == change.seq, 2_000

      Task.shutdown(task, :brutal_kill)
    end

    test "a cursor below the horizon unsubscribes too", ctx do
      for revision <- 1..3, do: write(ctx.laptop, revision)
      {:ok, 2} = Store.compact_changes(Repo, DateTime.add(DateTime.utc_now(), 60, :second))

      assert ChangeStream.stream(1, [], collector(), deadline_ms: 0) ==
               {:error, :behind_horizon}

      write(ctx.laptop, 4)
      refute_receive {:resource_changed, _event}, 100
    end
  end
end
