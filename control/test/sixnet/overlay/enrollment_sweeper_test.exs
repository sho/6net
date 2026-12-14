defmodule Sixnet.Overlay.EnrollmentSweeperTest do
  @moduledoc """
  The net under enrollment: the two ways an enrollment stops moving, and the
  secrets an exchange left behind.

  `Sixnet.Overlay.EnrollmentFlow.create_for_runtime/2` calls the head with
  no transaction open behind it, which is the only way to call it and also a
  crash window: a VM that dies there leaves a `minting` row with no key, and a
  head that answered after we died leaves a key nobody will ever present. An
  `issued` enrollment whose window closed is the same story a step later —
  a sandbox that never came back.

  Every test below moves the clock rather than the rows. `sweep/1` takes the
  instant it is sweeping at, exactly as `Enrollments.sweep_material/1` does, so
  a test says "three minutes from now" instead of reaching behind a projection
  to backdate a column the application would never have written.
  """

  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  # A head that will not withdraw a key is a warning by design.
  @moduletag :capture_log

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentSweeper
  alias Sixnet.Overlay.Head.Client

  setup do
    %{scope: overlay_scope_fixture()}
  end

  defp later(seconds), do: DateTime.add(DateTime.utc_now(), seconds, :second)
  defp earlier(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp reload(%Enrollment{id: id}), do: Repo.get!(Enrollment, id)

  # What a head registration does to an enrollment, through the context's own
  # door: a node, and the binding recorded against it.
  defp register(scope, %Enrollment{} = enrollment) do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        user_id: scope.id,
        name: "node-#{System.unique_integer([:positive])}",
        head_node_id: "hn-#{System.unique_integer([:positive])}"
      })

    {:ok, registered} =
      Overlay.register_enrollment(scope, enrollment, %{
        node_id: node.id,
        node_key: "nodekey:#{System.unique_integer([:positive])}",
        machine_key: "mkey:#{System.unique_integer([:positive])}",
        head_node_id: node.head_node_id
      })

    registered
  end

  # Answers every delete, and tells the test which key ids were withdrawn.
  defp withdraws do
    test_pid = self()

    Req.Test.stub(Client, fn conn ->
      assert conn.method == "DELETE"
      assert conn.request_path == "/api/v1/preauthkey"
      send(test_pid, {:withdrew, conn.query_string})
      Plug.Conn.send_resp(conn, 200, "{}")
    end)
  end

  describe "a mint that never completed" do
    test "past two minutes it is expired, and the reason says why", ctx do
      enrollment = enrollment_fixture(ctx.scope, %{state: :minting})

      assert {:ok, %{expired: 1}} = EnrollmentSweeper.sweep(later(121))

      swept = reload(enrollment)
      assert swept.state == :expired
      assert swept.reason == "mint never completed"
    end

    test "inside two minutes it is left alone — the head may still be answering",
         ctx do
      enrollment = enrollment_fixture(ctx.scope, %{state: :minting})

      assert {:ok, %{expired: 0}} = EnrollmentSweeper.sweep(later(119))
      assert reload(enrollment).state == :minting
    end
  end

  describe "an issued key nobody presented" do
    test "past its own expiry it is expired and the head key is withdrawn", ctx do
      withdraws()

      enrollment =
        enrollment_fixture(ctx.scope, %{
          state: :issued,
          preauth_key_id: "pak-stale",
          preauth_expires_at: earlier(1)
        })

      assert {:ok, %{expired: 1}} = EnrollmentSweeper.sweep()

      swept = reload(enrollment)
      assert swept.state == :expired
      assert swept.reason == "the pre-auth key expired"
      assert_received {:withdrew, "id=pak-stale"}
    end

    test "a key still inside its window is left alone", ctx do
      enrollment =
        enrollment_fixture(ctx.scope, %{state: :issued, preauth_expires_at: later(600)})

      assert {:ok, %{expired: 0}} = EnrollmentSweeper.sweep()
      assert reload(enrollment).state == :issued
      refute_received {:withdrew, _}
    end

    test "a head that will not withdraw does not hold the expiry back", ctx do
      Req.Test.stub(Client, fn conn -> Plug.Conn.send_resp(conn, 500, "no") end)

      enrollment =
        enrollment_fixture(ctx.scope, %{
          state: :issued,
          preauth_key_id: "pak-orphan",
          preauth_expires_at: earlier(1)
        })

      # The enrollment is dead either way, and the key dies at its own
      # ten-minute expiry. Leaving the row `issued` would only mean sweeping it
      # again for as long as the head stayed broken.
      assert {:ok, %{expired: 1}} = EnrollmentSweeper.sweep()
      assert reload(enrollment).state == :expired
    end

    test "the key is withdrawn only after the expiry has committed", ctx do
      test_pid = self()

      Req.Test.stub(Client, fn conn ->
        # Read the row the head is being asked about, from inside the answer.
        # The expiry is committed by now, which is the whole ordering claim:
        # a crash here leaves an orphaned key rather than a live enrollment
        # whose key nothing can present.
        [_, id] = String.split(conn.query_string, "=")
        send(test_pid, {:withdrew, id, Repo.get_by!(Enrollment, preauth_key_id: id).state})
        Plug.Conn.send_resp(conn, 200, "{}")
      end)

      _enrollment =
        enrollment_fixture(ctx.scope, %{
          state: :issued,
          preauth_key_id: "pak-ordered",
          preauth_expires_at: earlier(1)
        })

      assert {:ok, %{expired: 1}} = EnrollmentSweeper.sweep()
      assert_received {:withdrew, "pak-ordered", :expired}
    end

    test "an enrollment that registered under the guard keeps its key", ctx do
      test_pid = self()

      # Two due enrollments, oldest id first. Withdrawing the first one's key is
      # a head call outside every transaction, and this stub uses that window to
      # do what a real head registration would: bind the SECOND enrollment while
      # the pass is still walking towards it.
      first =
        enrollment_fixture(ctx.scope, %{
          state: :issued,
          preauth_key_id: "pak-first",
          preauth_expires_at: earlier(1)
        })

      second =
        enrollment_fixture(ctx.scope, %{
          state: :issued,
          preauth_key_id: "pak-second",
          preauth_expires_at: earlier(1)
        })

      Req.Test.stub(Client, fn conn ->
        send(test_pid, {:withdrew, conn.query_string})
        register(ctx.scope, second)
        Plug.Conn.send_resp(conn, 200, "{}")
      end)

      assert {:ok, %{expired: 1}} = EnrollmentSweeper.sweep()

      assert reload(first).state == :expired
      assert reload(second).state == :registered

      # And the key the joining node is holding is still live on the head. The
      # old order withdrew it before the guard ever ran.
      assert_received {:withdrew, "id=pak-first"}
      refute_received {:withdrew, "id=pak-second"}
    end

    test "a mint the head answered for under the guard keeps its fresh key", ctx do
      test_pid = self()

      # Two due rows, oldest id first, selected on the two different arms: the
      # first because its key lapsed, the second because it has been `minting`
      # for two minutes. Withdrawing the first one's key is a head call outside
      # every transaction, and this stub uses that window to do what
      # `create_for_runtime/2` does when a slow head finally answers.
      first =
        enrollment_fixture(ctx.scope, %{
          state: :issued,
          preauth_key_id: "pak-first",
          preauth_expires_at: earlier(1)
        })

      second = enrollment_fixture(ctx.scope, %{state: :minting})

      Req.Test.stub(Client, fn conn ->
        send(test_pid, {:withdrew, conn.query_string})

        if conn.query_string == "id=pak-first" do
          {:ok, _issued} =
            Overlay.issue_enrollment(ctx.scope, second, "pak-fresh", later(600))
        end

        Plug.Conn.send_resp(conn, 200, "{}")
      end)

      assert {:ok, %{expired: 1}} = EnrollmentSweeper.sweep(later(121))

      assert reload(first).state == :expired

      # The second row's STATE is one this worker sweeps, and it was selected a
      # moment ago — but on the minting arm, and it is not `minting` any more.
      # It is an enrollment with a ten-minute window that has barely started,
      # and the machine it was minted for is about to present its key.
      assert reload(second).state == :issued
      assert_received {:withdrew, "id=pak-first"}
      refute_received {:withdrew, "id=pak-fresh"}
    end

    test "a key the head has already forgotten is not an error", ctx do
      Req.Test.stub(Client, fn conn -> Plug.Conn.send_resp(conn, 404, "{}") end)

      enrollment =
        enrollment_fixture(ctx.scope, %{
          state: :issued,
          preauth_key_id: "pak-gone",
          preauth_expires_at: earlier(1)
        })

      assert {:ok, %{expired: 1}} = EnrollmentSweeper.sweep()
      assert reload(enrollment).state == :expired
    end
  end

  describe "what the sweep never touches" do
    test "a registered or exchanged enrollment is not the sweeper's business", ctx do
      for state <- [:registered, :exchanged] do
        enrollment =
          enrollment_fixture(ctx.scope, %{state: state, preauth_expires_at: earlier(1)})

        assert {:ok, %{expired: 0}} = EnrollmentSweeper.sweep(later(3600))
        assert reload(enrollment).state == state
      end
    end

    test "a second pass finds nothing left to do", ctx do
      _enrollment = enrollment_fixture(ctx.scope, %{state: :minting})

      assert {:ok, %{expired: 1}} = EnrollmentSweeper.sweep(later(121))
      assert {:ok, %{expired: 0}} = EnrollmentSweeper.sweep(later(121))
    end
  end

  describe "the material a finished exchange left behind" do
    test "expired material is purged and live material is kept", ctx do
      stale = enrollment_fixture(ctx.scope, %{state: :exchanged})
      live = enrollment_fixture(ctx.scope, %{state: :exchanged})

      # An hour old, so its own hour is up.
      {:ok, _at} =
        Overlay.store_enrollment_material(stale, %{"node_credential" => "x"}, earlier(3601))

      {:ok, _at} = Overlay.store_enrollment_material(live, %{"node_credential" => "y"}, later(0))

      assert {:ok, %{material_purged: 1}} = EnrollmentSweeper.sweep()

      assert {:error, :not_found} = Overlay.fetch_enrollment_material(stale)
      assert {:ok, %{"node_credential" => "y"}} = Overlay.fetch_enrollment_material(live)
    end
  end

  describe "the job" do
    test "runs on the overlay queue and reports :ok", ctx do
      _enrollment = enrollment_fixture(ctx.scope, %{state: :minting})

      assert :ok = perform_job(EnrollmentSweeper, %{})
      assert EnrollmentSweeper.__opts__() |> Keyword.fetch!(:queue) == :overlay
    end

    test "is armed — every minute, on the crontab" do
      crontab =
        :sixnet
        |> Application.fetch_env!(Oban)
        |> Keyword.fetch!(:plugins)
        |> Enum.find_value(fn
          {Oban.Plugins.Cron, opts} -> Keyword.fetch!(opts, :crontab)
          _plugin -> nil
        end)

      assert {"* * * * *", EnrollmentSweeper} in crontab
    end
  end
end
