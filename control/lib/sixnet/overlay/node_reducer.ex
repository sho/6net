defmodule Sixnet.Overlay.NodeReducer do
  @moduledoc """
  Pure fold over one node's `node_events` stream.

  Derives everything the `nodes` row says, plus the whole of `node_keys` and
  `runtime_tokens` — three tables, one stream, because all three describe the
  same aggregate and none of them can be true while the others are stale
  (design §3).

  Reads only the events it is handed: no database, no clock. Every timestamp
  comes off an event's `occurred_at`, so a replay two months later rebuilds the
  same rows.

  An unrecognised kind is ignored rather than fatal, so a stream written by a
  newer deploy does not break an older reader mid-rollout.

  **Revocation is absorbing.** Once `revoked` has been folded, every later
  event leaves the state exactly as it was — a straggler `key_rotated` from the
  head, a retried `token_issued`, a late `updated` — so a revoked node can
  never be handed a live key or a live token by a race. `revoked` itself is
  idempotent for the same reason: the first one's clock is the one that closed
  the intervals.

  **A success supersedes the last failure.** `updated` clears
  `last_update_failure`; the column answers "what went wrong with the update
  this node is still stuck on", not "what has ever gone wrong".
  """

  @behaviour Sixnet.Ledger.Reducer

  @initial %{
    status: nil,
    name: nil,
    head_node_id: nil,
    node_credential_hash: nil,
    machine_id: nil,
    user_id: nil,
    case_runtime_id: nil,
    version: nil,
    last_update_failure: nil,
    keys: [],
    runtime_tokens: []
  }

  @type key_interval :: %{
          node_key: String.t(),
          active_from: DateTime.t(),
          active_until: DateTime.t() | nil,
          closed_by: String.t() | nil
        }

  @type token :: %{
          jti: String.t(),
          enrollment_id: Ecto.UUID.t() | nil,
          case_runtime_id: Ecto.UUID.t() | nil,
          issued_at: DateTime.t(),
          revoked_at: DateTime.t() | nil
        }

  @doc "The state a node with no events is in."
  @spec initial() :: map()
  def initial, do: @initial

  @impl Sixnet.Ledger.Reducer
  def reduce(events) when is_list(events) do
    Enum.reduce(events, @initial, &apply_event/2)
  end

  defp apply_event(event, state) do
    kind = Map.fetch!(event, :kind)
    payload = Map.fetch!(event, :payload) || %{}
    at = Map.fetch!(event, :occurred_at)

    apply_kind(kind, payload, at, state)
  end

  # Deliberately first: revocation is absorbing, so nothing below runs after it
  # (including a second `revoked`, which is how that stays idempotent).
  defp apply_kind(_kind, _payload, _at, %{status: :revoked} = state), do: state

  defp apply_kind("enrolled", payload, at, state) do
    %{
      state
      | status: :active,
        name: payload["name"],
        head_node_id: payload["head_node_id"],
        machine_id: payload["machine_id"],
        user_id: payload["user_id"],
        case_runtime_id: payload["case_runtime_id"],
        keys: open_key(state.keys, payload["node_key"], at)
    }
  end

  defp apply_kind("credential_issued", payload, _at, state),
    do: %{state | node_credential_hash: payload["node_credential_hash"]}

  defp apply_kind("token_issued", payload, at, state) do
    token = %{
      jti: payload["jti"],
      enrollment_id: payload["enrollment_id"],
      case_runtime_id: payload["case_runtime_id"],
      issued_at: at,
      revoked_at: nil
    }

    %{state | runtime_tokens: state.runtime_tokens ++ [token]}
  end

  defp apply_kind("renamed", payload, _at, state), do: %{state | name: payload["name"]}

  defp apply_kind("key_rotated", payload, at, state) do
    keys =
      state.keys
      |> close_key(payload["old_key"], at, "key_rotated")
      |> open_key(payload["new_key"], at)

    %{state | keys: keys}
  end

  defp apply_kind("key_expired", payload, at, state),
    do: %{state | keys: close_key(state.keys, payload["node_key"], at, "key_expired")}

  defp apply_kind("updated", payload, _at, state),
    do: %{state | version: payload["to"], last_update_failure: nil}

  defp apply_kind("update_failed", payload, _at, state),
    do: %{state | last_update_failure: payload}

  defp apply_kind("revoked", _payload, at, state) do
    %{
      state
      | status: :revoked,
        keys: Enum.map(state.keys, &close_interval(&1, at, "node_revoked")),
        runtime_tokens: Enum.map(state.runtime_tokens, &revoke_token(&1, at))
    }
  end

  # Deliberately last and deliberately total: see the moduledoc.
  defp apply_kind(_kind, _payload, _at, state), do: state

  defp open_key(keys, nil, _at), do: keys

  defp open_key(keys, node_key, at),
    do: keys ++ [%{node_key: node_key, active_from: at, active_until: nil, closed_by: nil}]

  defp close_key(keys, nil, _at, _closed_by), do: keys

  defp close_key(keys, node_key, at, closed_by) do
    Enum.map(keys, fn
      %{node_key: ^node_key} = interval -> close_interval(interval, at, closed_by)
      interval -> interval
    end)
  end

  # `closed_by` is the event that closed the interval, in the words a DERP
  # revocation carries (`Sixnet.Overlay.DerpRevocations`).
  defp close_interval(%{active_until: nil} = interval, at, closed_by),
    do: %{interval | active_until: at, closed_by: closed_by}

  defp close_interval(interval, _at, _closed_by), do: interval

  defp revoke_token(%{revoked_at: nil} = token, at), do: %{token | revoked_at: at}
  defp revoke_token(token, _at), do: token
end
