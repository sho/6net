defmodule Sixnet.Overlay.OrgEgressReducer do
  @moduledoc """
  Pure fold over one organization's `org_egress_events` stream.

  Two independent decisions live in this stream and neither one is downstream
  of the other: **which approved egress service this organization's traffic
  leaves through**, and **which hosts it may reach once it is out there**.
  Changing the allowlist does not disturb the selection, and reselecting does
  not disturb the allowlist.

  Reads only the events it is handed: no database, no clock.

  **The allowlist is replaced, never merged.** An allowlist that can only grow
  is not an allowlist — removing a host is most of what writing one is for — so
  each `allowlist_changed` carries the whole list and the previous one is
  forgotten. An empty list is a decision (reach nothing), not an absence.

  **No selection is a refusal, not a default.** `service_selected` with no
  service deselects, and a deselected organization gets no egress reach grant
  at all rather than falling back to whichever relay it used last.

  An unrecognised kind is ignored rather than fatal, so a stream written by a
  newer deploy does not break an older reader mid-rollout.
  """

  @behaviour Sixnet.Ledger.Reducer

  @initial %{selected_service_id: nil, allowed_hosts: []}

  @doc "The state an organization with no egress events is in."
  @spec initial() :: map()
  def initial, do: @initial

  @impl Sixnet.Ledger.Reducer
  def reduce(events) when is_list(events) do
    Enum.reduce(events, @initial, &apply_event/2)
  end

  defp apply_event(event, state) do
    apply_kind(Map.fetch!(event, :kind), Map.fetch!(event, :payload) || %{}, state)
  end

  defp apply_kind("service_selected", payload, state),
    do: %{state | selected_service_id: payload["service_id"]}

  # `|| []` for the same reason the unrecognised kind below is ignored: an older
  # reader must survive a newer stream. The column is NOT NULL, so a payload
  # that named no hosts would otherwise fold to `nil` and a projection that
  # cannot be written at all — and the empty allowlist is the safe reading of
  # "this event said nothing", since it reaches nothing.
  defp apply_kind("allowlist_changed", payload, state),
    do: %{state | allowed_hosts: payload["allowed_hosts"] || []}

  # Deliberately last and deliberately total: see the moduledoc.
  defp apply_kind(_kind, _payload, state), do: state
end
