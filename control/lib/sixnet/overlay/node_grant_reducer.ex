defmodule Sixnet.Overlay.NodeGrantReducer do
  @moduledoc """
  Pure fold over one node grant's `node_grant_events` stream.

  A grant is `node × org → address`, and the address is not stored: it is the
  organization's `/80` plus this grant's `host_index`
  (`Sixnet.Overlay.Prefix.address/2`), so an org's prefix and a node's
  address cannot disagree.

  Reads only the events it is handed: no database, no clock.

  **The node, the organization and the host index are decided once and never
  move.** The first `granted` names the pair and spends the org's next slot;
  every later event in this stream inherits all three, including a `granted`
  that names different ones. Slots are never recycled (design §2) — an address
  must never name two nodes in any log or packet filter — and a grant that
  could re-point at another node or another tenant would break that from the
  other end. Expressing it here rather than trusting the writer is what makes
  it a property of the aggregate.

  Four kinds: `granted`, `deactivated`, `reactivated` and `tags_set`. A
  `reactivated` brings the grant back on the host index it already had. With
  nothing in it, that is the grant as it was: a membership that ended and
  returned, under the same label. It may carry a `link_id`, which is whose the
  place is from here on: a link's, or, where it is null, the device's own. One
  that changes hands carries the `dns_label` it has there too. The tags are
  what the last `tags_set` says, whatever else has happened: a place brought
  back under a later claim than its tags were set under has an empty one
  written with its `reactivated` (`Sixnet.Overlay.Grants.ensure/4`).

  The `dns_label` is the one field a later `granted` would change, though no
  writer appends one. **A rename does not relabel**: the label is minted at
  grant time, and again only when the place changes hands
  (`Sixnet.Overlay.Grants`), out of the node's name as it stood then. A
  relabelling for a rename would be a new event kind, and a future amendment.

  An unrecognised kind is ignored rather than fatal, so a stream written by a
  newer deploy does not break an older reader mid-rollout.
  """

  @behaviour Sixnet.Ledger.Reducer

  @initial %{
    status: nil,
    node_id: nil,
    organization_id: nil,
    host_index: nil,
    dns_label: nil,
    tags: [],
    link_id: nil
  }

  @doc "The state a grant with no events is in."
  @spec initial() :: map()
  def initial, do: @initial

  @impl Sixnet.Ledger.Reducer
  def reduce(events) when is_list(events) do
    Enum.reduce(events, @initial, &apply_event/2)
  end

  @doc """
  The label of the grant when it was last the device's own and not a link's,
  or `nil` if it never was.
  """
  @spec own_label([map()]) :: String.t() | nil
  def own_label(events) when is_list(events) do
    {_state, label} =
      Enum.reduce(events, {@initial, nil}, fn event, {state, label} ->
        state = apply_event(event, state)
        {state, if(is_nil(state.link_id), do: state.dns_label, else: label)}
      end)

    label
  end

  defp apply_event(event, state) do
    apply_kind(Map.fetch!(event, :kind), Map.fetch!(event, :payload) || %{}, state)
  end

  defp apply_kind("granted", payload, state) do
    %{
      state
      | status: :active,
        # See the moduledoc: the first `granted` decides all three, and a later
        # one inherits them however it is written.
        node_id: state.node_id || payload["node_id"],
        organization_id: state.organization_id || payload["organization_id"],
        host_index: state.host_index || payload["host_index"],
        dns_label: payload["dns_label"],
        link_id: state.link_id || payload["link_id"]
    }
  end

  defp apply_kind("deactivated", _payload, state), do: %{state | status: :inactive}

  # The same grant, back: the slot was never given up (a slot is spent
  # forever, design §2). Whose it is and its label change where the payload
  # names them; a `link_id` that is there and null is the device's own.
  defp apply_kind("reactivated", payload, state) do
    %{
      state
      | status: :active,
        link_id: Map.get(payload, "link_id", state.link_id),
        dns_label: payload["dns_label"] || state.dns_label
    }
  end

  defp apply_kind("tags_set", payload, state) do
    %{state | tags: payload["tags"] || []}
  end

  # Deliberately last and deliberately total: see the moduledoc.
  defp apply_kind(_kind, _payload, state), do: state
end
