defmodule Sixnet.Overlay.FarEndsConcurrencyTest do
  @moduledoc """
  A fan-out (`Sixnet.Overlay.FarEndsWorker`) that runs while a queue on
  another connection is fetching one that waits.

  A row lock is only seen between two connections, so this runs unsandboxed
  and deletes what it committed. What is held is a job, so the organization
  the jobs name need not exist, and has no nodes to queue.
  """

  use ExUnit.Case, async: false

  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.FarEndsWorker
  alias Sixnet.Repo

  setup do
    discard_commits_on_exit()
  end

  test "a waiting fan-out another connection holds is passed over without waiting, and left " <>
         "to run" do
    organization = Ecto.UUID.generate()

    [first, free, held] =
      unboxed(fn ->
        for _event <- 1..3 do
          {:ok, %{id: id}} = FarEndsWorker.enqueue(organization)
          Repo.get!(Oban.Job, id)
        end
      end)

    # What a fetch holds between choosing a job and marking it executing.
    fetching = hold(held)

    # The run ends while the row is held, and stands for the other one alone.
    running = Task.async(fn -> unboxed(fn -> FarEndsWorker.perform(first) end) end)
    assert {:ok, :ok} = Task.yield(running, 5_000)

    assert %Oban.Job{state: "cancelled", meta: %{"absorbed_by" => by}} = stored(free)
    assert by == first.id
    assert_waiting(held)

    send(fetching.pid, :let_go)
    assert {:ok, :let_go} = Task.await(fetching)
    assert_waiting(held)
  end

  defp assert_waiting(job) do
    assert %Oban.Job{state: "available", cancelled_at: nil, meta: meta} = stored(job)
    refute is_map_key(meta, "absorbed_by")
  end

  defp stored(job), do: unboxed(fn -> Repo.get!(Oban.Job, job.id) end)

  # Holds the job's row in a transaction on a connection of its own, until it
  # is told to let go.
  defp hold(job) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Repo.query!("SELECT id FROM oban_jobs WHERE id = $1 FOR UPDATE", [job.id])
            send(test, {:held, self()})

            receive do
              :let_go -> :let_go
            end
          end)
        end)
      end)

    pid = task.pid
    assert_receive {:held, ^pid}, 5_000
    task
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
