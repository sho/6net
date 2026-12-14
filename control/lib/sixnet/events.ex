defmodule Sixnet.Events do
  @moduledoc """
  Tells listeners that something in a network changed.

  An event is a hint, never the change itself: it names the network, the kind
  of record and which one, and a listener reads the new state through the API.
  That keeps payloads out of the feed, so the feed needs no per-reader
  filtering.

  Events are sent on `Sixnet.PubSub` under one topic per network. The network
  is called `organization_id` here because every table in the network code
  calls it that.
  """

  alias Phoenix.PubSub

  @enforce_keys [:organization_id, :table, :operation, :occurred_at]
  defstruct [:organization_id, :table, :operation, :occurred_at, :id, :source, metadata: %{}]

  @type operation :: :insert | :update | :delete

  @type t :: %__MODULE__{
          organization_id: String.t(),
          table: String.t(),
          operation: String.t(),
          occurred_at: DateTime.t(),
          id: String.t() | nil,
          source: String.t() | nil,
          metadata: map()
        }

  @spec topic(String.t()) :: String.t()
  def topic(organization_id), do: "events:#{organization_id}"

  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(organization_id) when is_binary(organization_id),
    do: PubSub.subscribe(Sixnet.PubSub, topic(organization_id))

  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(organization_id) when is_binary(organization_id),
    do: PubSub.unsubscribe(Sixnet.PubSub, topic(organization_id))

  @doc """
  Sends one event for `table` in `organization_id`. Listeners receive
  `{:resource_changed, %Sixnet.Events{}}`.

  Options: `:id` (which record), `:source` (what wrote it), `:metadata`.
  Call it through `Sixnet.AfterCommit.run/2` when a transaction may be open,
  so listeners never hear about rows they cannot read yet.
  """
  @spec changed(String.t(), String.t() | atom(), operation(), keyword()) :: :ok
  def changed(organization_id, table, operation, opts \\ []) when is_binary(organization_id) do
    event = %__MODULE__{
      organization_id: organization_id,
      table: to_string(table),
      operation: to_string(operation),
      occurred_at: DateTime.utc_now(),
      id: opts |> Keyword.get(:id) |> stringify(),
      source: Keyword.get(opts, :source),
      metadata: Keyword.get(opts, :metadata, %{})
    }

    PubSub.broadcast(Sixnet.PubSub, topic(organization_id), {:resource_changed, event})
  end

  defp stringify(nil), do: nil
  defp stringify(id), do: to_string(id)
end
