defmodule Sixnet.Overlay.EnrollmentLedgerTest do
  use Sixnet.DataCase, async: true

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.Ledger.ParityCase

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentMaterial

  register_parity!(:overlay_enrollments)

  setup do
    scope = workos_user_org_scope_fixture()
    %{scope: scope}
  end

  test "minting an enrollment writes the record in state :minting", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:a"})

    assert enrollment.state == :minting
    assert enrollment.nonce_hash == "sha256:a"
    assert enrollment.organization_id == scope.network_id
    assert enrollment.user_id == scope.id
    assert_dense_seq(EnrollmentEvent.ledger_spec(), enrollment.id)
  end

  test "a mint carries the machine label on to the row", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{
        user_id: scope.id,
        machine_label: "harbor",
        nonce_hash: "sha256:#{System.unique_integer([:positive])}"
      })

    assert enrollment.machine_label == "harbor"
  end

  test "the projection matches the replayed stream through the whole walk", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{
        user_id: scope.id,
        nonce_hash: "sha256:b",
        machine_label: "harbor"
      })

    {:ok, enrollment} = Overlay.issue_enrollment(scope, enrollment, "pk-1", DateTime.utc_now())

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    {:ok, enrollment} =
      Overlay.register_enrollment(scope, enrollment, %{
        node_id: node.id,
        node_key: "nodekey:aa",
        machine_key: "mkey:bb",
        head_node_id: "hn-1"
      })

    {:ok, _enrollment} = Overlay.exchange_enrollment(scope, enrollment)

    replayed = Ledger.replay(EnrollmentEvent.ledger_spec(), enrollment.id)
    row = Repo.get!(Enrollment, enrollment.id)

    assert_parity(replayed, row, [
      :state,
      :organization_id,
      :user_id,
      :nonce_hash,
      :machine_label,
      :preauth_key_id,
      :preauth_expires_at,
      :node_id,
      :node_key,
      :machine_key,
      :head_node_id
    ])

    # `nil == nil` is not parity. Every field above carries a value the stream
    # had to put there.
    assert row.state == :exchanged
    assert row.preauth_key_id == "pk-1"
    assert %DateTime{} = row.preauth_expires_at
    assert row.node_id == node.id
    assert row.machine_key == "mkey:bb"
    assert row.machine_label == "harbor"
  end

  test "a computer's mark is projected from the minting fact, as the subject is",
       %{scope: scope} do
    computer_id = UUIDv7.generate()

    {:ok, machine} =
      Sixnet.Subjects.put(%{
        id: UUIDv7.generate(),
        kind: "machine",
        label: "computer-#{System.unique_integer([:positive])}",
        organization_id: scope.network_id,
        computer_id: computer_id
      })

    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{
        machine_id: machine.id,
        computer_id: computer_id,
        nonce_hash: "sha256:#{System.unique_integer([:positive])}"
      })

    row = Repo.get!(Enrollment, enrollment.id)
    replayed = Ledger.replay(EnrollmentEvent.ledger_spec(), enrollment.id)

    assert_parity(replayed, row, [:machine_id, :computer_id])
    assert row.computer_id == computer_id

    # A rebuild writes it back from the stream alone.
    Repo.update_all(from(e in Enrollment, where: e.id == ^enrollment.id), set: [computer_id: nil])

    {:ok, _rebuilt} =
      Ledger.rebuild(EnrollmentEvent.ledger_spec(), enrollment.id,
        organization_id: scope.network_id
      )

    assert Repo.get!(Enrollment, enrollment.id).computer_id == computer_id
  end

  test "a terminal enrollment absorbs a straggling registration", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:term"})

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    {:ok, enrollment} =
      Overlay.register_enrollment(scope, enrollment, %{
        node_id: node.id,
        node_key: "nodekey:aa",
        machine_key: "mkey:bb",
        head_node_id: "hn-1"
      })

    {:ok, _enrollment} =
      Overlay.compromise_enrollment(scope, enrollment, "second node presented the same key id")

    # The head retries its callback with a different node. The event is still
    # recorded — it is evidence — but it moves nothing.
    {:ok, projected} =
      Overlay.register_enrollment(scope, enrollment, %{
        node_id: node.id,
        node_key: "nodekey:zz",
        machine_key: "mkey:zz",
        head_node_id: "hn-2"
      })

    assert projected.state == :compromised
    assert projected.node_key == "nodekey:aa"
    assert projected.head_node_id == "hn-1"
    assert_dense_seq(EnrollmentEvent.ledger_spec(), enrollment.id)
  end

  test "a compromise carries the key that was presented instead", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:eviden"})

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n1",
        user_id: scope.id,
        head_node_id: head_node_id()
      })

    {:ok, enrollment} =
      Overlay.register_enrollment(scope, enrollment, %{
        node_id: node.id,
        node_key: "nodekey:aa",
        machine_key: "mkey:bb",
        head_node_id: "hn-1"
      })

    {:ok, projected} =
      Overlay.compromise_enrollment(
        scope,
        enrollment,
        "second node presented the same key id",
        "nodekey:EVIL"
      )

    assert projected.state == :compromised
    # The binding already recorded is kept; the evidence is in the event.
    assert projected.node_key == "nodekey:aa"

    event =
      EnrollmentEvent.ledger_spec()
      |> Ledger.stream(enrollment.id)
      |> List.last()

    assert event.kind == "compromised"
    assert event.payload["presented_node_key"] == "nodekey:EVIL"
  end

  test "a pre-auth key id names at most one enrollment", %{scope: scope} do
    {:ok, first} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:c"})

    {:ok, second} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:d"})

    {:ok, _first} = Overlay.issue_enrollment(scope, first, "pk-shared", DateTime.utc_now())

    assert {:error, %Ecto.Changeset{} = changeset} =
             Overlay.issue_enrollment(scope, second, "pk-shared", DateTime.utc_now())

    assert "has already been taken" in errors_on(changeset).preauth_key_id

    # Refused whole: the event rolled back with the row it described.
    assert [%{kind: "minting"}] = Ledger.stream(EnrollmentEvent.ledger_spec(), second.id)
  end

  test "an enrollment is found by its pre-auth key id, in its own org only", %{scope: scope} do
    other = workos_user_org_scope_fixture()

    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:lookup"})

    {:ok, _enrollment} =
      Overlay.issue_enrollment(scope, enrollment, "pk-look", DateTime.utc_now())

    assert %Enrollment{id: id} = Overlay.get_enrollment_by_preauth_key_id(scope, "pk-look")
    assert id == enrollment.id

    # A pre-auth key id is a bearer token for a tenant: another org's scope
    # gets nil, not somebody else's enrollment.
    refute Overlay.get_enrollment_by_preauth_key_id(other, "pk-look")
    refute Overlay.get_enrollment_by_preauth_key_id(scope, "pk-nope")
  end

  test "a nonce hash names at most one enrollment", %{scope: scope} do
    {:ok, _first} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:same"})

    assert {:error, %Ecto.Changeset{} = changeset} =
             Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:same"})

    assert "has already been taken" in errors_on(changeset).nonce_hash
  end

  test "an enrollment must have exactly one subject", %{scope: scope} do
    assert {:error, %Ecto.Changeset{} = changeset} =
             Overlay.mint_enrollment(scope, %{nonce_hash: "sha256:none"})

    assert changeset.errors != []

    # The changeset carries the check so the writer reads a two-tuple; the
    # database is what actually refuses, and it refuses a bare insert too.
    assert_raise Ecto.ConstraintError, ~r/enrollments_exactly_one_subject/, fn ->
      Repo.insert!(%Enrollment{
        organization_id: scope.network_id,
        nonce_hash: "sha256:orphan",
        state: :minting
      })
    end

    machine = machine_fixture()

    assert_raise Ecto.ConstraintError, ~r/enrollments_exactly_one_subject/, fn ->
      Repo.insert!(%Enrollment{
        organization_id: scope.network_id,
        nonce_hash: "sha256:two",
        state: :minting,
        user_id: scope.id,
        machine_id: machine.id
      })
    end
  end

  test "material is stored encrypted and read back on retry", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:e"})

    material = %{"runtime_token" => "rt-abc", "node_credential" => "nc-def"}

    assert {:ok, %DateTime{} = expires_at} =
             Overlay.store_enrollment_material(enrollment, material)

    # The store hands back when the secret dies and nothing else. A caller
    # given the row is a caller holding plaintext it never asked for, in a
    # struct that leaks the moment somebody inspects the tuple it came in.
    assert :binary.match(inspect(expires_at), "rt-abc") == :nomatch
    assert :binary.match(inspect(expires_at), "nc-def") == :nomatch

    assert {:ok, ^material} = Overlay.fetch_enrollment_material(enrollment)

    # The ciphertext column really is ciphertext: the plaintext must not appear
    # in the raw row.
    %{rows: [[raw]]} =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT ciphertext FROM enrollment_material WHERE enrollment_id = $1",
        [Ecto.UUID.dump!(enrollment.id)]
      )

    assert :binary.match(raw, "rt-abc") == :nomatch
    assert :binary.match(raw, "nc-def") == :nomatch
  end

  test "material past its hour is refused and swept, and is not in the ledger", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:g"})

    {:ok, %DateTime{}} =
      Overlay.store_enrollment_material(enrollment, %{"runtime_token" => "rt-old"})

    later = DateTime.add(DateTime.utc_now(), 2, :hour)

    # Refused before the sweeper reaches it: the TTL is the secret's, not the
    # sweep schedule's.
    assert {:error, :expired} = Overlay.fetch_enrollment_material(enrollment, later)

    assert {1, nil} = Overlay.sweep_enrollment_material(later)
    assert {:error, :not_found} = Overlay.fetch_enrollment_material(enrollment)
    refute Repo.get_by(EnrollmentMaterial, enrollment_id: enrollment.id)

    # Secret material never entered the stream, so a rebuild cannot put it
    # back — and does not need to.
    for event <- Ledger.stream(EnrollmentEvent.ledger_spec(), enrollment.id) do
      refute Map.has_key?(event.payload, "runtime_token")
      refute Map.has_key?(event.payload, "node_credential")
    end
  end

  test "enrollment_events' FK to enrollments is deferred, and the database still enforces it",
       %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:h"})

    # Deferred means an event for an enrollment that does not exist is accepted
    # by the INSERT — that is what lets `minting` precede the row its own
    # projection writes. `SET CONSTRAINTS ALL IMMEDIATE` is the commit's check,
    # brought forward to where a test can see it.
    Repo.insert!(%EnrollmentEvent{
      enrollment_id: UUIDv7.generate(),
      organization_id: scope.network_id,
      seq: 1,
      org_seq: 9_999,
      kind: "minting",
      payload: %{},
      occurred_at: DateTime.utc_now()
    })

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation} = detail}} =
             Repo.query("SET CONSTRAINTS ALL IMMEDIATE")

    assert detail.constraint == "enrollment_events_enrollment_id_fkey"

    # The real enrollment's own stream is untouched by the probe above.
    assert_dense_seq(EnrollmentEvent.ledger_spec(), enrollment.id)
  end

  test "enrollment_events refuse UPDATE and DELETE", %{scope: scope} do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:f"})

    [event | _rest] = Ledger.stream(EnrollmentEvent.ledger_spec(), enrollment.id)

    assert_append_only(EnrollmentEvent, event.id)
  end

  # `nodes.head_node_id` is UNIQUE installation-wide. A literal shared by two
  # async test files is two sandboxed transactions queueing on one index entry
  # — a deadlock nobody can read off the failure — so every id here is minted.
  defp head_node_id, do: "hn-#{System.unique_integer([:positive])}"
end
