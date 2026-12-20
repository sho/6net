defmodule Sixnet.Overlay.NodeServiceReducer do
  @moduledoc """
  Pure fold over one node service's `node_service_events` stream.

  A service is a **declared listener of a fixed kind on a declared port**.
  Undeclared ports do not exist to the network (design §1), and there is no
  generic "reach this machine": the target of a reach grant is always one of
  these rows.

  Reads only the events it is handed: no database, no clock.

  **The node, the organization and the port are decided once and never move.**
  The first `declared` names all three, and every later event in this stream
  inherits them — including a `declared` that names different ones. The
  aggregate IS one listener on one port of one node in one organization, which
  is what `UNIQUE (node_id, organization_id, port)` says from the database's
  side; a service that could re-point at another port or another tenant would
  break it from the other. Expressing it here rather than trusting the writer
  is what makes it a property of the aggregate.

  What a later `declared` may change is what the node advertises about that
  listener: its `kind`, the `destination` it forwards to, and the
  `desk_machine_id` of the Desk install whose door declared it, if one did. A
  node that re-advertises after a restart is not an error and does not need a
  second row.

  `removed` is not terminal in the sense of "nothing may follow": a re-`declared`
  re-opens the service. It is terminal in the sense that matters — while it
  stands, the renderer has nothing to point a reach grant at.

  An unrecognised event KIND is ignored and an unrecognised enum VALUE inside a
  known kind raises — the one rule every reducer here follows, stated once in
  `Sixnet.Overlay`'s moduledoc.
  """

  @behaviour Sixnet.Ledger.Reducer

  @initial %{
    status: nil,
    node_id: nil,
    organization_id: nil,
    kind: nil,
    port: nil,
    destination: nil,
    desk_machine_id: nil
  }

  @doc "The state a service with no events is in."
  @spec initial() :: map()
  def initial, do: @initial

  @impl Sixnet.Ledger.Reducer
  def reduce(events) when is_list(events) do
    Enum.reduce(events, @initial, &apply_event/2)
  end

  defp apply_event(event, state) do
    apply_kind(Map.fetch!(event, :kind), Map.fetch!(event, :payload) || %{}, state)
  end

  defp apply_kind("declared", payload, state) do
    %{
      state
      | status: :declared,
        # See the moduledoc: the first `declared` decides all three, and a
        # later one inherits them however it is written.
        node_id: state.node_id || payload["node_id"],
        organization_id: state.organization_id || payload["organization_id"],
        port: state.port || payload["port"],
        kind: service_kind(payload["kind"]),
        destination: payload["destination"],
        desk_machine_id: payload["desk_machine_id"]
    }
  end

  defp apply_kind("approved", _payload, state), do: %{state | status: :approved}
  defp apply_kind("removed", _payload, state), do: %{state | status: :removed}

  # Deliberately last and deliberately total: an unknown KIND is forward
  # compatibility, and `Sixnet.Overlay`'s moduledoc says why.
  defp apply_kind(_kind, _payload, state), do: state

  # The vocabulary is closed (`Sixnet.Overlay.NodeService.kinds/0`) and
  # spelled out rather than reached through `String.to_existing_atom/1`: the
  # projection column is an `Ecto.Enum`, so the fold has to produce the atom
  # the row holds or parity between the two is a comparison of a string with an
  # atom that can never pass. There is no last clause, and that is the other
  # half of the rule: an unknown VALUE inside a known kind is a corrupt stream,
  # not a newer deploy's vocabulary.
  defp service_kind("db"), do: :db
  defp service_kind("preview"), do: :preview
  defp service_kind("egress"), do: :egress
  defp service_kind("api"), do: :api
  defp service_kind("gateway"), do: :gateway
  defp service_kind("ssh"), do: :ssh
  defp service_kind("desk"), do: :desk
  defp service_kind("vmrunner"), do: :vmrunner
  defp service_kind("site_runtime"), do: :site_runtime
end
