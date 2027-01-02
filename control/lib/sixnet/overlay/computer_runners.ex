defmodule Sixnet.Overlay.ComputerRunners do
  @moduledoc """
  The computer runners this deployment knows, from runtime configuration
  (T-642 D2 §11: configuration, not tables, until the product adds runners).

  Each runner names its id and its 6net node, the node its host runs on.
  `COMPUTER_RUNNERS` carries them as JSON, for example
  `[{"id": "ryzen", "node_id": "01a2…"}]`, and `COMPUTER_RUNNERS_RETIRED` the
  ids that may never be used again, comma-separated. An unset variable is a
  deployment with no runners.

  An entry may say `"accepts_new": true`, and only then is a new computer
  placed there. Absent is false, so no runner takes one by being listed.
  `"drain": true` retires the stopped computers there, homes and all (D2
  section 9). It is never the absence of something, and a runner cannot both
  drain and accept. A host's own values (its ceiling, its volume, its guest's
  size) are its host file's, which
  `Sixnet.Sessions.Computers.Runner.Hosts` reads.

  ## What loading refuses

  - **What is not a JSON list.**
  - **An id outside lowercase letters, digits and hyphens, or longer than 55
    bytes.** The id is written into DERPEX's `DERPEX_GENTILITY_CONFINED_SOURCES`
    and into a lease's owner kind, `computer@<id>`, which DERPEX holds to 64
    bytes; `computer@` takes 9. Separators of either form (`=`, `|`, `;`,
    `@`) can never appear in one.
  - **A retired id.** Placement facts name a runner by its id, a historical
    string, so a reused id would make old facts name a new host.
  - **Two runners with one id**, a `node_id` that is not a UUID, an
    `accepts_new` or a `drain` that is not a boolean, and both true.

  `load!/0` runs at boot (`Sixnet.Application`), so a deployment with a
  bad list does not start. Every reader parses afresh: the list is a few
  entries and changes only with a deploy.
  """

  @id_format ~r/\A[a-z0-9-]+\z/
  @max_id_bytes 55

  @type runner :: %{
          id: String.t(),
          node_id: Ecto.UUID.t(),
          accepts_new: boolean(),
          drain: boolean()
        }

  @doc "Every configured runner. Raises on a list loading refuses."
  @spec runners() :: [runner()]
  def runners do
    config = Application.get_env(:sixnet, __MODULE__, [])
    retired = config |> Keyword.get(:retired, "") |> parse_retired()

    config
    |> Keyword.get(:runners, "")
    |> parse_runners()
    |> Enum.map(&runner!(&1, retired))
    |> unique_ids!()
  end

  @doc "Checks the configured list at boot. Raises on a list loading refuses."
  @spec load!() :: :ok
  def load! do
    _runners = runners()
    :ok
  end

  @doc "Whether `id` names a configured runner."
  @spec configured?(String.t()) :: boolean()
  def configured?(id) when is_binary(id), do: Enum.any?(runners(), &(&1.id == id))

  @doc "Whether `node_id` is a configured runner's host node."
  @spec host_node?(Ecto.UUID.t()) :: boolean()
  def host_node?(node_id), do: Enum.any?(runners(), &(&1.node_id == node_id))

  @doc "Whether `id` is a runner id loading accepts: see the moduledoc."
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id) when is_binary(id),
    do: byte_size(id) in 1..@max_id_bytes and Regex.match?(@id_format, id)

  def valid_id?(_id), do: false

  defp parse_runners(""), do: []

  defp parse_runners(json) when is_binary(json) do
    case Jason.decode(json) do
      # An empty object is no runners, as an empty list is.
      {:ok, entries} when is_list(entries) or entries == %{} -> entries
      {:ok, _other} -> raise ArgumentError, "COMPUTER_RUNNERS is not a JSON list"
      {:error, _reason} -> raise ArgumentError, "COMPUTER_RUNNERS is not JSON"
    end
  end

  defp parse_retired(ids) when is_binary(ids) do
    ids |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> MapSet.new()
  end

  defp runner!(%{"id" => id, "node_id" => node_id} = entry, retired) do
    cond do
      not valid_id?(id) ->
        raise ArgumentError,
              "COMPUTER_RUNNERS: runner id #{inspect(id)} must be 1 to #{@max_id_bytes} " <>
                "bytes of lowercase letters, digits and hyphens"

      MapSet.member?(retired, id) ->
        raise ArgumentError,
              "COMPUTER_RUNNERS: runner id #{inspect(id)} is retired and is never reused"

      true ->
        not_both!(%{
          id: id,
          node_id: uuid!(id, node_id),
          accepts_new: flag!(id, entry, "accepts_new"),
          drain: flag!(id, entry, "drain")
        })
    end
  end

  defp runner!(entry, _retired) do
    raise ArgumentError,
          "COMPUTER_RUNNERS: every runner needs an \"id\" and a \"node_id\", got #{inspect(entry)}"
  end

  defp uuid!(id, node_id) do
    case Ecto.UUID.cast(node_id) do
      {:ok, uuid} ->
        uuid

      :error ->
        raise ArgumentError,
              "COMPUTER_RUNNERS: runner #{inspect(id)} has node_id #{inspect(node_id)}, not a UUID"
    end
  end

  defp flag!(id, entry, flag) do
    case Map.get(entry, flag, false) do
      value when is_boolean(value) ->
        value

      other ->
        raise ArgumentError,
              "COMPUTER_RUNNERS: runner #{inspect(id)} has #{flag} #{inspect(other)}, " <>
                "not true or false"
    end
  end

  defp not_both!(%{accepts_new: true, drain: true, id: id}) do
    raise ArgumentError,
          "COMPUTER_RUNNERS: runner #{inspect(id)} says both accepts_new and drain"
  end

  defp not_both!(runner), do: runner

  defp unique_ids!(runners) do
    case runners -- Enum.uniq_by(runners, & &1.id) do
      [] ->
        runners

      [duplicate | _rest] ->
        raise ArgumentError,
              "COMPUTER_RUNNERS: runner id #{inspect(duplicate.id)} is listed twice"
    end
  end
end
