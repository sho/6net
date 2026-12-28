defmodule Sixnet.Overlay.UserGrantWorkerTest do
  @moduledoc """
  How long a failed run is retried: ten attempts, and what Oban's waits
  between them add up to.
  """
  use Sixnet.DataCase, async: true

  import Ecto.Query

  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Repo

  # Nobody has this id, so the run raises when it reads the person. `attempts`
  # is how many times it has already been tried.
  defp failing_job!(attempts \\ 0) do
    {:ok, job} = UserGrantWorker.enqueue(Ecto.UUID.generate())

    {1, _} =
      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [attempt: attempts])

    job
  end

  # The run raises, as these tests mean it to: the drain catches it and counts
  # it a failure, as the queue does.
  defp run!(job) do
    counts = Oban.drain_queue(queue: :overlay, with_safety: true)
    {counts, Repo.get!(Oban.Job, job.id)}
  end

  test "a run is queued with ten attempts" do
    assert {:ok, %Oban.Job{max_attempts: 10}} = UserGrantWorker.enqueue(Ecto.UUID.generate())
  end

  test "a run that fails is tried again, 17 seconds on at the earliest" do
    {counts, failed} = run!(failing_job!())

    assert %{failure: 1, discard: 0} = counts
    assert failed.state == "retryable"
    assert failed.attempt == 1
    assert failed.max_attempts == 10

    wait = DateTime.diff(failed.scheduled_at, failed.attempted_at, :millisecond)
    # 15 + 2^1 seconds, and up to a tenth more.
    assert wait >= 16_000 and wait <= 20_000
  end

  test "the ninth failure is still tried again, and the tenth is the last" do
    assert {%{failure: 1, discard: 0}, %Oban.Job{state: "retryable", attempt: 9}} =
             run!(failing_job!(8))

    assert {%{failure: 0, discard: 1}, %Oban.Job{state: "discarded", attempt: 10}} =
             run!(failing_job!(9))
  end

  test "the nine waits between ten attempts add up to between 19 and 22 minutes" do
    waits =
      for attempt <- 1..9 do
        UserGrantWorker.backoff(%Oban.Job{attempt: attempt, max_attempts: 10})
      end

    # 15 + 2^attempt seconds each, and up to a tenth more.
    for {wait, attempt} <- Enum.with_index(waits, 1) do
      least = 15 + Integer.pow(2, attempt)
      assert wait >= least and wait <= least * 1.1
    end

    total = Enum.sum(waits)
    assert total >= 1_157 and total <= 1_273
    assert total >= 19 * 60 and total <= 22 * 60
  end
end
