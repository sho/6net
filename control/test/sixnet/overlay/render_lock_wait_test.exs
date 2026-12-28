defmodule Sixnet.Overlay.RenderLockWaitTest do
  @moduledoc """
  The render lock for a caller that waits a bounded time for it
  (`Sixnet.Overlay.Render.Store.lock/2`): had or refused, and the caller's
  transaction as it was either way.

  On real connections and in real transactions, which write nothing: in the
  sandbox a transaction is a savepoint of the test's own, and would not show
  what a statement that failed leaves of one.
  """
  # Not async: these hold the installation's one render lock.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox

  alias Sixnet.HeldRenderLock
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Repo

  # A transaction of its own on a connection of its own, committed.
  defp transaction(fun) do
    assert {:ok, :done} =
             Sandbox.unboxed_run(Repo, fn ->
               Repo.transaction(fn ->
                 fun.()
                 :done
               end)
             end)
  end

  defp lock_timeout do
    %{rows: [[value]]} = Repo.query!("SELECT current_setting('lock_timeout')")
    value
  end

  # Whether the render lock is held, which another connection finds by asking
  # for it. Asked where nobody else holds it, it is whether this transaction
  # does.
  defp held_here? do
    test = self()

    spawn_link(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        {:ok, answer} = Repo.transaction(fn -> Store.lock(Repo, 50) end)
        send(test, {:another, answer})
      end)
    end)

    receive do
      {:another, :ok} -> false
      {:another, {:error, :busy}} -> true
    after
      10_000 -> raise "no answer from the other connection"
    end
  end

  test "is had at once when nobody holds it, and the transaction goes on" do
    transaction(fn ->
      Repo.query!("SET LOCAL lock_timeout = '7s'")
      assert :ok = Store.lock(Repo, 100)
      assert held_here?()
      assert %{rows: [[1]]} = Repo.query!("SELECT 1")
      assert lock_timeout() == "7s"
    end)
  end

  test "is refused past its wait while another holds it, and leaves the transaction as it was" do
    holder = HeldRenderLock.hold()

    transaction(fn ->
      Repo.query!("SET LOCAL lock_timeout = '7s'")
      started = System.monotonic_time(:millisecond)
      assert {:error, :busy} = Store.lock(Repo, 200)
      assert System.monotonic_time(:millisecond) - started >= 200

      # No statement of this transaction is refused for the one that failed.
      assert %{rows: [[1]]} = Repo.query!("SELECT 1")
      assert lock_timeout() == "7s"

      # And it can have the lock yet, once it is let go.
      HeldRenderLock.let_go(holder)
      assert :ok = Store.lock(Repo, 200)
      assert held_here?()
    end)
  end

  test "is had by a caller that waited less than its wait for it" do
    holder = HeldRenderLock.hold()
    HeldRenderLock.let_go_in(holder, 150)

    transaction(fn ->
      started = System.monotonic_time(:millisecond)
      assert :ok = Store.lock(Repo, 10_000)
      assert (System.monotonic_time(:millisecond) - started) in 100..9_000
      assert held_here?()
    end)
  end

  test "is asked inside a transaction" do
    Sandbox.unboxed_run(Repo, fn ->
      assert_raise ArgumentError, fn -> Store.lock(Repo, 100) end
    end)
  end
end
