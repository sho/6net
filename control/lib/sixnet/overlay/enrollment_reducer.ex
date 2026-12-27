defmodule Sixnet.Overlay.EnrollmentReducer do
  @moduledoc """
  Pure fold over one enrollment's `enrollment_events` stream.

  Derives every column of `enrollments`, including the registration binding
  (`node_key`, `machine_key`, `head_node_id`) the head's synchronous callback
  supplies.

  Reads only the events it is handed: no database, no clock. Every value comes
  off an event's own payload, so a replay two months later rebuilds the same
  row.

  An unrecognised kind is ignored rather than fatal, so a stream written by a
  newer deploy does not break an older reader mid-rollout.

  **A terminal state absorbs.** `exchanged`, `expired`, `refused` and
  `compromised` end the enrollment, and every event folded after one of them
  leaves the state exactly as it was. That is what makes "a re-registration is
  accepted only while `registered` and not yet `exchanged`" (design §4) a
  property of the fold rather than a promise the writer makes: a straggling
  `registered` from a retrying head cannot rebind an enrollment that has
  already been exchanged, and nothing can talk a `compromised` enrollment back
  into a good state.

  **Secret material never enters this stream** (design §9). The runtime token
  and the node credential are written, encrypted, to `enrollment_material` —
  a table outside every ledger and outside rebuild — and purged after an hour.
  A rebuild therefore leaves that table empty, which means "an exchange retry
  is refused, re-enroll". That is stated, accepted and tested.
  """

  @behaviour Sixnet.Ledger.Reducer

  @terminal [:exchanged, :expired, :refused, :compromised]

  @initial %{
    state: nil,
    organization_id: nil,
    machine_id: nil,
    user_id: nil,
    case_runtime_id: nil,
    machine_label: nil,
    computer_id: nil,
    claim_expires_in: nil,
    preauth_key_id: nil,
    preauth_expires_at: nil,
    nonce_hash: nil,
    node_id: nil,
    node_key: nil,
    machine_key: nil,
    head_node_id: nil,
    reason: nil
  }

  @doc "The state an enrollment with no events is in."
  @spec initial() :: map()
  def initial, do: @initial

  @doc "The states after which nothing more can happen to an enrollment."
  @spec terminal_states() :: [atom()]
  def terminal_states, do: @terminal

  @impl Sixnet.Ledger.Reducer
  def reduce(events) when is_list(events), do: Enum.reduce(events, @initial, &apply_event/2)

  defp apply_event(event, state) do
    apply_kind(Map.fetch!(event, :kind), Map.fetch!(event, :payload) || %{}, state)
  end

  # Deliberately first: a terminal state absorbs, so nothing below runs after
  # one (including a second terminal event, which is how they stay idempotent).
  defp apply_kind(_kind, _payload, %{state: current} = state) when current in @terminal,
    do: state

  defp apply_kind("minting", payload, state) do
    %{
      state
      | state: :minting,
        nonce_hash: payload["nonce_hash"],
        organization_id: payload["organization_id"],
        machine_id: payload["machine_id"],
        user_id: payload["user_id"],
        case_runtime_id: payload["case_runtime_id"],
        machine_label: payload["machine_label"],
        computer_id: payload["computer_id"],
        claim_expires_in: payload["claim_expires_in"]
    }
  end

  defp apply_kind("issued", payload, state) do
    %{
      state
      | state: :issued,
        preauth_key_id: payload["preauth_key_id"],
        preauth_expires_at: datetime(payload["expires_at"])
    }
  end

  defp apply_kind("registered", payload, state) do
    %{
      state
      | state: :registered,
        node_id: payload["node_id"],
        node_key: payload["node_key"],
        machine_key: payload["machine_key"],
        head_node_id: payload["head_node_id"]
    }
  end

  defp apply_kind("exchanged", _payload, state), do: %{state | state: :exchanged}

  defp apply_kind("expired", payload, state),
    do: %{state | state: :expired, reason: payload["reason"]}

  defp apply_kind("refused", payload, state),
    do: %{state | state: :refused, reason: payload["reason"]}

  # The binding already recorded is kept: the enrollment must still say which
  # node it really bound to, or the incident is unreadable afterwards. What was
  # presented instead stays in the event's own payload, which is the evidence.
  defp apply_kind("compromised", payload, state),
    do: %{state | state: :compromised, reason: payload["reason"]}

  # Deliberately last and deliberately total: see the moduledoc.
  defp apply_kind(_kind, _payload, state), do: state

  # `payload` is jsonb, and jsonb has no timestamp: an instant written as a
  # `DateTime` comes back a string. The projection's changeset casts it, so
  # without this the fold and the row it writes disagree on the TYPE of
  # `preauth_expires_at` — parity the eye passes and `assert_parity/3` does
  # not. Both shapes are read because the same fold serves a replay off the
  # database and an in-memory list of events.
  defp datetime(nil), do: nil
  defp datetime(%DateTime{} = at), do: at

  defp datetime(at) when is_binary(at) do
    {:ok, parsed, 0} = DateTime.from_iso8601(at)
    parsed
  end
end
