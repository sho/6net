defmodule Sixnet.Overlay.EnrollmentCreateTest do
  @moduledoc """
  Minting an enrollment and issuing its pre-auth key — for a case runtime, and
  for a machine.

  The head mints on every call and offers no key by which to ask for the same
  one twice (`Sixnet.Overlay.Head.Client`), so Sixnet owns the
  idempotency and owns it in three steps: append `minting`, call the head,
  append `issued`. Every test below is about one of the seams between them —
  what is written before the network call, what survives a head that refuses,
  and what happens when the enrollment moves underneath a call that is still
  in flight.

  The other half is what is NOT written. The pre-auth key and the nonce are
  handed to the Builder once and stored nowhere: the key id is a projection
  column, the nonce is a sha256, and neither secret is anywhere a ledger or an
  `inspect/1` can reach.

  `create_for_machine/2` is the same three steps for a different subject, and
  the last describe below is about the one thing it deliberately does NOT do:
  supersede. A case runtime is commissioned once and joins once; a machine —
  the gateway above all — re-enrols legitimately, and ending an enrollment an
  operator is holding in a terminal, seconds before booting the container it
  belongs to, is the failure that would buy.
  """

  use Sixnet.DataCase, async: true

  # A head that refuses is a warning by design; three tests here provoke one.
  @moduletag :capture_log

  import Ecto.Query
  import ExUnit.CaptureLog
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Head.Client

  setup do
    scope = overlay_scope_fixture()

    %{scope: scope, runtime: case_runtime_fixture(scope)}
  end

  # A fresh key id per call, because the head mints a fresh key per call and
  # `enrollments.preauth_key_id` is unique installation-wide. A stub that
  # answered the same id twice would be testing that constraint by accident.
  defp mints do
    Req.Test.stub(Client, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/api/v1/preauthkey"
      ordinal = System.unique_integer([:positive, :monotonic])

      Req.Test.json(conn, %{
        "preAuthKey" => %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
      })
    end)
  end

  # The same stub, with the body it was POSTed sent back to the test process.
  # What a mint ASKED the head for is not visible in what it got back, and
  # `ephemeral` is decided per subject rather than per call site.
  defp mints_reporting_body do
    test = self()

    Req.Test.stub(Client, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      ordinal = System.unique_integer([:positive, :monotonic])
      send(test, {:minted, Jason.decode!(raw)})

      Req.Test.json(conn, %{
        "preAuthKey" => %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
      })
    end)
  end

  defp events(%Enrollment{id: id}) do
    Repo.all(from(event in EnrollmentEvent, where: event.enrollment_id == ^id, order_by: :seq))
  end

  describe "create_for_runtime/2" do
    test "mints, calls the head, and lands in issued carrying the key id", ctx do
      mints()

      assert {:ok, %{enrollment: enrollment, preauth_key: key, nonce: nonce}} =
               EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert enrollment.state == :issued
      assert enrollment.preauth_key_id =~ "pak-"
      assert enrollment.case_runtime_id == ctx.runtime.id
      assert enrollment.organization_id == ctx.scope.network_id
      assert key =~ "hskey-auth-"
      assert enrollment.nonce_hash == EnrollmentFlow.hash(nonce)

      # Ten minutes, master §2.3, and the same window the head was asked for.
      assert_in_delta DateTime.diff(enrollment.preauth_expires_at, DateTime.utc_now()), 600, 5

      assert ["minting", "issued"] = Enum.map(events(enrollment), & &1.kind)
    end

    test "a case runtime's key mints an ephemeral node", ctx do
      mints_reporting_body()

      assert {:ok, _minted} = EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      # The head deletes an ephemeral node once it has been offline longer than
      # its `ephemeral.inactivity_timeout`, and a case node is exactly what it
      # should forget: the case ends, the sandbox goes, nothing rejoins.
      assert_received {:minted, %{"ephemeral" => true}}
    end

    test "the nonce is 32 random bytes, and the row holds only its hash", ctx do
      mints()

      {:ok, %{enrollment: enrollment, nonce: nonce}} =
        EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert {:ok, raw} = Base.url_decode64(nonce, padding: false)
      assert byte_size(raw) == 32
      assert enrollment.nonce_hash == EnrollmentFlow.hash(nonce)
      assert enrollment.nonce_hash == Base.encode16(:crypto.hash(:sha256, nonce), case: :lower)
    end

    test "two enrollments never share a nonce", ctx do
      mints()

      {:ok, first} = EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      {:ok, second} =
        EnrollmentFlow.create_for_runtime(ctx.scope, case_runtime_fixture(ctx.scope))

      refute first.nonce == second.nonce
      refute first.enrollment.nonce_hash == second.enrollment.nonce_hash
    end

    test "neither the pre-auth key nor the nonce is persisted anywhere", ctx do
      mints()

      {:ok, %{enrollment: enrollment, preauth_key: key, nonce: nonce}} =
        EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      stream = enrollment |> events() |> Enum.map(& &1.payload) |> Jason.encode!()

      refute stream =~ key
      refute stream =~ nonce
      refute inspect(Repo.reload!(enrollment)) =~ key
      refute inspect(Repo.reload!(enrollment)) =~ nonce
    end

    test "a runtime in another organization is refused before anything is minted", ctx do
      # An ordinary org scope, deliberately not `overlay_scope_fixture/1`: the
      # refusal happens before any address is needed, and a SECOND prefix
      # allocation inside a test that already holds the installation-wide
      # `overlay:prefix` lock reaches the system organization after it — the
      # lock-order inversion `Sixnet.OverlayFixtures` exists to keep out.
      other = case_runtime_fixture(workos_user_org_scope_fixture())

      assert {:error, :subject_not_in_organization} =
               EnrollmentFlow.create_for_runtime(ctx.scope, other)

      assert Repo.aggregate(Enrollment, :count) == 0
      assert Repo.aggregate(EnrollmentEvent, :count) == 0
    end
  end

  describe "create_for_runtime/2 when the head will not answer" do
    test "a refusal leaves the enrollment in minting, for the sweeper", ctx do
      Req.Test.stub(Client, fn conn -> Plug.Conn.send_resp(conn, 503, "no") end)

      assert {:error, :head_unavailable} =
               EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert %Enrollment{state: :minting, preauth_key_id: nil} =
               enrollment = Repo.one!(Enrollment)

      assert ["minting"] = Enum.map(events(enrollment), & &1.kind)
    end

    test "an unreachable head is the same answer, and the same record", ctx do
      Req.Test.stub(Client, &Req.Test.transport_error(&1, :econnrefused))

      assert {:error, :head_unavailable} =
               EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert %Enrollment{state: :minting} = Repo.one!(Enrollment)
    end

    test "a 200 carrying no key is a refusal too", ctx do
      Req.Test.stub(Client, fn conn -> Req.Test.json(conn, %{}) end)

      assert {:error, :head_unavailable} =
               EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert %Enrollment{state: :minting} = Repo.one!(Enrollment)
    end

    test "a 2xx we could not read is logged as a shape, never as a key", ctx do
      # A head that renamed the field, and did it while still handing us a live
      # pre-auth key. The refusal is logged — that is how an operator finds out
      # the head has moved — so the key must not be in it.
      Req.Test.stub(Client, fn conn ->
        Req.Test.json(conn, %{
          "preAuthKey" => %{"id" => "pak-1", "secret" => "hskey-auth-leaked"}
        })
      end)

      log =
        capture_log(fn ->
          assert {:error, :head_unavailable} =
                   EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)
        end)

      refute log =~ "hskey-auth-leaked"
      assert log =~ "unexpected_body"
      assert log =~ "preAuthKey.secret"
    end
  end

  describe "create_for_runtime/2 and the expiry it writes down" do
    test "the head is told the same instant the enrollment records", ctx do
      test_pid = self()

      Req.Test.stub(Client, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:asked_for, Jason.decode!(body)["expiration"]})
        Req.Test.json(conn, %{"preAuthKey" => %{"id" => "pak-x", "key" => "hskey-auth-x"}})
      end)

      assert {:ok, %{enrollment: enrollment}} =
               EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert_received {:asked_for, asked_for}
      assert {:ok, asked_for, _offset} = DateTime.from_iso8601(asked_for)

      # One instant, computed once. Two clock reads a network call apart would
      # leave the row promising a window the head never agreed to.
      assert DateTime.compare(enrollment.preauth_expires_at, asked_for) == :eq
    end

    test "the head's own expiry wins when it is the earlier one", ctx do
      head_expiry = DateTime.add(DateTime.utc_now(), 60, :second)

      Req.Test.stub(Client, fn conn ->
        Req.Test.json(conn, %{
          "preAuthKey" => %{
            "id" => "pak-short",
            "key" => "hskey-auth-short",
            "expiration" => DateTime.to_iso8601(head_expiry)
          }
        })
      end)

      assert {:ok, %{enrollment: enrollment}} =
               EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      # The head is the thing that stops honouring the key, so a shorter answer
      # from it is the true expiry — and the sweeper must not wait past it.
      assert DateTime.compare(enrollment.preauth_expires_at, head_expiry) == :eq
    end

    test "a head that would honour the key for longer does not extend ours", ctx do
      Req.Test.stub(Client, fn conn ->
        Req.Test.json(conn, %{
          "preAuthKey" => %{
            "id" => "pak-long",
            "key" => "hskey-auth-long",
            "expiration" =>
              DateTime.utc_now()
              |> DateTime.add(3600, :second)
              |> DateTime.to_iso8601()
          }
        })
      end)

      assert {:ok, %{enrollment: enrollment}} =
               EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert_in_delta DateTime.diff(enrollment.preauth_expires_at, DateTime.utc_now()), 600, 5
    end
  end

  describe "one live enrollment per runtime" do
    test "a live enrollment for the same runtime is superseded, key and all", ctx do
      test_pid = self()

      Req.Test.stub(Client, fn conn ->
        case conn.method do
          "POST" ->
            ordinal = System.unique_integer([:positive, :monotonic])

            Req.Test.json(conn, %{
              "preAuthKey" => %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
            })

          "DELETE" ->
            send(test_pid, {:withdrew, conn.query_string})
            Plug.Conn.send_resp(conn, 200, "{}")
        end
      end)

      {:ok, %{enrollment: first}} = EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert {:ok, %{enrollment: second}} =
               EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      superseded = Repo.reload!(first)
      assert superseded.state == :expired
      assert superseded.reason == "superseded by a new mint"
      assert second.state == :issued

      # The key the superseded enrollment was holding is a live credential
      # until somebody takes it back, and we hold the id.
      assert_received {:withdrew, query}
      assert query == "id=#{first.preauth_key_id}"
    end

    test "a mint that never finished is superseded too", ctx do
      Req.Test.stub(Client, fn conn -> Plug.Conn.send_resp(conn, 503, "no") end)

      assert {:error, :head_unavailable} =
               EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      stranded = Repo.one!(Enrollment)
      assert stranded.state == :minting

      mints()

      assert {:ok, %{enrollment: second}} =
               EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert Repo.reload!(stranded).state == :expired
      assert second.state == :issued
    end

    test "a runtime whose node has already joined is refused, not superseded", ctx do
      for state <- [:registered, :exchanged] do
        runtime = case_runtime_fixture(ctx.scope)
        joined = enrollment_fixture(ctx.scope, %{state: state, case_runtime_id: runtime.id})

        assert {:error, :runtime_already_enrolled} =
                 EnrollmentFlow.create_for_runtime(ctx.scope, runtime)

        # Untouched: its node is on the network holding material this call
        # could not revoke.
        assert Repo.reload!(joined).state == state
      end
    end

    test "another runtime's live enrollment is nobody else's business", ctx do
      mints()

      {:ok, %{enrollment: other}} = EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert {:ok, _minted} =
               EnrollmentFlow.create_for_runtime(ctx.scope, case_runtime_fixture(ctx.scope))

      assert Repo.reload!(other).state == :issued
    end

    test "the index refuses a second live enrollment as a changeset, not a raise", ctx do
      # What covers the race the supersede above cannot: two mints for one
      # runtime both read an empty set and both write.
      # `enrollments_one_live_per_runtime` is what makes the second one lose,
      # and `Sixnet.Overlay.Enrollment.changeset/2` names it — so the loser
      # gets an error it can read rather than a `Postgrex.Error` out of the
      # projection, in the middle of a ledger append.
      {:ok, _first} =
        Overlay.mint_enrollment(ctx.scope, %{
          case_runtime_id: ctx.runtime.id,
          nonce_hash: "sha256:first"
        })

      assert {:error, %Ecto.Changeset{} = changeset} =
               Overlay.mint_enrollment(ctx.scope, %{
                 case_runtime_id: ctx.runtime.id,
                 nonce_hash: "sha256:second"
               })

      assert {"has already been taken", _detail} = changeset.errors[:case_runtime_id]

      # And the losing append is rolled back whole: one enrollment, one event.
      assert Repo.aggregate(Enrollment, :count) == 1
      assert Repo.aggregate(EnrollmentEvent, :count) == 1
    end

    test "an actor from another organization ends nothing on its way to refusal", ctx do
      mints()

      {:ok, %{enrollment: theirs}} = EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      intruder = workos_user_org_scope_fixture()

      assert {:error, :subject_not_in_organization} =
               EnrollmentFlow.create_for_runtime(intruder, ctx.runtime)

      # The tenancy check runs BEFORE the supersede, which is why this matters:
      # a refusal that had already expired the tenant's live enrollment would
      # be a cross-tenant write dressed up as an error.
      assert Repo.reload!(theirs).state == :issued
    end
  end

  describe "create_for_runtime/2 when the enrollment moves underneath it" do
    # The head call is deliberately outside the transaction, so the sweeper can
    # reach a `minting` enrollment while it is in flight. The guarded append is
    # what stops the answer landing on an enrollment that has already ended.
    test "an enrollment expired mid-call is not talked back into issued", ctx do
      test_pid = self()

      Req.Test.stub(Client, fn conn ->
        case conn.method do
          "POST" ->
            {:ok, _expired} =
              Overlay.expire_enrollment(ctx.scope, Repo.one!(Enrollment), "mint never completed")

            Req.Test.json(conn, %{"preAuthKey" => %{"id" => "pak-orphan", "key" => "hskey-x"}})

          "DELETE" ->
            send(test_pid, {:deleted, conn.query_string})
            Plug.Conn.send_resp(conn, 200, "{}")
        end
      end)

      assert {:error, :not_minting} = EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)

      assert %Enrollment{state: :expired, preauth_key_id: nil} = Repo.one!(Enrollment)

      # The key the head did mint has nothing left to admit, so it is withdrawn
      # rather than left to its own ten-minute expiry.
      assert_received {:deleted, "id=pak-orphan"}
    end
  end

  describe "create_for_machine/2" do
    test "a stale struct cannot mint an enrollment for a deleted machine", ctx do
      mints_reporting_body()
      machine = machine_fixture(%{organization: network_of(ctx.scope)})
      assert {:ok, _} = Sixnet.Overlay.remove_machine(ctx.scope, machine)
      assert is_nil(machine.removed_at)

      assert {:error, :subject_not_in_organization} =
               EnrollmentFlow.create_for_machine(ctx.scope, machine)

      refute_received {:minted, _}
      assert Repo.aggregate(Enrollment, :count) == 0
      assert Repo.aggregate(EnrollmentEvent, :count) == 0
    end

    test "mints, calls the head, and lands in issued carrying the key id", ctx do
      mints()
      machine = machine_fixture(%{organization: network_of(ctx.scope)})

      assert {:ok, %{enrollment: enrollment, preauth_key: key, nonce: nonce}} =
               EnrollmentFlow.create_for_machine(ctx.scope, machine)

      assert enrollment.state == :issued
      assert enrollment.machine_id == machine.id
      assert enrollment.case_runtime_id == nil
      assert enrollment.organization_id == ctx.scope.network_id
      assert enrollment.preauth_key_id =~ "pak-"
      assert key =~ "hskey-auth-"
      assert enrollment.nonce_hash == EnrollmentFlow.hash(nonce)

      # Ten minutes, master §2.3 — the same window a runtime's key gets, and
      # the window the gateway's boot has to happen inside.
      assert_in_delta DateTime.diff(enrollment.preauth_expires_at, DateTime.utc_now()), 600, 5

      assert ["minting", "issued"] = Enum.map(events(enrollment), & &1.kind)
    end

    test "a machine's key mints a node the head keeps", ctx do
      mints_reporting_body()
      machine = machine_fixture(%{organization: network_of(ctx.scope)})

      assert {:ok, _minted} = EnrollmentFlow.create_for_machine(ctx.scope, machine)

      # Never ephemeral. A machine keeps its identity on the head across an
      # outage of any length: the head deletes an ephemeral node that stays
      # offline past its inactivity timeout, and a machine that comes back with
      # persisted node state then has no node to come back to.
      assert_received {:minted, %{"ephemeral" => false}}
    end

    test "neither the pre-auth key nor the nonce is persisted anywhere", ctx do
      mints()
      machine = machine_fixture(%{organization: network_of(ctx.scope)})

      {:ok, %{enrollment: enrollment, preauth_key: key, nonce: nonce}} =
        EnrollmentFlow.create_for_machine(ctx.scope, machine)

      stream = enrollment |> events() |> Enum.map(& &1.payload) |> Jason.encode!()

      refute stream =~ key
      refute stream =~ nonce
      refute inspect(Repo.reload!(enrollment)) =~ key
      refute inspect(Repo.reload!(enrollment)) =~ nonce
    end

    test "a machine in another organization is refused before anything is minted", ctx do
      other = machine_fixture(%{organization: network_of(workos_user_org_scope_fixture())})

      assert {:error, :subject_not_in_organization} =
               EnrollmentFlow.create_for_machine(ctx.scope, other)

      assert Repo.aggregate(Enrollment, :count) == 0
      assert Repo.aggregate(EnrollmentEvent, :count) == 0
    end

    test "a head that refuses leaves nothing open, because the next mint ends nothing", ctx do
      Req.Test.stub(Client, fn conn -> Plug.Conn.send_resp(conn, 503, "no") end)
      machine = machine_fixture(%{organization: network_of(ctx.scope)})

      assert {:error, :head_unavailable} = EnrollmentFlow.create_for_machine(ctx.scope, machine)

      ended = Repo.one!(Enrollment)
      assert ended.state == :expired
      assert ended.reason == "the mint failed"
      assert ended.machine_id == machine.id
      assert ended.preauth_key_id == nil
    end
  end

  describe "create_for_user/3" do
    test "mints a non-ephemeral key for a person's machine and records the label", ctx do
      mints_reporting_body()

      assert {:ok, %{enrollment: enrollment, preauth_key: key, nonce: nonce}} =
               EnrollmentFlow.create_for_user(ctx.scope, person_of(ctx.scope), "harbor")

      assert enrollment.state == :issued
      assert enrollment.user_id == ctx.scope.id
      assert enrollment.machine_label == "harbor"
      assert enrollment.organization_id == ctx.scope.network_id
      assert is_binary(key) and is_binary(nonce)

      # A person's machine is a machine: it keeps its node across an outage.
      assert_received {:minted, %{"ephemeral" => false}}
    end

    test "refuses a person who is not a member of the scope's organization", ctx do
      stranger = user_fixture()

      assert {:error, :subject_not_in_organization} =
               EnrollmentFlow.create_for_user(ctx.scope, stranger, "harbor")

      assert Repo.aggregate(Enrollment, :count) == 0
    end
  end

  describe "a machine is not superseded" do
    test "a second mint leaves the first one live, and withdraws no key", ctx do
      test_pid = self()

      Req.Test.stub(Client, fn conn ->
        case conn.method do
          "POST" ->
            ordinal = System.unique_integer([:positive, :monotonic])

            Req.Test.json(conn, %{
              "preAuthKey" => %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
            })

          "DELETE" ->
            send(test_pid, {:withdrew, conn.query_string})
            Plug.Conn.send_resp(conn, 200, "{}")
        end
      end)

      machine = machine_fixture(%{organization: network_of(ctx.scope)})

      {:ok, %{enrollment: first}} = EnrollmentFlow.create_for_machine(ctx.scope, machine)
      {:ok, %{enrollment: second}} = EnrollmentFlow.create_for_machine(ctx.scope, machine)

      # Both live, both single-use, both dead in ten minutes. The one presented
      # first is the one that binds; the other lapses on its own.
      assert Repo.reload!(first).state == :issued
      assert second.state == :issued
      refute first.id == second.id
      refute first.preauth_key_id == second.preauth_key_id

      refute_received {:withdrew, _query}
    end
  end
end
