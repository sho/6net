defmodule Sixnet.Import.Gentility.Error do
  @moduledoc """
  Why an import or a check of one stopped.

  The message names tables, columns and counts, and never a value from a row:
  a database's own errors quote the row that failed, with whatever it holds.
  """

  defexception [:message]

  @impl Exception
  def exception(problems) when is_list(problems),
    do: %__MODULE__{message: Enum.map_join(problems, "\n", &"  * #{&1}")}

  def exception(message) when is_binary(message), do: %__MODULE__{message: message}

  @doc "Runs `fun`, with a database's error told as its code and constraint alone."
  @spec redacting(String.t(), (-> result)) :: result when result: var
  def redacting(doing, fun) do
    fun.()
  rescue
    error in Postgrex.Error ->
      reraise __MODULE__, "#{doing}: #{postgres(error.postgres)}", __STACKTRACE__

    error in [DBConnection.ConnectionError, DBConnection.EncodeError, Cloak.MissingCipher] ->
      reraise __MODULE__, "#{doing}: #{inspect(error.__struct__)}", __STACKTRACE__
  end

  defp postgres(%{} = postgres) do
    [:code, :table, :column, :constraint]
    |> Enum.flat_map(&List.wrap(postgres[&1]))
    |> Enum.join(" ")
  end

  defp postgres(nil), do: "the connection failed"
end
