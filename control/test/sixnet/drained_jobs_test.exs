defmodule Sixnet.DrainedJobsTest do
  @moduledoc """
  A job that raises fails the test that drained it.

  `Oban.drain_queue/1` catches what a job raises unless it is told not to
  (`with_safety: false`). The job is counted a failure, the drain answers,
  and the test goes on: a render that raises reads as a node that was not
  rendered, and a test that expects a node not to be rendered passes for the
  wrong reason.

  So every drain under `test/` says which it means, on the line of the call.
  One that expects its job to raise says `with_safety: true` and asserts the
  failure it counts.

  A job that answers `{:error, reason}` raises nothing either way, and is
  counted a failure by both.
  """
  use Sixnet.DataCase, async: true

  defmodule Raises do
    @moduledoc false
    use Oban.Worker, queue: :drained_jobs_test

    @impl Oban.Worker
    def perform(%Oban.Job{}), do: raise("raised by the job")
  end

  # Written in two parts so that this line is not taken for a call.
  @call "Oban." <> "drain_queue("

  test "every drain in the tests says what becomes of a job that raises" do
    root = Path.expand("..", __DIR__)
    files = Path.wildcard(Path.join(root, "**/*.{ex,exs}"))

    calls =
      for file <- files,
          {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          String.contains?(line, @call),
          do: {"#{Path.relative_to(file, root)}:#{number}", line}

    # The drains are found at all: the two below among them, and more.
    assert Enum.count(calls, fn {at, _line} -> at =~ "drained_jobs_test.exs" end) == 2
    assert length(calls) > 10

    assert for({at, line} <- calls, not String.contains?(line, "with_safety:"), do: at) == []
  end

  test "a drain told not to catch raises what its job raised, and one that catches counts it" do
    {:ok, _job} = Oban.insert(Raises.new(%{}))

    assert_raise RuntimeError, "raised by the job", fn ->
      Oban.drain_queue(queue: :drained_jobs_test, with_safety: false)
    end

    {:ok, _job} = Oban.insert(Raises.new(%{}))

    assert %{failure: 1, success: 0} =
             Oban.drain_queue(queue: :drained_jobs_test, with_safety: true)
  end
end
