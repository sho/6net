defmodule Sixnet.Overlay.Traffic.Flows do
  @moduledoc """
  How two ends' reports of one link become one figure (design "Reading a
  link").

  Every row is one node's view of one peer: `tx` is what it sent the peer,
  `rx` what it received from it. So each row measures two directions, and
  each direction can be measured twice — by its sender and by its receiver.
  The sender's figure is used where it exists. The receiver's fills in only
  for a bucket the sender did not cover — it was not measuring then. Where
  the sender was measuring and reported nothing toward the receiver, it sent
  nothing: a burst the sender filed in one bucket and the receiver in the
  next counts once. `sent` and `received` are kept apart so a reader can say
  where the two disagree.

  A stored row whose peer node was since deleted (`peer_node_id` nilified) is
  keyed `"address:" <> address`, so its bytes still count toward the reporter
  without inventing a node.
  """

  @type key :: String.t()
  @type observation :: %{
          at: integer(),
          reporter: key(),
          peer: key(),
          rx: non_neg_integer(),
          tx: non_neg_integer()
        }
  @type flow_key :: {integer(), key(), key()}
  @typedoc "The `{at, node}` buckets each node was measuring in."
  @type covered :: MapSet.t({integer(), key()})
  @type measured :: %{
          flows: %{flow_key() => non_neg_integer()},
          sent: %{flow_key() => non_neg_integer()},
          received: %{flow_key() => non_neg_integer()}
        }

  @doc "A stored or ring row as an observation keyed by unix second."
  @spec observation(map()) :: observation()
  def observation(row) do
    %{
      at: DateTime.to_unix(row.bucket_start),
      reporter: row.reporter_node_id,
      peer: peer_key(row.peer_node_id, row.peer_address),
      rx: row.rx_bytes,
      tx: row.tx_bytes
    }
  end

  @spec peer_key(Ecto.UUID.t() | nil, String.t()) :: key()
  def peer_key(nil, address), do: "address:" <> address
  def peer_key(node_id, _address), do: node_id

  @doc """
  Bytes per `{at, from, to}`: the sender's count where it reported, the
  receiver's where the sender was not covering `at` (`covered`, the senders'
  measured buckets).
  """
  @spec measure([observation()], covered()) :: measured()
  def measure(observations, covered) do
    {sent, received} =
      Enum.reduce(observations, {%{}, %{}}, fn observation, {sent, received} ->
        {
          add(sent, {observation.at, observation.reporter, observation.peer}, observation.tx),
          add(received, {observation.at, observation.peer, observation.reporter}, observation.rx)
        }
      end)

    fallback =
      Map.reject(received, fn {{at, from, _to}, _bytes} -> MapSet.member?(covered, {at, from}) end)

    %{flows: Map.merge(fallback, sent), sent: sent, received: received}
  end

  defp add(map, key, bytes), do: Map.update(map, key, bytes, &(&1 + bytes))
end
