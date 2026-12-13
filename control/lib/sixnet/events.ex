defmodule Sixnet.Events do
  @moduledoc """
  Tells listeners that something in a network changed.

  An event is a hint, never the change itself: it names the network, the kind
  of record and which one, and a listener reads the new state through the API.
  That keeps payloads out of the feed, so the feed needs no per-reader
  filtering.

  Events are sent on `Sixnet.PubSub` under one topic per network.
  """

  alias Phoenix.PubSub

  @enforce_keys [:network_id, :table, :operation, :occurred_at]
  defstruct [:network_id, :table, :operation, :occurred_at, :id, :source, metadata: %{}]

  @type operation :: :insert | :update | :delete

  @type t :: %__MODULE__{
          network_id: Ecto.UUID.t(),
          table: String.t(),
          operation: String.t(),
          occurred_at: DateTime.t(),
          id: String.t() | nil,
          source: String.t() | nil,
          metadata: map()
        }

  @spec topic(Ecto.UUID.t()) :: String.t()
  def topic(network_id), do: "events:#{network_id}"

  @spec subscribe(Ecto.UUID.t()) :: :ok | {:error, term()}
  def subscribe(network_id) when is_binary(network_id),
    do: PubSub.subscribe(Sixnet.PubSub, topic(network_id))

  @doc """
  Sends one event for `table` in `network_id`.

  Options: `:id` (which record), `:source` (what wrote it), `:metadata`.
  Call it through `Sixnet.AfterCommit.run/2` when a transaction may be open,
  so listeners never hear about rows they cannot read yet.
  """
  @spec changed(Ecto.UUID.t(), String.t() | atom(), operation(), keyword()) :: :ok
  def changed(network_id, table, operation, opts \\ []) when is_binary(network_id) do
    event = %__MODULE__{
      network_id: network_id,
      table: to_string(table),
      operation: to_string(operation),
      occurred_at: DateTime.utc_now(),
      id: opts |> Keyword.get(:id) |> stringify(),
      source: Keyword.get(opts, :source),
      metadata: Keyword.get(opts, :metadata, %{})
    }

    PubSub.broadcast(Sixnet.PubSub, topic(network_id), {:sixnet_event, event})
  end

  defp stringify(nil), do: nil
  defp stringify(id), do: to_string(id)
end
