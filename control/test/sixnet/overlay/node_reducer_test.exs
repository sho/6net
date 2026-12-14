defmodule Sixnet.Overlay.NodeReducerTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.NodeReducer

  defp event(kind, payload, at \\ ~U[2026-08-28 10:00:00.000000Z]) do
    %{kind: kind, payload: payload, occurred_at: at}
  end

  test "an empty stream folds to 'nothing has happened yet', not a crash" do
    state = NodeReducer.reduce([])

    assert state.status == nil
    assert state.name == nil
    assert state.head_node_id == nil
    assert state.node_credential_hash == nil
    assert state.keys == []
    assert state.runtime_tokens == []
  end

  test "enrolled opens the node" do
    state =
      NodeReducer.reduce([
        event("enrolled", %{
          "name" => "n1",
          "head_node_id" => "hn-1",
          "machine_id" => "m-1",
          "node_key" => "nodekey:aa"
        })
      ])

    assert state.status == :active
    assert state.name == "n1"
    assert state.head_node_id == "hn-1"
    assert state.machine_id == "m-1"
    assert [%{node_key: "nodekey:aa", active_until: nil}] = state.keys
  end

  test "credential_issued records the hash, never the credential" do
    state =
      NodeReducer.reduce([
        event("enrolled", %{"name" => "n1", "head_node_id" => "hn-1"}),
        event("credential_issued", %{"node_credential_hash" => "sha256:beef"})
      ])

    assert state.node_credential_hash == "sha256:beef"
  end

  test "renamed moves the name and nothing else" do
    state =
      NodeReducer.reduce([
        event("enrolled", %{"name" => "n1", "head_node_id" => "hn-1"}),
        event("renamed", %{"name" => "laptop"})
      ])

    assert state.name == "laptop"
    assert state.status == :active
  end

  test "key_rotated closes the previous interval and opens the next" do
    state =
      NodeReducer.reduce([
        event(
          "enrolled",
          %{"name" => "n1", "head_node_id" => "hn-1", "node_key" => "nodekey:aa"},
          ~U[2026-08-28 10:00:00.000000Z]
        ),
        event(
          "key_rotated",
          %{"old_key" => "nodekey:aa", "new_key" => "nodekey:bb"},
          ~U[2026-08-28 11:00:00.000000Z]
        )
      ])

    assert [
             %{node_key: "nodekey:aa", active_until: ~U[2026-08-28 11:00:00.000000Z]},
             %{node_key: "nodekey:bb", active_until: nil}
           ] = state.keys
  end

  test "key_expired closes an interval without opening one" do
    state =
      NodeReducer.reduce([
        event("enrolled", %{
          "name" => "n1",
          "head_node_id" => "hn-1",
          "node_key" => "nodekey:aa"
        }),
        event("key_expired", %{"node_key" => "nodekey:aa"}, ~U[2026-08-28 12:00:00.000000Z])
      ])

    assert [%{node_key: "nodekey:aa", active_until: ~U[2026-08-28 12:00:00.000000Z]}] = state.keys
  end

  test "updated and update_failed record versions without touching status" do
    state =
      NodeReducer.reduce([
        event("enrolled", %{"name" => "n1", "head_node_id" => "hn-1"}),
        event("updated", %{"from" => "0.1.0", "to" => "0.2.0"}),
        event("update_failed", %{
          "from" => "0.2.0",
          "to" => "0.3.0",
          "reason" => "hash mismatch"
        })
      ])

    assert state.status == :active
    assert state.version == "0.2.0"

    assert state.last_update_failure == %{
             "from" => "0.2.0",
             "to" => "0.3.0",
             "reason" => "hash mismatch"
           }
  end

  test "revoked closes the node, every key it holds, and every token it holds" do
    at = ~U[2026-08-28 13:00:00.000000Z]

    state =
      NodeReducer.reduce([
        event("enrolled", %{
          "name" => "n1",
          "head_node_id" => "hn-1",
          "node_key" => "nodekey:aa"
        }),
        event("token_issued", %{
          "jti" => "t-1",
          "enrollment_id" => "e-1",
          "case_runtime_id" => "r-1"
        }),
        event("revoked", %{"reason" => "runtime ended"}, at)
      ])

    assert state.status == :revoked
    assert [%{node_key: "nodekey:aa", active_until: ^at}] = state.keys
    # Revocation is per node: every token a node holds dies with it (design §3).
    assert [%{jti: "t-1", revoked_at: ^at}] = state.runtime_tokens
  end

  test "revocation is absorbing: a rotation after it opens no key" do
    at = ~U[2026-08-28 13:00:00.000000Z]

    state =
      NodeReducer.reduce([
        event("enrolled", %{
          "name" => "n1",
          "head_node_id" => "hn-1",
          "node_key" => "nodekey:aa"
        }),
        event("revoked", %{"reason" => "stolen"}, at),
        event(
          "key_rotated",
          %{"old_key" => "nodekey:aa", "new_key" => "nodekey:bb"},
          ~U[2026-08-28 14:00:00.000000Z]
        )
      ])

    assert state.status == :revoked
    assert [%{node_key: "nodekey:aa", active_until: ^at}] = state.keys
    refute Enum.any?(state.keys, &is_nil(&1.active_until))
  end

  test "revocation is absorbing: a token issued after it is not issued" do
    state =
      NodeReducer.reduce([
        event("enrolled", %{"name" => "n1", "head_node_id" => "hn-1"}),
        event("revoked", %{"reason" => "stolen"}),
        event("token_issued", %{"jti" => "t-late", "case_runtime_id" => "r-1"})
      ])

    assert state.runtime_tokens == []
  end

  test "revocation is absorbing: a later enrolled does not bring the node back" do
    state =
      NodeReducer.reduce([
        event("enrolled", %{"name" => "n1", "head_node_id" => "hn-1"}),
        event("revoked", %{"reason" => "stolen"}),
        event("enrolled", %{"name" => "reborn", "head_node_id" => "hn-2"}),
        event("credential_issued", %{"node_credential_hash" => "sha256:late"}),
        event("renamed", %{"name" => "reborn"}),
        event("updated", %{"from" => "0.1.0", "to" => "0.2.0"})
      ])

    assert state.status == :revoked
    assert state.name == "n1"
    assert state.head_node_id == "hn-1"
    assert state.node_credential_hash == nil
    assert state.version == nil
  end

  test "revoked is idempotent: the second one keeps the first one's clock" do
    at = ~U[2026-08-28 13:00:00.000000Z]

    state =
      NodeReducer.reduce([
        event("enrolled", %{
          "name" => "n1",
          "head_node_id" => "hn-1",
          "node_key" => "nodekey:aa"
        }),
        event("revoked", %{"reason" => "stolen"}, at),
        event("revoked", %{"reason" => "stolen again"}, ~U[2026-08-28 15:00:00.000000Z])
      ])

    assert [%{node_key: "nodekey:aa", active_until: ^at}] = state.keys
  end

  test "updated clears the last update failure a success supersedes" do
    state =
      NodeReducer.reduce([
        event("enrolled", %{"name" => "n1", "head_node_id" => "hn-1"}),
        event("update_failed", %{"from" => "0.1.0", "to" => "0.2.0", "reason" => "hash mismatch"}),
        event("updated", %{"from" => "0.1.0", "to" => "0.2.0"})
      ])

    assert state.version == "0.2.0"
    assert state.last_update_failure == nil
  end

  test "an unknown kind is ignored, so a newer deploy's stream does not break an older reader" do
    state =
      NodeReducer.reduce([
        event("enrolled", %{"name" => "n1", "head_node_id" => "hn-1"}),
        event("teleported", %{})
      ])

    assert state.status == :active
  end
end
