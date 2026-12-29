defmodule Sixnet.Overlay.LeftOut do
  @moduledoc """
  What each node's last heartbeat advertised for an organization in which it
  may not be declared, so that `Sixnet.Overlay.Services.declare_advertised/2`
  logs it when it changes and not on every beat.

  A digest for each node whose last such heartbeat left something out, and
  nothing for any other. It decides a log line and nothing else. It is kept in
  memory: a control plane that has started again says each once more, and so
  does each of several.

  It is not read off the presence row. What a heartbeat leaves out changes with
  the node's places too, while the heartbeat says the same.
  """

  use GenServer

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Whether the node's heartbeat leaves out something, and not what its last one
  did. `left_out` is each kind with the organization it was advertised for, in
  any order. What it is given is what the next call is compared with.
  """
  @spec changed?(Ecto.UUID.t(), [{Sixnet.Overlay.Kinds.kind(), Ecto.UUID.t()}]) :: boolean()
  def changed?(node_id, []) do
    :ets.delete(__MODULE__, node_id)
    false
  end

  def changed?(node_id, left_out) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(left_out)))

    case :ets.lookup(__MODULE__, node_id) do
      [{_node_id, ^digest}] -> false
      _other_or_none -> :ets.insert(__MODULE__, {node_id, digest})
    end
  end

  # The process holds the table and does nothing else: the heartbeats read and
  # write it themselves.
  @impl GenServer
  def init(nil) do
    :ets.new(__MODULE__, [:named_table, :public, read_concurrency: true, write_concurrency: true])
    {:ok, nil}
  end
end
