defmodule Sixnet.Overlay.NodeLedgerTest do
  # Not async. A sandboxed test is one transaction, so it holds every
  # advisory lock it takes until it ends. A test here closes a key by rotation,
  # taking `overlay:derp_revocations`, and then revokes, taking `overlay:render`.
  # Production never takes them in that order. An async test that revokes a
  # keyed node takes them the other way round, and the two can deadlock.
  use Sixnet.DataCase, async: false

  import Sixnet.AccountsFixtures
  import Sixnet.Ledger.ParityCase
  import Sixnet.OverlayFixtures

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.RuntimeToken

  register_parity!(:overlay_nodes)

  setup do
    stub_head!()

    scope = workos_user_org_scope_fixture()
    %{scope: scope}
  end

  test "enrolling a node writes the row and the first event", %{scope: scope} do
    head = head_node_id()

    {:ok, node} =
      Overlay.enroll_node(scope, %{name: "n1", user_id: scope.id, head_node_id: head})

    assert node.status == :active
    assert node.name == "n1"
    assert node.head_node_id == head
    assert_dense_seq(NodeEvent.ledger_spec(), node.id)
  end

  test "the projection matches the replayed stream", %{scope: scope} do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id(),
        node_key: "nodekey:aa"
      })

    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:p"})

    {:ok, _node} = Overlay.issue_node_credential(scope, node, "sha256:beef")
    {:ok, _node} = Overlay.rename_node(scope, node, "laptop")
    {:ok, _node} = Overlay.rotate_node_key(scope, node, "nodekey:aa", "nodekey:bb")
    {:ok, _node} = Overlay.issue_runtime_token(scope, node, %{jti: "jti-a"})

    {:ok, _node} =
      Overlay.issue_runtime_token(scope, node, %{jti: "jti-b", enrollment_id: enrollment.id})

    # No entry point mints `updated` in S1 — the updater lands in S8 — so the
    # version half of the parity claim is driven through the ledger itself.
    {:ok, _appended, _node} =
      Ledger.append_now_projected(Repo, NodeEvent.ledger_spec(), node.id, scope, [
        %{kind: "updated", payload: %{"from" => "0.1.0", "to" => "0.2.0"}}
      ])

    # Revocation is a decision taken in a tenant the node has a place in, so
    # the node needs one before it can be taken away — see
    # `Sixnet.Overlay.revoke_node/4`.
    {:ok, _grant} = Overlay.grant_address(scope, node, network_of(scope))
    {:ok, _node} = Overlay.revoke_node(scope, node, network_of(scope), "test")

    replayed = Ledger.replay(NodeEvent.ledger_spec(), node.id)
    row = Repo.get!(Node, node.id)
    enrollment_id = enrollment.id

    assert_parity(replayed, row, [
      :name,
      :status,
      :head_node_id,
      :node_credential_hash,
      :version
    ])

    # `nil == nil` is not parity. Every field above carries a value the stream
    # had to put there.
    assert row.node_credential_hash == "sha256:beef"
    assert row.version == "0.2.0"

    # The key intervals are a projection of the same stream and are compared
    # the same way — the rows are not on `nodes`, so `assert_parity/3` cannot
    # reach them.
    stored =
      Repo.all(
        from key in NodeKey,
          where: key.node_id == ^node.id,
          order_by: key.active_from,
          select: %{
            node_key: key.node_key,
            active_from: key.active_from,
            active_until: key.active_until
          }
      )

    assert stored == Enum.map(replayed.keys, &Map.delete(&1, :closed_by))
    assert [%{node_key: "nodekey:aa"}, %{node_key: "nodekey:bb"}] = stored

    # So are the DERP revocations: one per closed interval, carrying the event
    # that closed it.
    revocations =
      Repo.all(
        from revocation in Sixnet.Overlay.DerpRevocation,
          where: revocation.node_id == ^node.id,
          order_by: revocation.seq,
          select: %{
            node_key: revocation.node_key,
            revoked_at: revocation.revoked_at,
            reason: revocation.reason
          }
      )

    assert revocations ==
             for(
               key <- replayed.keys,
               key.active_until,
               do: %{node_key: key.node_key, revoked_at: key.active_until, reason: key.closed_by}
             )

    refute Enum.any?(stored, &is_nil(&1.active_until))

    # The tokens are the third table this one stream writes, and are compared
    # the same way and for the same reason: `runtime_tokens` is a cache of
    # `node_events`, and a cache nobody proves is disposable is not disposable.
    tokens =
      Repo.all(
        from token in RuntimeToken,
          where: token.node_id == ^node.id,
          order_by: [asc: token.issued_at, asc: token.jti],
          select: %{
            jti: token.jti,
            enrollment_id: token.enrollment_id,
            case_runtime_id: token.case_runtime_id,
            issued_at: token.issued_at,
            revoked_at: token.revoked_at
          }
      )

    assert tokens == replayed.runtime_tokens
    assert [%{jti: "jti-a"}, %{jti: "jti-b", enrollment_id: ^enrollment_id}] = tokens
    refute Enum.any?(tokens, &is_nil(&1.revoked_at))
  end

  test "a backwards key interval is a changeset error, not a raw Postgrex error", %{scope: scope} do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id(),
        node_key: "nodekey:aa"
      })

    # A `key_expired` that claims to have happened before the key was ever
    # opened — a head with a skewed clock, or a backfill with the wrong
    # `occurred_at`. The tsrange the EXCLUDE constraint builds would refuse it
    # by raising, out of a projection whose contract is a two-tuple.
    earlier = DateTime.add(DateTime.utc_now(), -1, :hour)

    assert {:error, %Ecto.Changeset{} = changeset} =
             Ledger.append_now_projected(Repo, NodeEvent.ledger_spec(), node.id, scope, [
               %{
                 kind: "key_expired",
                 payload: %{"node_key" => "nodekey:aa"},
                 occurred_at: earlier
               }
             ])

    assert "must not precede active_from" in errors_on(changeset).active_until

    # Refused whole: the event rolled back with the interval it described.
    assert [%{kind: "enrolled"}, %{kind: "claimed"}] =
             Ledger.stream(NodeEvent.ledger_spec(), node.id)
  end

  test "node_events' FK to nodes is deferred, and the database still enforces it", %{scope: scope} do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    # Deferred means an event for a node that does not exist is accepted by the
    # INSERT — that is what lets `enrolled` precede the row its own projection
    # writes. `SET CONSTRAINTS ALL IMMEDIATE` is the commit's check, brought
    # forward to where a test can see it.
    Repo.insert!(%NodeEvent{
      node_id: UUIDv7.generate(),
      seq: 1,
      kind: "enrolled",
      payload: %{},
      occurred_at: DateTime.utc_now()
    })

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation} = detail}} =
             Repo.query("SET CONSTRAINTS ALL IMMEDIATE")

    assert detail.constraint == "node_events_node_id_fkey"

    # The real node's own stream is untouched by the probe above.
    assert_dense_seq(NodeEvent.ledger_spec(), node.id)
  end

  test "a rotation closes one key interval and opens the next", %{scope: scope} do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id(),
        node_key: "nodekey:aa"
      })

    {:ok, _node} = Overlay.rotate_node_key(scope, node, "nodekey:aa", "nodekey:bb")

    keys =
      Repo.all(from key in NodeKey, where: key.node_id == ^node.id, order_by: key.active_from)

    assert [
             %{node_key: "nodekey:aa", active_until: closed},
             %{node_key: "nodekey:bb", active_until: nil}
           ] = keys

    refute is_nil(closed)
  end

  test "the database refuses two live keys for one node", %{scope: scope} do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id(),
        node_key: "nodekey:aa"
      })

    assert_raise Ecto.ConstraintError, ~r/node_keys_no_overlapping_intervals/, fn ->
      Repo.insert!(%NodeKey{
        node_id: node.id,
        node_key: "nodekey:zz",
        active_from: DateTime.utc_now()
      })
    end
  end

  test "a node must have exactly one owner", %{scope: scope} do
    assert_raise Ecto.ConstraintError, ~r/nodes_exactly_one_owner/, fn ->
      Repo.insert!(%Node{name: "orphan", status: :active})
    end

    # The node aggregate only needs the machine's id; the fixture's own
    # organization is irrelevant to the owner CHECK being probed here.
    machine = machine_fixture()

    assert_raise Ecto.ConstraintError, ~r/nodes_exactly_one_owner/, fn ->
      Repo.insert!(%Node{
        name: "two-owners",
        status: :active,
        user_id: scope.id,
        machine_id: machine.id
      })
    end
  end

  test "a token is issued against the node and the enrollment that produced it", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:t"})

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    {:ok, _node} =
      Overlay.issue_runtime_token(scope, node, %{jti: "jti-1", enrollment_id: enrollment.id})

    assert [%{jti: "jti-1", revoked_at: nil, node_id: node_id}] = Repo.all(RuntimeToken)
    assert node_id == node.id
  end

  test "revoking the node revokes every token it holds", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:u"})

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    {:ok, _node} =
      Overlay.issue_runtime_token(scope, node, %{jti: "jti-2", enrollment_id: enrollment.id})

    {:ok, _grant} = Overlay.grant_address(scope, node, network_of(scope))
    {:ok, _node} = Overlay.revoke_node(scope, node, network_of(scope), "runtime ended")

    assert [%{jti: "jti-2", revoked_at: revoked_at}] = Repo.all(RuntimeToken)
    refute is_nil(revoked_at)
  end

  test "a jti names at most one token", %{scope: scope} do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    {:ok, _node} = Overlay.issue_runtime_token(scope, node, %{jti: "jti-3"})

    assert_raise Ecto.ConstraintError, ~r/runtime_tokens_jti_index/, fn ->
      Repo.insert!(%RuntimeToken{jti: "jti-3", node_id: node.id, issued_at: DateTime.utc_now()})
    end
  end

  test "a rebuild with a dangling reference refuses loudly rather than raising", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:w"})

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    {:ok, _node} =
      Overlay.issue_runtime_token(scope, node, %{jti: "jti-w", enrollment_id: enrollment.id})

    # The row's FK nilifies, but the STREAM still names the enrollment — and
    # the stream is the truth. Rewriting the projection from it now describes a
    # row the database will not accept.
    Repo.delete!(Repo.get!(Enrollment, enrollment.id))

    assert {:error, %Ecto.Changeset{} = changeset} =
             Ledger.rebuild(NodeEvent.ledger_spec(), node.id)

    assert "does not exist" in errors_on(changeset).enrollment_id
  end

  test "a token row survives an unrelated append", %{scope: scope} do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    {:ok, _node} = Overlay.issue_runtime_token(scope, node, %{jti: "jti-x"})

    assert [%{id: token_id}] = Repo.all(RuntimeToken)

    # A rename says nothing about tokens, and the projection rewrites all three
    # tables anyway. A token whose row is deleted and re-inserted on every
    # append is a token whose id nothing may reference.
    {:ok, _node} = Overlay.rename_node(scope, node, "laptop")

    assert [%{id: ^token_id, jti: "jti-x"}] = Repo.all(RuntimeToken)
  end

  test "a token row the stream does not name is deleted", %{scope: scope} do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    {:ok, _node} = Overlay.issue_runtime_token(scope, node, %{jti: "jti-y"})

    # A row no event ever produced — a hand-repair, or a `jti` the stream lost
    # in a rewrite. The projection is a cache of the stream and owns what is in
    # it.
    Repo.insert!(%RuntimeToken{jti: "stray", node_id: node.id, issued_at: DateTime.utc_now()})

    {:ok, _node} = Overlay.rename_node(scope, node, "laptop")

    assert [%{jti: "jti-y"}] = Repo.all(RuntimeToken)
  end

  test "node_events refuse UPDATE and DELETE", %{scope: scope} do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    [event | _rest] = Ledger.stream(NodeEvent.ledger_spec(), node.id)

    assert_append_only(NodeEvent, event.id)
  end

  # `nodes.head_node_id` is UNIQUE installation-wide. A literal shared by two
  # async test files is two sandboxed transactions queueing on one index entry
  # — a deadlock nobody can read off the failure — so every id here is minted.
  defp head_node_id, do: "hn-#{System.unique_integer([:positive])}"
end
