defmodule Sixnet.Overlay.EnrollmentReducerTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.EnrollmentReducer

  defp event(kind, payload \\ %{}, at \\ ~U[2026-08-28 10:00:00.000000Z]) do
    %{kind: kind, payload: payload, occurred_at: at}
  end

  test "an empty stream folds to the state before anything was minted" do
    state = EnrollmentReducer.reduce([])

    assert state == EnrollmentReducer.initial()
    assert state.state == nil
    assert state.preauth_key_id == nil
    assert state.node_id == nil
  end

  test "minting names the organization and the one subject the enrollment is for" do
    state =
      EnrollmentReducer.reduce([
        event("minting", %{
          "nonce_hash" => "sha256:n",
          "organization_id" => "org-1",
          "user_id" => "u-1"
        })
      ])

    assert state.state == :minting
    assert state.nonce_hash == "sha256:n"
    assert state.organization_id == "org-1"
    assert state.user_id == "u-1"
    assert state.machine_id == nil
    assert state.case_runtime_id == nil
  end

  test "minting carries the machine label a person's client gave" do
    state =
      EnrollmentReducer.reduce([
        event("minting", %{
          "nonce_hash" => "sha256:x",
          "organization_id" => "org",
          "user_id" => "user",
          "machine_label" => "harbor"
        })
      ])

    assert state.machine_label == "harbor"
  end

  test "a minting with no label folds to nil, as every older enrollment did" do
    state =
      EnrollmentReducer.reduce([
        event("minting", %{
          "nonce_hash" => "sha256:x",
          "organization_id" => "org",
          "user_id" => "user"
        })
      ])

    assert state.machine_label == nil
  end

  test "the happy path walks minting → issued → registered → exchanged" do
    state =
      EnrollmentReducer.reduce([
        event("minting", %{"nonce_hash" => "sha256:n"}),
        event("issued", %{"preauth_key_id" => "pk-1", "expires_at" => "2026-08-28T10:10:00Z"}),
        event("registered", %{
          "node_id" => "nd-1",
          "node_key" => "nodekey:aa",
          "machine_key" => "mkey:bb",
          "head_node_id" => "hn-1"
        }),
        event("exchanged", %{})
      ])

    assert state.state == :exchanged
    assert state.preauth_key_id == "pk-1"
    # jsonb has no timestamp: the payload carries a string and the fold hands
    # back the DateTime the projection will write, or the two disagree on type.
    assert state.preauth_expires_at == ~U[2026-08-28 10:10:00Z]
    assert state.node_id == "nd-1"
    assert state.node_key == "nodekey:aa"
    assert state.machine_key == "mkey:bb"
    assert state.head_node_id == "hn-1"
  end

  test "expired and refused are terminal and carry a reason" do
    assert EnrollmentReducer.reduce([event("minting"), event("expired", %{"reason" => "ttl"})]).state ==
             :expired

    refused =
      EnrollmentReducer.reduce([event("minting"), event("refused", %{"reason" => "unknown key"})])

    assert refused.state == :refused
    assert refused.reason == "unknown key"
  end

  test "compromised is terminal and records what was presented instead" do
    state =
      EnrollmentReducer.reduce([
        event("minting"),
        event("issued", %{"preauth_key_id" => "pk-1"}),
        event("registered", %{"node_id" => "nd-1", "node_key" => "nodekey:aa"}),
        event("compromised", %{
          "reason" => "second node presented the same key id",
          "presented_node_key" => "nodekey:zz"
        })
      ])

    assert state.state == :compromised
    assert state.reason =~ "second node"
    # The binding that was already recorded is NOT overwritten: the enrollment
    # remembers which node it really bound to.
    assert state.node_key == "nodekey:aa"
  end

  test "a re-registration before exchange overwrites head_node_id and nothing else" do
    # The head allocates head_node_id before the callback and reuses it on
    # retry, but a failed head transaction may re-run with a new one. Accepted
    # only while `registered` and not yet `exchanged` (design §4).
    state =
      EnrollmentReducer.reduce([
        event("minting"),
        event("issued", %{"preauth_key_id" => "pk-1"}),
        event("registered", %{
          "node_id" => "nd-1",
          "node_key" => "nodekey:aa",
          "machine_key" => "mkey:bb",
          "head_node_id" => "hn-1"
        }),
        event("registered", %{
          "node_id" => "nd-1",
          "node_key" => "nodekey:aa",
          "machine_key" => "mkey:bb",
          "head_node_id" => "hn-2"
        })
      ])

    assert state.state == :registered
    assert state.head_node_id == "hn-2"
    assert state.node_id == "nd-1"
  end

  # The other half of "accepted only while registered and not yet exchanged":
  # a terminal state absorbs. A straggler `registered` after the exchange, or
  # after the enrollment was declared compromised, must not rebind it.
  for terminal <- ~w(exchanged expired refused compromised) do
    test "#{terminal} absorbs a straggling registration" do
      state =
        EnrollmentReducer.reduce([
          event("minting"),
          event("issued", %{"preauth_key_id" => "pk-1"}),
          event("registered", %{"node_id" => "nd-1", "node_key" => "nodekey:aa"}),
          event(unquote(terminal), %{"reason" => "terminal"}),
          event("registered", %{"node_id" => "nd-2", "node_key" => "nodekey:zz"})
        ])

      assert state.state == String.to_existing_atom(unquote(terminal))
      assert state.node_id == "nd-1"
      assert state.node_key == "nodekey:aa"
    end
  end

  test "a compromised enrollment cannot be talked back into a good state" do
    state =
      EnrollmentReducer.reduce([
        event("minting"),
        event("compromised", %{"reason" => "second node presented the same key id"}),
        event("exchanged", %{}),
        event("refused", %{"reason" => "late"})
      ])

    assert state.state == :compromised
    assert state.reason == "second node presented the same key id"
  end

  test "an unknown kind is ignored" do
    assert EnrollmentReducer.reduce([event("minting"), event("teleported")]).state == :minting
  end
end
