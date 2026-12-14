defmodule Sixnet.Overlay.Head.CursorTest do
  @moduledoc """
  The head's cursor row: the position `Sixnet.Overlay.Health` reads fan-out
  lag from, and the `paused_until` deadline the S9 live-fire writes to give the
  head an outage it has to reconcile after.

  `async: false` because the production refusal reads application env, which is
  global.
  """

  use Sixnet.DataCase, async: false

  import Ecto.Query

  alias Sixnet.Overlay.Head.Cursor
  alias Sixnet.Overlay.LiveFire.ProductionError

  setup do
    original = System.get_env("PHX_HOST")
    on_exit(fn -> restore_host(original) end)

    # `Sixnet.Overlay.LiveFire.refuse_production!/0` reads this deployment's
    # own configured host, and a worktree's is whatever it happens to serve.
    # Every test here states the host it is asking about rather than inheriting
    # one.
    System.put_env("PHX_HOST", "localhost")

    %{head_id: "head-#{System.unique_integer([:positive])}"}
  end

  defp restore_host(nil), do: System.delete_env("PHX_HOST")
  defp restore_host(host), do: System.put_env("PHX_HOST", host)

  defp backdate(head_id, seconds) do
    past = DateTime.add(DateTime.utc_now(), -seconds, :second)

    {1, _} =
      Repo.update_all(
        from(cursor in Cursor, where: cursor.head_id == ^head_id),
        set: [paused_until: past]
      )

    :ok
  end

  describe "record/2" do
    test "stamps the position and the instant it served", ctx do
      assert {:ok, %Cursor{} = cursor} = Cursor.record(ctx.head_id, 7)

      assert cursor.head_id == ctx.head_id
      assert cursor.acked_seq == 7
      assert %DateTime{} = cursor.served_at
    end

    test "moving forwards moves the position", ctx do
      {:ok, _first} = Cursor.record(ctx.head_id, 7)

      assert {:ok, %Cursor{acked_seq: 9}} = Cursor.record(ctx.head_id, 9)
    end

    # `HeadController.frame/2` records each change as it goes on the wire, so a
    # head whose connection drops mid-stream comes back from a cursor BELOW the
    # recorded one; so does a head that cleared its cursor after a 410. That is
    # a reconnect to be served. A conflict clause that rejected the row would
    # update nothing, return nothing, and raise `Ecto.StaleEntryError` out of
    # the change stream — a 500 for the ordinary case.
    test "a reconnect from an older cursor keeps the position and still serves", ctx do
      {:ok, ahead} = Cursor.record(ctx.head_id, 9)

      assert {:ok, %Cursor{acked_seq: 9} = cursor} = Cursor.record(ctx.head_id, 0)
      assert DateTime.compare(cursor.served_at, ahead.served_at) in [:gt, :eq]
      assert %Cursor{acked_seq: 9} = Cursor.get(ctx.head_id)
    end

    # `served_at` is what `Sixnet.Overlay.Health` reports last contact from,
    # so a head that reconnected at the seq it already had still proved it is
    # alive.
    test "a reconnect at the same cursor restamps served_at", ctx do
      {:ok, first} = Cursor.record(ctx.head_id, 9)

      assert {:ok, %Cursor{acked_seq: 9} = second} = Cursor.record(ctx.head_id, 9)
      assert DateTime.compare(second.served_at, first.served_at) in [:gt, :eq]
    end
  end

  describe "pause/2" do
    test "creates the row for a head that has never served", ctx do
      assert {:ok, %Cursor{} = cursor} = Cursor.pause(ctx.head_id, 60)

      assert cursor.head_id == ctx.head_id
      assert cursor.acked_seq == 0
      assert cursor.served_at == nil
      assert DateTime.after?(cursor.paused_until, DateTime.utc_now())
      assert Cursor.paused?(ctx.head_id)
    end

    # The pause is a deadline and nothing else: a head that comes back is
    # expected to resume from where it got to, so the position it had must
    # survive the outage the live-fire gives it.
    test "leaves the position and the last-served stamp where they were", ctx do
      {:ok, served} = Cursor.record(ctx.head_id, 42)

      assert {:ok, %Cursor{} = cursor} = Cursor.pause(ctx.head_id, 60)

      assert cursor.acked_seq == 42
      assert cursor.served_at == served.served_at
    end

    test "pausing twice moves the deadline out", ctx do
      {:ok, first} = Cursor.pause(ctx.head_id, 5)
      {:ok, second} = Cursor.pause(ctx.head_id, 300)

      assert DateTime.after?(second.paused_until, first.paused_until)
    end

    test "a duration that is not a positive number of seconds is not a pause", ctx do
      assert_raise FunctionClauseError, fn -> Cursor.pause(ctx.head_id, 0) end
      assert_raise FunctionClauseError, fn -> Cursor.pause(ctx.head_id, -1) end
    end

    # Pausing the head is a simulated outage. It is a dev and staging tool, and
    # the only guard that can hold on a release is the app's own configured
    # host — there is no `--target` to get wrong.
    test "refuses to run against production", ctx do
      for host <- ~w(6net.io core.6net.io admin.6net.io) do
        System.put_env("PHX_HOST", host)

        assert_raise ProductionError, ~r/production/, fn -> Cursor.pause(ctx.head_id, 60) end
      end

      refute Cursor.paused?(ctx.head_id)
    end

    test "staging, loopback and worktree hosts are not production", ctx do
      for host <- ~w(staging.6net.io core.staging.6net.io localhost overlay.internal) do
        System.put_env("PHX_HOST", host)

        assert {:ok, %Cursor{}} = Cursor.pause(ctx.head_id, 60)
      end
    end
  end

  describe "resume/1" do
    test "clears the deadline", ctx do
      {:ok, _paused} = Cursor.pause(ctx.head_id, 300)

      assert {:ok, %Cursor{paused_until: nil} = cursor} = Cursor.resume(ctx.head_id)
      assert cursor.head_id == ctx.head_id
      refute Cursor.paused?(ctx.head_id)
    end

    test "leaves the position alone", ctx do
      {:ok, _served} = Cursor.record(ctx.head_id, 7)
      {:ok, _paused} = Cursor.pause(ctx.head_id, 300)

      assert {:ok, %Cursor{acked_seq: 7}} = Cursor.resume(ctx.head_id)
    end

    test "a head that has never served has nothing to resume", ctx do
      assert Cursor.resume(ctx.head_id) == {:error, :not_found}
    end
  end

  describe "paused?/1" do
    test "a head with no row is not paused", ctx do
      refute Cursor.paused?(ctx.head_id)
    end

    test "a head that has served but never paused is not paused", ctx do
      {:ok, _served} = Cursor.record(ctx.head_id, 3)

      refute Cursor.paused?(ctx.head_id)
    end

    # The deadline is what ends the outage, not a second call: a live-fire that
    # dies between the pause and the resume must not leave the head refused.
    test "a deadline in the past reads as not paused", ctx do
      {:ok, _paused} = Cursor.pause(ctx.head_id, 60)
      :ok = backdate(ctx.head_id, 1)

      refute Cursor.paused?(ctx.head_id)
    end

    test "one head's pause is not another's", ctx do
      {:ok, _paused} = Cursor.pause(ctx.head_id, 60)

      refute Cursor.paused?(Cursor.default_head_id())
    end
  end
end
