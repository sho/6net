defmodule SixnetAccounts.Cli.DeviceExpiryTest do
  @moduledoc """
  A device's sign-in expiry: where it comes from, how the control API is told,
  and what every device was given when expiry began.
  `SixnetAccountsWeb.DeviceExpiryWebTest` is what a lapse does to a CLI token.
  """

  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Cli.DeviceExpiryWorker
  alias SixnetAccounts.Control.Events
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs.Device

  @day 86_400
  @period 180 * @day

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    %{ada: account!("ada@example.com")}
  end

  defp from_now(%DateTime{} = at), do: DateTime.diff(at, DateTime.utc_now())
  defp in_days(days), do: DateTime.add(DateTime.utc_now(), days * @day)
  defp row(device), do: Repo.get!(Device, device.node_id)

  defp expiry_calls do
    for %{method: "PUT", path: "/nodes/" <> rest} = call <- ControlStub.full_calls(),
        [node, "claim-expiry"] = String.split(rest, "/"),
        do: {node, call}
  end

  describe "the period" do
    test "is 180 days unless the setting says another" do
      assert DeviceExpiry.days() == 180
      assert DeviceExpiry.claim_expires_in() == @period

      Application.put_env(:sixnet_accounts, DeviceExpiry, days: 30)
      on_exit(fn -> Application.delete_env(:sixnet_accounts, DeviceExpiry) end)
      assert DeviceExpiry.claim_expires_in() == 30 * @day
      assert_in_delta from_now(DeviceExpiry.lapses_at(DateTime.utc_now())), 30 * @day, 5
    end
  end

  describe "a login on a device" do
    test "renews its sign-in from now, and tells the control API at once", %{ada: ada} do
      laptop = device!(ada, sign_in_expires_at: in_days(-3))
      assert DeviceExpiry.expired?(laptop.node_id)

      {_text, token} = cli_login!(ada, %{"node_id" => laptop.node_id})
      assert token.node_id == laptop.node_id

      assert [{node, call}] = expiry_calls()
      assert node == laptop.node_id
      assert %{"expires_at" => sent, "shorten" => false} = call.body
      {:ok, sent, 0} = DateTime.from_iso8601(sent)
      assert_in_delta from_now(sent), @period, 60
      assert call.key == "sign-in:#{laptop.node_id}:#{DateTime.to_iso8601(sent)}"

      assert %Device{sign_in_expires_at: ^sent, sign_in_expiry_send: nil} = row(laptop)
      refute DeviceExpiry.expired?(laptop.node_id)
    end

    test "keeps the expiry the control API answers, which may be a later one or none", %{
      ada: ada
    } do
      later = DateTime.add(DateTime.utc_now(), 400 * @day)

      for {held, kept} <- [{DateTime.to_iso8601(later), later}, {nil, nil}] do
        laptop = device!(ada, sign_in_expires_at: in_days(-3))

        ControlStub.answer_with(fn %{path: "/nodes/" <> _rest} ->
          {200, %{id: laptop.node_id, claim_expires_at: held, claim_lapsed: false}}
        end)

        cli_login!(ada, %{"node_id" => laptop.node_id})
        assert %Device{sign_in_expires_at: ^kept, sign_in_expiry_send: nil} = row(laptop)
        refute DeviceExpiry.expired?(laptop.node_id)
      end
    end

    test "is in force here though the control API did not answer, and is sent again", %{
      ada: ada
    } do
      laptop = device!(ada, sign_in_expires_at: in_days(-3))
      ControlStub.answer_with(fn _call -> :no_answer end)

      {_result, log} =
        with_log(fn -> cli_login!(ada, %{"node_id" => laptop.node_id}) end)

      assert log =~ "sign-in expiry was not taken"
      assert %Device{sign_in_expires_at: at, sign_in_expiry_send: :extend} = row(laptop)
      assert_in_delta from_now(at), @period, 60
      refute DeviceExpiry.expired?(laptop.node_id)
      assert [{_node, first}] = expiry_calls()

      # The minute's worker sends the same time under the same key.
      ControlStub.answer_with(fn _call -> :ok end)
      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
      assert [{_node, again}] = expiry_calls()
      assert {again.key, again.body} == {first.key, first.body}
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)

      # And nothing once it is sent.
      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
      assert expiry_calls() == []
    end

    test "on a device that is not the account's renews nothing", %{ada: ada} do
      ControlStub.expect_silence()
      bobs = device!(account!(), sign_in_expires_at: in_days(-3))

      {_text, token} = cli_login!(ada, %{"node_id" => bobs.node_id})
      assert token.node_id == nil
      assert DeviceExpiry.expired?(bobs.node_id)

      removed = device!(ada, sign_in_expires_at: in_days(-3), removed_at: DateTime.utc_now())
      {_text, token} = cli_login!(ada, %{"node_id" => removed.node_id})
      assert token.node_id == nil
      assert %Device{sign_in_expiry_send: nil} = row(removed)
    end

    test "that is not approved renews nothing", %{ada: ada} do
      ControlStub.expect_silence()
      laptop = device!(ada, sign_in_expires_at: in_days(-3))
      before = row(laptop)

      started = start_login!(%{"node_id" => laptop.node_id})
      assert {:error, :authorization_pending} = poll(started)
      assert row(laptop) == before
    end
  end

  describe "sending" do
    test "stops asking for a device the control API does not have, or that is not a person's",
         %{ada: ada} do
      for answer <- [{404, %{error: "not_found"}}, {409, %{error: "not_a_persons_device"}}] do
        at = in_days(10)
        laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend)
        ControlStub.answer_with(fn _call -> answer end)

        assert DeviceExpiry.deliver(laptop.node_id) == :gone
        assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)
        assert DeviceExpiry.deliver(laptop.node_id) == :ok
      end
    end

    test "leaves a newer time alone when an answer comes back for an older one", %{ada: ada} do
      laptop = device!(ada, sign_in_expires_at: in_days(10), sign_in_expiry_send: :extend)
      newer = in_days(180)

      # A login renews the device while the first time is on its way.
      ControlStub.answer_with(fn %{body: body} ->
        Repo.update_all(from(d in Device, where: d.node_id == ^laptop.node_id),
          set: [sign_in_expires_at: newer]
        )

        {200, %{id: laptop.node_id, claim_expires_at: body["expires_at"], claim_lapsed: false}}
      end)

      assert DeviceExpiry.deliver(laptop.node_id) == :ok
      assert %Device{sign_in_expires_at: ^newer, sign_in_expiry_send: :extend} = row(laptop)
    end

    test "is not tried while the service is paused, and stops at the first unanswered", %{
      ada: ada
    } do
      for _n <- 1..3, do: device!(ada, sign_in_expires_at: in_days(10), sign_in_expiry_send: :set)

      ControlStub.answer_with(fn _call -> :no_answer end)
      capture_log(fn -> assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok end)
      assert length(expiry_calls()) == 1

      ControlStub.expect_silence()
      State.pause("for the test")
      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
    end

    test "one the control API will not take does not keep the others waiting", %{ada: ada} do
      long_ago = DateTime.add(DateTime.utc_now(), -3600)

      refused =
        device!(ada,
          sign_in_expires_at: in_days(10),
          sign_in_expiry_send: :set,
          updated_at: long_ago
        )

      other = device!(ada, sign_in_expires_at: in_days(10), sign_in_expiry_send: :set)
      refused_path = "/nodes/#{refused.node_id}/claim-expiry"

      ControlStub.answer_with(fn
        %{path: ^refused_path} -> {422, %{error: "invalid"}}
        _call -> :ok
      end)

      # It is first, and what follows waits a minute: the control API may be down.
      capture_log(fn -> assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok end)
      assert [{node, _call}] = expiry_calls()
      assert node == refused.node_id

      # Then it is last.
      capture_log(fn -> assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok end)
      assert for({node, _call} <- expiry_calls(), do: node) == [other.node_id, refused.node_id]
      assert %Device{sign_in_expiry_send: nil} = row(other)
      assert %Device{sign_in_expiry_send: :set} = row(refused)
    end

    test "a removed device's is never sent", %{ada: ada} do
      ControlStub.expect_silence()

      device!(ada,
        sign_in_expires_at: in_days(10),
        sign_in_expiry_send: :set,
        removed_at: DateTime.utc_now()
      )

      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
    end
  end

  describe "when expiry began" do
    setup do
      path = Application.app_dir(:sixnet_accounts, "priv/repo/migrations")
      file = Path.join(path, "20261228000200_add_device_sign_in_expiry.exs")
      [{migration, _beam}] = Code.require_file(file) || Code.compile_file(file)
      %{migration: migration}
    end

    test "every device there was is given the full period, once, and the control API told",
         %{ada: ada, migration: migration} do
      bob = account!()
      # As they were before: no expiry, nothing to send.
      [one, two] = [device!(ada), device!(bob)]
      gone = device!(ada, removed_at: DateTime.utc_now())

      Repo.query!(migration.backfill(DeviceExpiry.days()))

      for device <- [one, two] do
        assert %Device{sign_in_expires_at: at, sign_in_expiry_send: :set} = row(device)
        assert_in_delta from_now(at), @period, 60
        refute DeviceExpiry.expired?(device.node_id)
      end

      assert %Device{sign_in_expires_at: nil, sign_in_expiry_send: nil} = row(gone)

      # Run again, it gives nobody a second period.
      given = for device <- [one, two], do: row(device).sign_in_expires_at
      Repo.query!(migration.backfill(DeviceExpiry.days()))
      assert for(device <- [one, two], do: row(device).sign_in_expires_at) == given

      # The control API holds no expiry for them, so each is sent with `shorten`.
      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
      calls = Map.new(expiry_calls())
      assert Map.keys(calls) |> Enum.sort() == Enum.sort([one.node_id, two.node_id])

      for {device, at} <- Enum.zip([one, two], given) do
        assert calls[device.node_id].body ==
                 %{"expires_at" => DateTime.to_iso8601(at), "shorten" => true}

        assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(device)
      end

      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
      assert expiry_calls() == []
    end

    test "a login before it was sent is still sent with `shorten`", %{
      ada: ada,
      migration: migration
    } do
      laptop = device!(ada)
      Repo.query!(migration.backfill(DeviceExpiry.days()))
      ControlStub.answer_with(fn _call -> :no_answer end)
      capture_log(fn -> cli_login!(ada, %{"node_id" => laptop.node_id}) end)

      assert %Device{sign_in_expiry_send: :set} = row(laptop)
      assert [{_node, %{body: %{"shorten" => true}}}] = expiry_calls()
    end
  end

  describe "a device seen for the first time" do
    setup %{ada: ada} do
      personal = request_network!(ada)
      assert Lanes.deliver(personal.id) == :done
      ControlStub.full_calls()
      %{personal: Repo.reload!(personal)}
    end

    defp seen!(personal, node) do
      event = %{
        "position" => 1,
        "network_id" => personal.id,
        "resource" => "nodes",
        "record_id" => UUIDv7.generate(),
        "occurred_at" => "2026-12-28T10:00:00.000000Z"
      }

      ControlStub.answer_with(fn
        %{method: "GET", path: "/events"} -> {200, %{events: [event], cursor: 1}}
        %{method: "GET", path: "/networks/" <> _rest} -> {200, %{nodes: [node]}}
        %{method: "PUT", path: "/nodes/" <> _rest} -> :ok
      end)

      assert Events.poll(wait: 0) == :ok
      ControlStub.full_calls()
    end

    test "has the expiry the control API gave it as it joined", %{ada: ada, personal: personal} do
      id = UUIDv7.generate()
      at = DateTime.add(DateTime.utc_now(), @period)
      listed = %{"claim_expires_at" => DateTime.to_iso8601(at), "claim_lapsed" => false}
      seen!(personal, ControlStub.node(id, ada.id, "fd06::1", listed))

      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = Repo.get!(Device, id)
      ControlStub.expect_silence()
      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
    end

    test "that joined with none is given the full period from now, and it is sent", %{
      ada: ada,
      personal: personal
    } do
      id = UUIDv7.generate()
      listed = %{"claim_expires_at" => nil, "claim_lapsed" => false}
      seen!(personal, ControlStub.node(id, ada.id, "fd06::1", listed))

      assert %Device{sign_in_expires_at: at, sign_in_expiry_send: :set} = Repo.get!(Device, id)
      assert_in_delta from_now(at), @period, 60

      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok

      assert [{^id, %{body: %{"shorten" => true, "expires_at" => sent}}}] = expiry_calls()
      assert sent == DateTime.to_iso8601(at)
      assert %Device{sign_in_expiry_send: nil} = Repo.get!(Device, id)
    end

    test "again keeps the expiry it has here", %{ada: ada, personal: personal} do
      id = UUIDv7.generate()
      at = DateTime.add(DateTime.utc_now(), @period)
      listed = %{"claim_expires_at" => DateTime.to_iso8601(at), "claim_lapsed" => false}
      seen!(personal, ControlStub.node(id, ada.id, "fd06::1", listed))

      # Read again from the start, with a list read before a renewal reached it.
      Repo.update_all(State, set: [cursor: 0, anchor: nil])
      renewed = DateTime.add(at, 30 * @day)

      Repo.update_all(from(d in Device, where: d.node_id == ^id),
        set: [sign_in_expires_at: renewed]
      )

      seen!(personal, ControlStub.node(id, ada.id, "fd06::1", listed))

      assert %Device{sign_in_expires_at: ^renewed} = Repo.get!(Device, id)
    end
  end
end
