defmodule Sixnet.RecordedFixture do
  @moduledoc """
  How a recorded fixture under `desk/core/protocol/` is written: the same
  bytes for the same shape (sorted keys at every depth), rewritten and failed
  once locally when stale, failed and left alone on CI (`GITHUB_ACTIONS`
  set) until someone runs the suite locally and commits what it wrote.
  `Sixnet.DeskContractFixture` keeps its own copy for the wire exchanges,
  with the id and instant normalisation only they need; the fold fixtures
  (`Sixnet.FoldFixture`, `Sixnet.TranscriptFixture`) share this.
  """
  import ExUnit.Assertions

  @doc "Compare `text` with the file at `path`; rewrite and fail once when stale."
  def pin_file!(path, text) when is_binary(path) and is_binary(text) do
    case File.read(path) do
      {:ok, ^text} ->
        :ok

      _stale ->
        if System.get_env("GITHUB_ACTIONS") do
          flunk("#{path} is stale; run this suite locally and commit what it writes")
        else
          # Written now, failed when the test ends, so one run rewrites every
          # stale file a test records rather than only the first.
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, text)

          ExUnit.Callbacks.on_exit({__MODULE__, path}, fn ->
            flunk("#{path} was rewritten; run the suite again and commit it")
          end)
        end
    end
  end

  @doc "One JSON document, pretty, keys sorted at every depth, newline-terminated."
  def json(term), do: term |> sorted() |> Jason.encode!(pretty: true) |> Kernel.<>("\n")

  @doc "One JSON object a line, keys sorted, each line newline-terminated."
  def jsonl(terms) when is_list(terms),
    do: Enum.map_join(terms, "", &(&1 |> sorted() |> Jason.encode!() |> Kernel.<>("\n")))

  @doc "The term with every map's keys sorted, so the same shape is the same text."
  def sorted(%{} = map) do
    map
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map(fn {key, value} -> {key, sorted(value)} end)
    |> Jason.OrderedObject.new()
  end

  def sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  def sorted(other), do: other
end
