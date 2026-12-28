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

  With the kind go the kind's own answers, `reach` and `carry`, for a kind
  that is not in `Sixnet.Overlay.Kinds`' table: the words the `declared`
  carried, copied as they are. A `declared` that names a kind in the table
  leaves both empty whatever it carries, so no event gives one of those kinds
  answers of its author's choosing.

  `removed` is not terminal in the sense of "nothing may follow": a re-`declared`
  re-opens the service. It is terminal in the sense that matters — while it
  stands, the renderer has nothing to point a reach grant at.

  An unrecognised event KIND is ignored and an unrecognised enum VALUE inside a
  known kind raises — the one rule every reducer here follows, stated once in
  `Sixnet.Overlay`'s moduledoc. The service's own `kind` is not such an enum:
  it is a word, and one with no row in `Sixnet.Overlay.Kinds` folds as itself.
  """

  @behaviour Sixnet.Ledger.Reducer

  alias Sixnet.Overlay.Kinds

  @initial %{
    status: nil,
    node_id: nil,
    organization_id: nil,
    kind: nil,
    reach: nil,
    carry: nil,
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
    kind = service_kind(payload["kind"])
    # The kind's answers go with the kind: each `declared` says them again,
    # and one that names a kind in the table leaves none, whatever it carries.
    {reach, carry} = Kinds.copied(kind, payload)

    %{
      state
      | status: :declared,
        # See the moduledoc: the first `declared` decides all three, and a
        # later one inherits them however it is written.
        node_id: state.node_id || payload["node_id"],
        organization_id: state.organization_id || payload["organization_id"],
        port: state.port || payload["port"],
        kind: kind,
        reach: reach,
        carry: carry,
        destination: payload["destination"],
        desk_machine_id: payload["desk_machine_id"]
    }
  end

  defp apply_kind("approved", _payload, state), do: %{state | status: :approved}
  defp apply_kind("removed", _payload, state), do: %{state | status: :removed}

  # Deliberately last and deliberately total: an unknown KIND is forward
  # compatibility, and `Sixnet.Overlay`'s moduledoc says why.
  defp apply_kind(_kind, _payload, state), do: state

  # The fold produces what the row holds, or parity between the two is a
  # comparison that can never pass: the atom of a kind in the table, and the
  # word itself for a kind a later release wrote
  # (`Sixnet.Overlay.Kinds.from_word/1`). Anything but a word is a corrupt
  # stream, and raises.
  defp service_kind(word) when is_binary(word), do: Kinds.from_word(word)
end
