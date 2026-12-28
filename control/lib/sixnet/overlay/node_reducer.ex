defmodule Sixnet.Overlay.NodeReducer do
  @moduledoc """
  Pure fold over one node's `node_events` stream.

  Derives everything the `nodes` row says, plus the whole of `node_keys`,
  `runtime_tokens` and `node_claims` — four tables, one stream, because all of
  them describe the same aggregate and none of them can be true while the
  others are stale (design §3).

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

  A `claimed` after it is the one event that still says something, because the
  migration that introduced claims wrote one for nodes already revoked: it is
  recorded as a claim that ended with the node, and never as a live one.

  **A claim's expiry is its tenant's.** `claimed` may carry an `expires_at`,
  and one written before expiry existed carries none and folds to a claim that
  never lapses. `claim_expiry_set` moves it, or clears it with a null, and
  `claim_lapsed` records that the sweep found it due. Both name a claim by id
  and change that claim alone, and neither changes one that has ended. A
  `claim_expiry_set` whose expiry is after its own instant, or null, clears
  the record of a lapse: the claim is renewed. `Sixnet.Overlay.ClaimExpiry`
  says what a lapse does.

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
    runtime_tokens: [],
    claims: [],
    revoked_at: nil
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

  @type claim :: %{
          id: Ecto.UUID.t(),
          tenant_id: Ecto.UUID.t() | nil,
          name: String.t(),
          machine_id: Ecto.UUID.t() | nil,
          user_id: Ecto.UUID.t() | nil,
          case_runtime_id: Ecto.UUID.t() | nil,
          enrollment_id: Ecto.UUID.t() | nil,
          claimed_at: DateTime.t(),
          ended_at: DateTime.t() | nil,
          expires_at: DateTime.t() | nil,
          lapsed_at: DateTime.t() | nil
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

  # The one thing a revoked node may still be told: who had it. See the
  # moduledoc.
  defp apply_kind("claimed", payload, at, %{status: :revoked} = state),
    do: %{state | claims: state.claims ++ [%{claim(payload, at) | ended_at: state.revoked_at}]}

  # Deliberately before the rest: revocation is absorbing, so nothing below runs after it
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

  # A rename is by whoever enrolled the node, so it renames their claim. What
  # another tenant calls the node is that tenant's.
  defp apply_kind("renamed", payload, _at, state) do
    claims =
      case state.claims do
        [%{ended_at: nil} = first | others] -> [%{first | name: payload["name"]} | others]
        claims -> claims
      end

    %{state | name: payload["name"], claims: claims}
  end

  defp apply_kind("claimed", payload, at, state),
    do: %{state | claims: state.claims ++ [claim(payload, at)]}

  # The tokens of the tenant that let go are its own: they end with its claim,
  # and no other tenant's do.
  defp apply_kind("claim_ended", payload, at, state) do
    case Enum.find(state.claims, &(&1.id == payload["claim_id"])) do
      nil ->
        state

      ended ->
        %{
          state
          | claims:
              Enum.map(state.claims, &if(&1.id == ended.id, do: end_claim(&1, at), else: &1)),
            runtime_tokens:
              Enum.map(
                state.runtime_tokens,
                &if(issued_under?(&1, ended), do: revoke_token(&1, at), else: &1)
              )
        }
    end
  end

  defp apply_kind("claim_expiry_set", payload, at, state) do
    expires_at = datetime(payload["expires_at"])

    update_live_claim(state, payload["claim_id"], fn claim ->
      %{claim | expires_at: expires_at, lapsed_at: lapsed_after_set(claim, expires_at, at)}
    end)
  end

  # The writer appends this under the node's lock, to a claim it has just
  # read as due (`Sixnet.Overlay.Nodes.lapse_claim/3`). One with no expiry,
  # or with a lapse recorded already, is left as it is.
  defp apply_kind("claim_lapsed", payload, at, state) do
    update_live_claim(state, payload["claim_id"], fn
      %{expires_at: %DateTime{}, lapsed_at: nil} = claim -> %{claim | lapsed_at: at}
      claim -> claim
    end)
  end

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
        revoked_at: at,
        claims: Enum.map(state.claims, &end_claim(&1, at)),
        keys: Enum.map(state.keys, &close_interval(&1, at, "node_revoked")),
        runtime_tokens: Enum.map(state.runtime_tokens, &revoke_token(&1, at))
    }
  end

  # Deliberately last and deliberately total: see the moduledoc.
  defp apply_kind(_kind, _payload, _at, state), do: state

  defp claim(payload, at) do
    %{
      id: payload["claim_id"],
      tenant_id: payload["tenant_id"],
      name: payload["name"],
      machine_id: payload["machine_id"],
      user_id: payload["user_id"],
      case_runtime_id: payload["case_runtime_id"],
      enrollment_id: payload["enrollment_id"],
      claimed_at: at,
      ended_at: nil,
      expires_at: datetime(payload["expires_at"]),
      lapsed_at: nil,
      stored_world: get_in(payload, ["stored", "world"]),
      stored_config: get_in(payload, ["stored", "config"])
    }
  end

  defp update_live_claim(state, claim_id, change) do
    claims =
      Enum.map(state.claims, fn
        %{id: ^claim_id, ended_at: nil} = claim -> change.(claim)
        claim -> claim
      end)

    %{state | claims: claims}
  end

  # A renewal clears the lapse. An expiry set at or before its own instant
  # leaves a recorded lapse standing, and leaves an unrecorded one to the
  # sweep.
  defp lapsed_after_set(_claim, nil, _at), do: nil

  defp lapsed_after_set(claim, %DateTime{} = expires_at, at),
    do: if(DateTime.after?(expires_at, at), do: nil, else: claim.lapsed_at)

  # `payload` is jsonb, so an instant written as a `DateTime` is read back a
  # string. Both are read: the same fold serves a replay and a list in memory.
  defp datetime(nil), do: nil
  defp datetime(%DateTime{} = at), do: at

  defp datetime(at) when is_binary(at) do
    {:ok, %DateTime{microsecond: {microsecond, _digits}} = parsed, _offset} =
      DateTime.from_iso8601(at)

    %{parsed | microsecond: {microsecond, 6}}
  end

  defp end_claim(%{ended_at: nil} = claim, at), do: %{claim | ended_at: at}
  defp end_claim(claim, _at), do: claim

  defp issued_under?(token, claim) do
    (not is_nil(claim.case_runtime_id) and token.case_runtime_id == claim.case_runtime_id) or
      (not is_nil(claim.enrollment_id) and token.enrollment_id == claim.enrollment_id)
  end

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
