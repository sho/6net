defmodule Sixnet.Overlay.HeadRemovalWorker do
  @moduledoc "Deletes a revoked node from the head without holding up its owner request."
  use Oban.Worker,
    queue: :overlay,
    max_attempts: 5,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      keys: [:node_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  require Logger
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Node
  alias Sixnet.Repo

  def enqueue(node_id), do: %{node_id: node_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"node_id" => id}}) do
    case Repo.get(Node, id) do
      %Node{status: :revoked, head_node_id: head_id} when is_binary(head_id) ->
        case Client.delete_node(head_id,
               receive_timeout: 1_000,
               pool_timeout: 1_000,
               connect_options: [timeout: 1_000]
             ) do
          {:error, :head_not_configured} ->
            Logger.warning("Head removal skipped: head not configured - node_id: #{id}")
            :ok

          result ->
            result
        end

      %Node{} ->
        :ok

      nil ->
        :ok
    end
  end
end
