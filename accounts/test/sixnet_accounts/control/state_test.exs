defmodule SixnetAccounts.Control.StateTest do
  @moduledoc "Whom we are talking to, and what stops everything."

  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Control
  alias SixnetAccounts.Control.Anchor
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Control.SweepWorker

  @other "0193a000-0000-7000-8000-000000000002"

  defp check_at_start(on?) do
    was = Application.fetch_env!(:sixnet_accounts, Control)
    Application.put_env(:sixnet_accounts, Control, Keyword.put(was, :check_at_start, on?))
    on_exit(fn -> Application.put_env(:sixnet_accounts, Control, was) end)
  end

  describe "the credential" do
    test "of the first start is remembered, without a call" do
      check_at_start(true)
      ControlStub.expect_silence()
      assert State.check_at_start() == :ignore
      assert State.get().tenant_id == ControlStub.tenant_id()
      refute State.paused?()
    end

    test "of another tenant sends nothing and pauses, at a later start" do
      assert State.admit() == :ok
      {_account, org} = networked!()
      ControlStub.configure(credential: "sixnet_#{@other}_a-good-secret")
      ControlStub.expect_silence()
      check_at_start(true)

      log = capture_log(fn -> State.check_at_start() end)
      assert log =~ "ALARM control_paused"
      refute log =~ "a-good-secret"
      assert State.get().paused_reason =~ "another tenant"
      assert State.get().tenant_id == ControlStub.tenant_id()

      assert Lanes.deliver(org.id) == :paused

      assert Repo.all(from(c in Command, select: {c.state, c.first_sent_at})) == [
               queued: nil,
               queued: nil
             ]

      assert ControlStub.calls() == []
    end

    test "of another tenant sends nothing and pauses, without a start in between" do
      assert State.admit() == :ok
      {_account, org} = networked!()
      ControlStub.configure(credential: "sixnet_#{@other}_secret")
      ControlStub.expect_silence()
      capture_log(fn -> assert Control.deliver([org.id]) == :taking_effect end)
      assert State.paused?()
      assert ControlStub.calls() == []
    end

    test "put right again does not resume by itself" do
      State.admit()
      ControlStub.configure(credential: "sixnet_#{@other}_secret")
      capture_log(fn -> State.admit() end)
      ControlStub.configure(credential: "sixnet_#{ControlStub.tenant_id()}_secret")
      assert {:error, {:paused, _reason}} = State.admit()
    end

    test "that is missing or malformed sends nothing and pauses" do
      ControlStub.expect_silence()

      for credential <- [
            nil,
            "",
            "sixnet_",
            "sixnet_x_y",
            "sixnet_#{@other}",
            "sixnet_#{@other}_",
            "bearer"
          ] do
        ControlStub.configure(credential: credential)
        Repo.delete_all(State)

        capture_log(fn ->
          assert {:error, {:paused, _}} = Client.call(%{method: :get, path: "/x"})
        end)

        assert State.get().tenant_id == nil
      end
    end

    test "with a new secret for the same tenant goes on" do
      State.admit()

      ControlStub.configure(
        credential: "sixnet_#{ControlStub.tenant_id()}_rotated_with_underscores"
      )

      assert State.admit() == :ok
    end
  end

  describe "while paused" do
    test "nothing is sent, and people can still sign in and make changes" do
      capture_log(fn -> State.pause("first") end)
      ControlStub.expect_silence()
      {_account, org} = networked!()

      assert capture_log(fn -> State.pause("second") end) == ""
      assert State.get().paused_reason == "first"
      assert Control.deliver([org.id]) == :taking_effect
      assert {:error, {:paused, "first"}} = Client.call(%{method: :get, path: "/networks/x"})

      assert {:error, {:paused, "first"}} =
               Client.call(%{method: :put, path: "/networks/x", key: "k"})

      assert Repo.aggregate(Command, :count) == 2
    end
  end

  describe "the events anchor" do
    @event %{
      "position" => 41,
      "network_id" => "0193a000-0000-7000-8000-0000000000aa",
      "resource" => "nodes",
      "record_id" => "0193a000-0000-7000-8000-0000000000bb",
      "occurred_at" => "2026-12-16T10:00:00.123456Z"
    }

    test "asks nothing until an event has been read" do
      ControlStub.expect_silence()
      assert Anchor.check() == :ok
    end

    test "is the last event read, read again" do
      Anchor.keep(@event)
      ControlStub.answer_in_turn([{200, %{events: [@event], cursor: 41}}])
      assert Anchor.check() == :ok

      assert [%{method: "GET", path: "/events", query: "after=40&limit=1"}] =
               ControlStub.full_calls()

      refute State.paused?()
    end

    test "that has changed pauses, with no 410" do
      for changed <- [
            %{"record_id" => "0193a000-0000-7000-8000-0000000000cc"},
            %{"occurred_at" => "2026-12-16T10:00:00.123457Z"},
            %{"position" => 42}
          ] do
        Repo.delete_all(State)
        Anchor.keep(@event)
        ControlStub.answer_in_turn([{200, %{events: [Map.merge(@event, changed)], cursor: 41}}])
        capture_log(fn -> assert Anchor.check() == :paused end)
        assert State.get().paused_reason =~ "has changed"
      end
    end

    test "that is gone, an unknown cursor and a refused credential pause" do
      for answer <- [
            {200, %{events: [], cursor: 40}},
            {410, %{error: "unknown_cursor"}},
            {401, %{error: "unauthorized"}},
            {429, %{error: "rate_limited"}},
            {:text, 200, "hello"}
          ] do
        Repo.delete_all(State)
        Anchor.keep(@event)
        ControlStub.answer_in_turn([answer])
        capture_log(fn -> assert Anchor.check() == :paused end)
        assert State.paused?()
      end
    end

    test "says nothing when the control API does not answer" do
      Anchor.keep(@event)
      ControlStub.answer_in_turn([:no_answer, {503, %{error: "unavailable"}}])
      assert Anchor.check() == :unknown
      assert Anchor.check() == :unknown
      refute State.paused?()
    end

    test "is checked by the sweep before it sends anything on" do
      {_account, _org} = networked!()
      Repo.delete_all(Oban.Job)
      Anchor.keep(@event)
      ControlStub.answer_in_turn([{410, %{error: "unknown_cursor"}}])
      log = capture_log(fn -> SweepWorker.perform(%Oban.Job{}) end)
      assert log =~ "ALARM control_paused"
      assert log =~ "410"
      assert Repo.aggregate(Oban.Job, :count) == 0
    end
  end
end
