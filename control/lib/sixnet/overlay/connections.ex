defmodule Sixnet.Overlay.Connections do
  @moduledoc """
  Tells a node's open control connection that it must close.

  A connection subscribes to its node's topic when it opens. Revoking the
  node sends a message there, so the connection closes at once rather than
  at its next check.
  """

  alias Phoenix.PubSub

  @spec topic(Ecto.UUID.t()) :: String.t()
  def topic(node_id), do: "node_connection:#{node_id}"

  @spec subscribe(Ecto.UUID.t()) :: :ok | {:error, term()}
  def subscribe(node_id), do: PubSub.subscribe(Sixnet.PubSub, topic(node_id))

  @doc "The node was revoked: its credential proves nothing now."
  @spec node_revoked(Ecto.UUID.t()) :: :ok
  def node_revoked(node_id) do
    PubSub.broadcast(Sixnet.PubSub, topic(node_id), {:node_connection, :credential_revoked})
  end
end
