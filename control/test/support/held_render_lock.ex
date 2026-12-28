defmodule Sixnet.HeldRenderLock do
  @moduledoc """
  Holds the render lock on a connection of its own, as a render or a fill
  that has not finished does, until it is let go.

  The lock is the installation's one, so a test that holds it is not async:
  every other test that renders would wait for it.
  """

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Repo

  @doc "Takes the lock and answers once it is held. Linked to the caller."
  @spec hold() :: pid()
  def hold do
    test = self()

    holder =
      spawn_link(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          {:ok, :ok} =
            Repo.transaction(
              fn ->
                Store.lock!(Repo)
                send(test, {:held, self()})

                receive do
                  :let_go -> :ok
                end
              end,
              timeout: :infinity
            )
        end)

        send(test, {:let_go, self()})
      end)

    receive do
      {:held, ^holder} -> holder
    after
      10_000 -> raise "the render lock was not had in ten seconds"
    end
  end

  @doc "Lets the lock go, and answers once its transaction has ended."
  @spec let_go(pid()) :: :ok
  def let_go(holder) do
    send(holder, :let_go)

    receive do
      {:let_go, ^holder} -> :ok
    after
      10_000 -> raise "the render lock was not let go in ten seconds"
    end
  end

  @doc "Lets the lock go `after_ms` from now, without waiting for it."
  @spec let_go_in(pid(), non_neg_integer()) :: :ok
  def let_go_in(holder, after_ms) do
    Process.send_after(holder, :let_go, after_ms)
    :ok
  end
end
