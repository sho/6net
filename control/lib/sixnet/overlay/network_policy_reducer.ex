defmodule Sixnet.Overlay.NetworkPolicyReducer do
  @moduledoc """
  Pure fold over one organization's `network_policy_events` stream.

  Each `policy_set` replaces the whole policy document (raw HuJSON, canonical
  parsed form, ETag, and revision). `policy_cleared` resets the policy to empty
  while advancing the revision. Unrecognised event kinds are ignored so an older
  reader survives a newer stream.
  """

  @behaviour Sixnet.Ledger.Reducer

  alias Sixnet.Overlay.NetworkPolicy

  @initial %{
    raw_policy: nil,
    parsed_policy: nil,
    etag: NetworkPolicy.empty_etag(),
    revision: 0
  }

  @doc "The state an organization with no policy events is in."
  @spec initial() :: map()
  def initial, do: @initial

  @impl Sixnet.Ledger.Reducer
  def reduce(events) when is_list(events) do
    Enum.reduce(events, @initial, &apply_event/2)
  end

  defp apply_event(event, state) do
    apply_kind(Map.fetch!(event, :kind), Map.fetch!(event, :payload) || %{}, state)
  end

  defp apply_kind("policy_set", payload, state) do
    %{
      state
      | raw_policy: payload["raw_policy"],
        parsed_policy: payload["parsed_policy"],
        etag: payload["etag"] || NetworkPolicy.empty_etag(),
        revision: payload["revision"] || state.revision + 1
    }
  end

  defp apply_kind("policy_cleared", payload, state) do
    %{
      state
      | raw_policy: nil,
        parsed_policy: nil,
        etag: NetworkPolicy.empty_etag(),
        revision: payload["revision"] || state.revision + 1
    }
  end

  defp apply_kind(_kind, _payload, state), do: state
end
