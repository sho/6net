defmodule Sixnet.Overlay.Traffic.Attribution do
  @moduledoc """
  Which organization each peer row of a traffic batch belongs to, and whether
  the reporter may speak for it.

  **By the peer's /80** (design "Attribution by peer prefix"): a row is filed
  under the organization whose prefix holds the PEER address, read as a number
  — `:inet.parse_ipv6strict_address/1`, `Sixnet.Overlay.Prefix.locate/1`,
  `Prefix.index_of/1`, the steps `Sixnet.Overlay.Refusals` takes — so every
  spelling of one address is one peer and the stored address is its canonical
  form. A gateway serves several organizations, so one batch can split.

  **The reporter must belong (A1).** A row for organization X is kept only
  when the reporter holds an active `node_grants` row in X: its live places,
  the relation `Sixnet.Overlay.RenderWorker` renders a node's peers from.
  A gateway placed for X (`Sixnet.Overlay.place_gateway/3`) holds exactly
  such a grant, so "a member of X, or the gateway placed for X" is this one
  relation. Anything else is counted per organization for the log and never
  stored: a node cannot write traffic into a tenant it is not in.

  **The peer must be a node there.** A row is kept only when its address is
  held by a node with an active grant in that organization; any other address
  in the /80 — a grant that ended, a host no grant holds — is counted per
  organization as unresolved and never stored, so a member cannot fill the
  organization's live state with the /80's 2^48 addresses. One outside every
  organization's /80, or not an address at all, is counted as unplaced.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Traffic
  alias Sixnet.Overlay.Traffic.Live
  alias Sixnet.Overlay.Traffic.Store
  alias Sixnet.Repo

  @type split :: %{
          places: [Ecto.UUID.t()],
          by_org: %{Ecto.UUID.t() => [Live.row()]},
          refused: %{Ecto.UUID.t() => pos_integer()},
          unresolved: %{Ecto.UUID.t() => pos_integer()},
          unplaced: non_neg_integer()
        }

  @spec split(Node.t(), [Traffic.peer()]) :: split()
  def split(%Node{id: reporter_id}, peers) do
    places = places(reporter_id)
    live = MapSet.new(places)
    located = Enum.map(peers, &locate/1)

    orgs =
      organizations(
        for {:ok, prefix, _index, _host, _address, _peer} <- located, uniq: true, do: prefix
      )

    holders =
      holders(
        Map.values(orgs),
        for({:ok, _prefix, _index, host, _address, _peer} <- located, uniq: true, do: host)
      )

    empty = %{places: places, by_org: %{}, refused: %{}, unresolved: %{}, unplaced: 0}

    Enum.reduce(located, empty, fn
      :unplaced, split ->
        %{split | unplaced: split.unplaced + 1}

      {:ok, _prefix, index, host, address, peer}, split ->
        case Map.fetch(orgs, index) do
          :error ->
            %{split | unplaced: split.unplaced + 1}

          {:ok, org_id} ->
            cond do
              not MapSet.member?(live, org_id) ->
                %{split | refused: tally(split.refused, org_id)}

              node_id = Map.get(holders, {org_id, host}) ->
                row = row(peer, address, node_id)
                %{split | by_org: Map.update(split.by_org, org_id, [row], &[row | &1])}

              true ->
                %{split | unresolved: tally(split.unresolved, org_id)}
            end
        end
    end)
  end

  defp tally(counts, org_id), do: Map.update(counts, org_id, 1, &(&1 + 1))

  # The organizations the reporter holds an active grant in.
  defp places(node_id) do
    Repo.all(
      from(grant in NodeGrant,
        where: grant.node_id == ^node_id and grant.status == :active,
        select: grant.organization_id
      )
    )
  end

  defp locate(%{peer: address} = peer) do
    with {:ok, tuple} <- address |> String.to_charlist() |> :inet.parse_ipv6strict_address(),
         {:ok, prefix, host} <- Prefix.locate(%Postgrex.INET{address: tuple, netmask: 128}),
         {:ok, index} <- Prefix.index_of(prefix) do
      {:ok, prefix, index, host, tuple |> :inet.ntoa() |> to_string(), peer}
    else
      _unplaced -> :unplaced
    end
  end

  # Network id by prefix index, for the prefixes a batch named.
  defp organizations([]), do: %{}

  defp organizations(prefixes) do
    from(org in Network,
      where: org.overlay_prefix in ^prefixes,
      select: {org.id, org.overlay_prefix}
    )
    |> Repo.all()
    |> Map.new(fn {org_id, prefix} ->
      {:ok, index} = Prefix.index_of(prefix)
      {index, org_id}
    end)
  end

  # The node holding each `{organization, host index}` the batch named.
  defp holders([], _hosts), do: %{}

  defp holders(org_ids, hosts) do
    from(grant in NodeGrant,
      join: node in assoc(grant, :node),
      where: grant.organization_id in ^org_ids and grant.host_index in ^hosts,
      where: grant.status == :active and node.status == :active,
      select: {{grant.organization_id, grant.host_index}, grant.node_id}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp row(peer, address, node_id) do
    %{
      peer_address: address,
      peer_node_id: node_id,
      from: peer.from,
      rx: peer.rx,
      tx: peer.tx,
      last_handshake_at: handshake(peer.last_handshake)
    }
  end

  defp handshake(nil), do: nil
  defp handshake(unix), do: Store.at(unix)
end
