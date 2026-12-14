defmodule Sixnet.Overlay.ReachGrantReducer do
  @moduledoc """
  Pure fold over one reach grant's `reach_grant_events` stream.

  A reach grant is one rendered path: a grantee node, a typed service on a
  declared port, and the decision that opened it. S2's renderer reads the rows
  this fold writes and nothing else, so the fold is where "why does this path
  exist, and when does it die" is decided.

  Reads only the events it is handed: no database, no clock. **In particular it
  does not decide that a grant has lapsed.** `expires_at` passing is not an
  event; something has to append `expired`, and until it does the status this
  fold reports is `:active`. `Sixnet.Overlay.ReachGrants.active_for_org/1`
  is where the clock is consulted.

  **The grantee, the service and the organization are decided once and never
  move.** The first `granted` names all three and every later event inherits
  them — including a `granted` that names different ones. The aggregate IS one
  source→service path, which is what `UNIQUE (grantee_node_id, service_id)`
  says from the database's side. What a later `granted` may change is the
  `basis`, the `basis_ref` and the `expires_at`: the same path reopened by a
  different decision is the same path.

  `revoked` and `expired` are both terminal, and **distinguishable**. An
  operator asking why a path went away gets "somebody withdrew it upstream" or
  "it lapsed", off the row, without replaying the stream to find out.

  An unrecognised event KIND is ignored and an unrecognised enum VALUE inside a
  known kind raises — the one rule every reducer here follows, stated once in
  `Sixnet.Overlay`'s moduledoc.
  """

  @behaviour Sixnet.Ledger.Reducer

  @initial %{
    status: nil,
    grantee_node_id: nil,
    service_id: nil,
    organization_id: nil,
    basis: nil,
    basis_ref: nil,
    expires_at: nil
  }

  @doc "The state a path with no events is in."
  @spec initial() :: map()
  def initial, do: @initial

  @impl Sixnet.Ledger.Reducer
  def reduce(events) when is_list(events) do
    Enum.reduce(events, @initial, &apply_event/2)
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
        grantee_node_id: state.grantee_node_id || payload["grantee_node_id"],
        service_id: state.service_id || payload["service_id"],
        organization_id: state.organization_id || payload["organization_id"],
        basis: basis(payload["basis"]),
        basis_ref: payload["basis_ref"],
        expires_at: expires_at(payload["expires_at"])
    }
  end

  defp apply_kind("revoked", _payload, state), do: %{state | status: :revoked}
  defp apply_kind("expired", _payload, state), do: %{state | status: :expired}

  # Deliberately last and deliberately total: an unknown KIND is forward
  # compatibility, and `Sixnet.Overlay`'s moduledoc says why.
  defp apply_kind(_kind, _payload, state), do: state

  # The vocabulary is closed (`Sixnet.Overlay.ReachGrant.bases/0`) and
  # spelled out rather than reached through `String.to_existing_atom/1`: the
  # projection column is an `Ecto.Enum`, so the fold has to produce the atom
  # the row holds or parity between the two is a comparison of a string with an
  # atom that can never pass. There is no last clause, and that is the other
  # half of the rule: an unknown VALUE inside a known kind is a corrupt stream,
  # not a newer deploy's vocabulary.
  defp basis("platform_default"), do: :platform_default
  defp basis("org_egress_selection"), do: :org_egress_selection
  defp basis("db_grant"), do: :db_grant
  defp basis("preview_share"), do: :preview_share
  defp basis("explicit"), do: :explicit
  defp basis("same_owner"), do: :same_owner
  defp basis("machine_operator"), do: :machine_operator

  # `payload` is jsonb, so a timestamp arrives as the string it was written as.
  # The unbounded bases (`Sixnet.Overlay.ReachGrant.unbounded_bases/0`) are
  # the ones allowed to carry none.
  defp expires_at(nil), do: nil

  defp expires_at(iso8601) when is_binary(iso8601) do
    {:ok, at, 0} = DateTime.from_iso8601(iso8601)
    at
  end
end
