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
      # A renewal: an instant, sent plainly, which only ever moves a claim later.
      assert %{"expires_at" => sent} = call.body
      assert Map.keys(call.body) == ["expires_at"]
      {:ok, sent, 0} = DateTime.from_iso8601(sent)
      assert_in_delta from_now(sent), @period, 60

      assert call.key ==
               "sign-in:#{laptop.node_id}:extend:#{DateTime.to_iso8601(sent)}:0"

      assert %Device{sign_in_expires_at: ^sent, sign_in_expiry_send: nil} = row(laptop)
      refute DeviceExpiry.expired?(laptop.node_id)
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

      # The minute's worker makes the same call again, under the same key: the
      # control API may have taken the first, and knows this for the same one.
      ControlStub.answer_with(fn _call -> :ok end)
      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
      assert [{_node, again}] = expiry_calls()
      assert {again.body, again.key} == {first.body, first.key}
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)

      # And nothing once it is confirmed.
      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
      assert expiry_calls() == []
    end

    # The period was made shorter after the device last signed in. A login
    # never moves a time earlier, here or in the control API: nobody is cut
    # off before a date this service showed them.
    test "leaves a sign-in that already runs later than a full period from now, and sends nothing",
         %{ada: ada} do
      at = in_days(170)
      laptop = device!(ada, sign_in_expires_at: at)
      before = row(laptop)

      Application.put_env(:sixnet_accounts, DeviceExpiry, days: 30)
      on_exit(fn -> Application.delete_env(:sixnet_accounts, DeviceExpiry) end)
      ControlStub.expect_silence()

      {text, token} = cli_login!(ada, %{"node_id" => laptop.node_id})
      assert token.node_id == laptop.node_id
      assert expiry_calls() == []

      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil, sign_in_expiry_call: call} =
               row(laptop)

      assert call == before.sign_in_expiry_call
      refute DeviceExpiry.expired?(laptop.node_id)

      assert {:ok, _token, _account} =
               SixnetAccounts.Cli.Tokens.authenticate("Bearer " <> text)
    end

    test "gives the shorter period once the time the device has is nearer than that", %{ada: ada} do
      laptop = device!(ada, sign_in_expires_at: in_days(20))
      Application.put_env(:sixnet_accounts, DeviceExpiry, days: 30)
      on_exit(fn -> Application.delete_env(:sixnet_accounts, DeviceExpiry) end)

      cli_login!(ada, %{"node_id" => laptop.node_id})

      assert [{_node, %{body: %{"expires_at" => sent} = body}}] = expiry_calls()
      assert Map.keys(body) == ["expires_at"]
      {:ok, sent, 0} = DateTime.from_iso8601(sent)
      assert_in_delta from_now(sent), 30 * @day, 60
      assert %Device{sign_in_expires_at: ^sent, sign_in_expiry_send: nil} = row(laptop)
    end

    test "leaves a first expiry that waits to be sent as it is, where that is the later time", %{
      ada: ada
    } do
      at = in_days(170)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :set)
      Application.put_env(:sixnet_accounts, DeviceExpiry, days: 30)
      on_exit(fn -> Application.delete_env(:sixnet_accounts, DeviceExpiry) end)

      cli_login!(ada, %{"node_id" => laptop.node_id})

      # It is still to be sent, as the first expiry it is, and the login sends it.
      assert [{_node, %{body: body}}] = expiry_calls()
      assert body == %{"expires_at" => DateTime.to_iso8601(at), "if_none" => true}
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)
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

  describe "what counts as sent" do
    defp answer(held) do
      ControlStub.answer_with(fn %{path: "/nodes/" <> _rest} = call ->
        held = if is_function(held), do: held.(call), else: held

        {200,
         %{id: "node", claim_expires_at: held && DateTime.to_iso8601(held), claim_lapsed: false}}
      end)
    end

    defp bodies, do: for({_node, call} <- expiry_calls(), do: call.body)

    test "is the control API holding this time, and never changes the time here", %{ada: ada} do
      at = in_days(10)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend)
      answer(at)

      {result, log} = with_log(fn -> DeviceExpiry.deliver(laptop.node_id) end)
      assert result == :ok
      assert log == ""
      assert [%{"expires_at" => _only}] = bodies()
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)
    end

    test "an answer of no expiry is not: a renewal is sent again as a first expiry", %{ada: ada} do
      at = in_days(10)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend)
      iso = DateTime.to_iso8601(at)

      # The control API moves an expiry later, and a claim with none has the
      # latest there is: a plain renewal leaves it with none.
      answer(fn call -> if call.body["if_none"], do: at, else: nil end)

      assert DeviceExpiry.deliver(laptop.node_id) == :ok
      assert bodies() == [%{"expires_at" => iso}, %{"expires_at" => iso, "if_none" => true}]
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)
    end

    test "a first expiry answered with none stays unconfirmed, and keeps its time", %{ada: ada} do
      at = in_days(10)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :set)
      answer(nil)

      {result, log} = with_log(fn -> DeviceExpiry.deliver(laptop.node_id) end)
      assert result == :unknown
      assert log =~ "answered no expiry"
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: :set} = row(laptop)
      assert [%{"if_none" => true}] = bodies()
    end

    test "a first expiry is sent to take effect only if the claim has none, so a late one cannot replace a renewal",
         %{ada: ada} do
      at = in_days(10)
      iso = DateTime.to_iso8601(at)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :set)

      # The claim already had an earlier expiry: ours is then sent as a renewal.
      earlier = DateTime.add(at, -5 * @day)
      answer(fn call -> if call.body["if_none"], do: earlier, else: at end)

      assert DeviceExpiry.deliver(laptop.node_id) == :ok
      assert bodies() == [%{"expires_at" => iso, "if_none" => true}, %{"expires_at" => iso}]
      assert Enum.all?(bodies(), &(not Map.has_key?(&1, "shorten")))
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)
    end

    test "a first expiry that has already passed is still sent, as the instant it is", %{ada: ada} do
      at = in_days(-2)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :set)

      assert DeviceExpiry.deliver(laptop.node_id) == :ok
      assert bodies() == [%{"expires_at" => DateTime.to_iso8601(at), "if_none" => true}]
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)
    end

    test "an answer from a control API that has no such route is not one", %{ada: ada} do
      at = in_days(10)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :set)
      ControlStub.answer_with(fn _call -> {404, %{errors: %{detail: "Not Found"}}} end)

      {result, _log} = with_log(fn -> DeviceExpiry.deliver(laptop.node_id) end)
      assert result == :unknown
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: :set} = row(laptop)
    end

    # The control API as it answers a key it has seen: from its record of that
    # call, whatever the claim holds by now. `held` is what the claim holds,
    # and `meanwhile` what somebody else does to it just before a new call.
    defp remembering(held, meanwhile) do
      {:ok, state} = Agent.start_link(fn -> %{held: held, answers: %{}} end)

      ControlStub.answer_with(fn %{key: key, body: body} ->
        Agent.get_and_update(state, fn %{held: held, answers: answers} = was ->
          case answers do
            %{^key => answer} ->
              {answer, was}

            _new ->
              {:ok, wanted, 0} = DateTime.from_iso8601(body["expires_at"])
              held = meanwhile.(body, held)

              held =
                cond do
                  body["if_none"] -> held || wanted
                  held && DateTime.compare(wanted, held) == :gt -> wanted
                  true -> held
                end

              answer =
                {200,
                 %{
                   id: "node",
                   claim_expires_at: held && DateTime.to_iso8601(held),
                   claim_lapsed: false
                 }}

              {answer, %{held: held, answers: Map.put(answers, key, answer)}}
          end
        end)
      end)

      state
    end

    # As the integration test's control plane does: the first answer to every
    # key is lost on its way back, though the call was taken.
    test "is reached though the first answer to every key is lost", %{ada: ada} do
      at = in_days(10)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :set)
      {:ok, control} = Agent.start_link(fn -> %{held: nil, seen: MapSet.new()} end)

      ControlStub.answer_with(fn %{key: key, body: body} ->
        Agent.get_and_update(control, fn %{held: held, seen: seen} ->
          {:ok, wanted, 0} = DateTime.from_iso8601(body["expires_at"])
          held = held || wanted
          answer = {200, %{id: "node", claim_expires_at: DateTime.to_iso8601(held)}}

          {if(key in seen, do: answer, else: :no_answer),
           %{held: held, seen: MapSet.put(seen, key)}}
        end)
      end)

      {result, _log} = with_log(fn -> DeviceExpiry.deliver(laptop.node_id) end)
      assert result == :unknown
      assert DeviceExpiry.deliver(laptop.node_id) == :ok
      assert [{_node, first}, {_same, again}] = expiry_calls()
      assert {again.body, again.key} == {first.body, first.key}
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)
      assert Agent.get(control, & &1.held) == at
    end

    test "is two calls at most for one delivery, whatever the control API answers", %{ada: ada} do
      at = in_days(10)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend)

      # Answers that never agree: none to a renewal, an earlier one to a first
      # expiry. Each asks for the other kind of call.
      answer(fn call -> if call.body["if_none"], do: DateTime.add(at, -@day), else: nil end)

      keys =
        for _delivery <- 1..3 do
          {result, log} = with_log(fn -> DeviceExpiry.deliver(laptop.node_id) end)
          assert result == :unknown
          assert log =~ "answers disagree"
          assert [{_node, one}, {_same, other}] = expiry_calls()
          assert Map.has_key?(one.body, "if_none") != Map.has_key?(other.body, "if_none")
          [one.key, other.key]
        end

      # It still waits, with the time it had, and no key was used twice.
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: send} = row(laptop)
      assert send in [:set, :extend]
      assert keys |> List.flatten() |> Enum.uniq() |> length() == 6
    end

    test "is reached though the claim changed between two calls, since no key is sent twice",
         %{ada: ada} do
      at = in_days(10)
      earlier = DateTime.add(at, -@day)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend)

      # The claim has no expiry. Just before our first expiry reaches it,
      # somebody gives it an earlier one.
      control =
        remembering(nil, fn body, held -> if body["if_none"], do: held || earlier, else: held end)

      # The renewal is answered none, and the first expiry the earlier time.
      {result, _log} = with_log(fn -> DeviceExpiry.deliver(laptop.node_id) end)
      assert result == :unknown
      assert [{_node, %{body: renewal}}, {_same, %{body: %{"if_none" => true}}}] = expiry_calls()
      refute Map.has_key?(renewal, "if_none")
      assert %Device{sign_in_expiry_send: :extend} = row(laptop)

      # The next delivery is a renewal again. Under the key of the first it
      # would be answered none, as that one was, for ever. Under its own it
      # is taken.
      assert DeviceExpiry.deliver(laptop.node_id) == :ok
      assert [{_node, %{body: ^renewal}}] = expiry_calls()
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)
      assert Agent.get(control, & &1.held) == at
    end

    test "stops for a device the control API does not have, or that is not a person's",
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
  end

  # Nothing this service does leaves the control API holding a later time than
  # the one kept here. Something else moved the claim: it is brought down.
  describe "a later time in the control API than here" do
    # The control API as it treats a claim that has an expiry: a later time
    # moves it, an earlier one only with `shorten`, and `refusing` says what
    # it answers to a call that asks to shorten, if not that.
    defp holding(held, refusing \\ nil) do
      {:ok, control} = Agent.start_link(fn -> %{held: held, refusing: refusing} end)

      ControlStub.answer_with(fn %{body: body} ->
        Agent.get_and_update(control, fn %{held: held, refusing: refusing} = was ->
          {:ok, wanted, 0} = DateTime.from_iso8601(body["expires_at"])

          cond do
            body["shorten"] && refusing == :keeps ->
              {{200, %{id: "node", claim_expires_at: DateTime.to_iso8601(held)}}, was}

            body["shorten"] && refusing ->
              {refusing, was}

            body["if_none"] ->
              {{200, %{id: "node", claim_expires_at: DateTime.to_iso8601(held)}}, was}

            body["shorten"] || DateTime.compare(wanted, held) == :gt ->
              {{200, %{id: "node", claim_expires_at: body["expires_at"]}}, %{was | held: wanted}}

            true ->
              {{200, %{id: "node", claim_expires_at: DateTime.to_iso8601(held)}}, was}
          end
        end)
      end)

      control
    end

    defp held(control), do: Agent.get(control, & &1.held)
    defp refuse(control, refusing), do: Agent.update(control, &%{&1 | refusing: refusing})
    defp move(control, held), do: Agent.update(control, &%{&1 | held: held})

    for {kind, flag} <- [extend: %{}, set: %{"if_none" => true}] do
      test "is shortened to ours, by a call of its own, and logged with the device (#{kind})", %{
        ada: ada
      } do
        at = in_days(10)
        iso = DateTime.to_iso8601(at)
        laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: unquote(kind))
        node = laptop.node_id
        control = holding(DateTime.add(at, 30 * @day))

        {result, log} = with_log(fn -> DeviceExpiry.deliver(node) end)
        assert result == :ok

        assert bodies() == [
                 Map.merge(%{"expires_at" => iso}, unquote(Macro.escape(flag))),
                 %{"expires_at" => iso, "shorten" => true}
               ]

        assert held(control) == at

        assert %Device{
                 sign_in_expires_at: ^at,
                 sign_in_expiry_send: nil,
                 sign_in_shorten_refused_at: nil
               } = row(laptop)

        # It names the device, twice: found later, and shortened.
        assert log =~ "holds a later sign-in expiry for device #{node}"
        assert log =~ "shortened the sign-in expiry of device #{node}"
        refute log =~ "ALARM"
      end
    end

    test "is asked for under a key the control API has not seen", %{ada: ada} do
      at = in_days(10)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend)
      holding(DateTime.add(at, 30 * @day), :keeps)

      keys =
        for _delivery <- 1..2 do
          {result, _log} = with_log(fn -> DeviceExpiry.deliver(laptop.node_id) end)
          assert result == :unknown
          assert [{_node, plain}, {_same, shorten}] = expiry_calls()
          assert shorten.body["shorten"] == true
          [plain.key, shorten.key]
        end

      iso = DateTime.to_iso8601(at)
      node = laptop.node_id

      assert keys == [
               ["sign-in:#{node}:extend:#{iso}:0", "sign-in:#{node}:shorten:#{iso}:1"],
               ["sign-in:#{node}:extend:#{iso}:2", "sign-in:#{node}:shorten:#{iso}:3"]
             ]
    end

    for {how, refusing} <- [
          {"keeps the later time", :keeps},
          {"refuses", {422, %{error: "invalid"}}},
          {"does not answer", :no_answer}
        ] do
      test "sounds an alarm that names the device, once, when the control API #{how}", %{
        ada: ada
      } do
        at = in_days(10)
        later = DateTime.add(at, 30 * @day)
        laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend)
        node = laptop.node_id
        control = holding(later, unquote(Macro.escape(refusing)))

        # It is asked each time, and an operator is told the first.
        logs =
          for _delivery <- 1..3 do
            {result, log} = with_log(fn -> DeviceExpiry.deliver(node) end)
            assert result == :unknown
            assert [_plain, {^node, %{body: %{"shorten" => true}}}] = expiry_calls()
            log
          end

        assert [first, second, third] = logs
        assert first =~ ~s(ALARM device_expiry_not_shortened [node_id: "#{node}"])
        refute second =~ "ALARM"
        refute third =~ "ALARM"
        assert held(control) == later

        assert %Device{
                 sign_in_expires_at: ^at,
                 sign_in_expiry_send: :extend,
                 sign_in_shorten_refused_at: %DateTime{}
               } = row(laptop)

        # A restart forgets nothing: the mark is the row's.
        assert %{unsent: 1} = DeviceExpiry.waiting()

        # Once the control API takes it, the mark goes with the delivery.
        refuse(control, nil)
        {result, log} = with_log(fn -> DeviceExpiry.deliver(node) end)
        assert result == :ok
        refute log =~ "ALARM"
        assert held(control) == at

        assert %Device{sign_in_expiry_send: nil, sign_in_shorten_refused_at: nil} =
                 row(laptop)

        # So the next time it happens to this device is told again, once.
        move(control, later)
        refuse(control, unquote(Macro.escape(refusing)))

        Repo.update_all(from(d in Device, where: d.node_id == ^node),
          set: [sign_in_expiry_send: :extend]
        )

        again =
          for _delivery <- 1..2 do
            {:unknown, log} = with_log(fn -> DeviceExpiry.deliver(node) end)
            log
          end

        assert [told, quiet] = again
        assert told =~ ~s(ALARM device_expiry_not_shortened [node_id: "#{node}"])
        refute quiet =~ "ALARM"
      end
    end

    test "is one device's: the alarm of one does not keep another's from sounding", %{ada: ada} do
      at = in_days(10)
      holding(DateTime.add(at, 30 * @day), :keeps)

      nodes =
        for _device <- 1..2 do
          device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend).node_id
        end

      {_results, log} = with_log(fn -> Enum.map(nodes, &DeviceExpiry.deliver/1) end)

      for node <- nodes do
        assert log =~ ~s(ALARM device_expiry_not_shortened [node_id: "#{node}"])
      end
    end

    test "that a login renewed past meanwhile is left alone", %{ada: ada} do
      at = in_days(10)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend)
      node = laptop.node_id
      newer = in_days(180)

      # The claim holds a later time than the one sent, and a login gives the
      # device that time or a later one while the answer is on its way.
      ControlStub.answer_with(fn _call ->
        Repo.update_all(from(d in Device, where: d.node_id == ^node),
          set: [sign_in_expires_at: newer]
        )

        {200, %{id: node, claim_expires_at: DateTime.to_iso8601(in_days(40))}}
      end)

      {result, log} = with_log(fn -> DeviceExpiry.deliver(node) end)
      assert result == :ok
      assert [{^node, %{body: body}}] = expiry_calls()
      refute Map.has_key?(body, "shorten")
      assert log == ""

      assert %Device{
               sign_in_expires_at: ^newer,
               sign_in_expiry_send: :extend,
               sign_in_shorten_refused_at: nil
             } = row(laptop)
    end
  end

  describe "the minute's pass" do
    defp old!(device, minutes) do
      Repo.update_all(from(d in Device, where: d.node_id == ^device.node_id),
        set: [updated_at: DateTime.add(DateTime.utc_now(), -minutes * 60)]
      )

      device
    end

    test "tries every device that waits, whatever the others are answered", %{ada: ada} do
      waiting =
        for minutes <- [50, 40, 30, 20, 10] do
          ada
          |> device!(sign_in_expires_at: in_days(10), sign_in_expiry_send: :set)
          |> old!(minutes)
        end

      [silent, refused | fine] = Enum.map(waiting, & &1.node_id)

      ControlStub.answer_with(fn %{path: "/nodes/" <> rest} ->
        cond do
          String.starts_with?(rest, silent) -> :no_answer
          String.starts_with?(rest, refused) -> {422, %{error: "invalid"}}
          true -> :ok
        end
      end)

      # The two it tries first are not confirmed, and the rest still are.
      {counts, log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
      assert counts == %{sent: 3, failed: 2, waiting: 2, lapsed: 0}
      assert for({node, _call} <- expiry_calls(), do: node) == [silent, refused | fine]
      for node <- fine, do: assert(%Device{sign_in_expiry_send: nil} = Repo.get!(Device, node))

      # An operator is told how many.
      assert log =~ "ALARM device_expiry_undelivered"
      assert log =~ "failed: 2"
      assert log =~ "waiting: 2"

      # The next pass tries the two again, and every later one does.
      for _pass <- 1..2 do
        {counts, _log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
        assert counts == %{sent: 0, failed: 2, waiting: 2, lapsed: 0}
        assert for({node, _call} <- expiry_calls(), do: node) == [silent, refused]
      end

      ControlStub.answer_with(fn _call -> :ok end)
      {counts, log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
      assert counts == %{sent: 2, failed: 0, waiting: 0, lapsed: 0}
      refute log =~ "ALARM"
    end

    test "goes through more than one batch, and what it has no time for is first in the next",
         %{ada: ada} do
      count = 450

      rows =
        for n <- 1..count do
          %{
            node_id: UUIDv7.generate(),
            account_id: ada.id,
            name: "device-#{n}",
            first_seen_at: DateTime.utc_now(),
            sign_in_expires_at: in_days(10),
            sign_in_expiry_send: :set,
            inserted_at: DateTime.utc_now(),
            updated_at: DateTime.add(DateTime.utc_now(), -3600)
          }
        end

      {^count, _rows} = Repo.insert_all(Device, rows)

      # No time at all: nothing is tried, and nothing is counted as failed.
      ControlStub.expect_silence()
      assert %{sent: 0, failed: 0, waiting: ^count} = DeviceExpiry.deliver_waiting(budget_ms: 0)

      ControlStub.answer_with(fn _call -> :ok end)
      assert %{sent: ^count, failed: 0, waiting: 0} = DeviceExpiry.deliver_waiting()
      assert length(expiry_calls()) == count
    end

    test "says how many that wait have already lapsed here, and so does /readyz", %{ada: ada} do
      device!(ada, sign_in_expires_at: in_days(-1), sign_in_expiry_send: :set)
      device!(ada, sign_in_expires_at: in_days(10), sign_in_expiry_send: :extend)
      device!(ada, sign_in_expires_at: in_days(-1))

      device!(ada,
        sign_in_expires_at: in_days(-1),
        sign_in_expiry_send: :set,
        removed_at: in_days(-1)
      )

      assert DeviceExpiry.waiting() == %{unsent: 2, lapsed: 1}

      assert %{"unconfirmed_device_expiries" => 2, "lapsed_unconfirmed_device_expiries" => 1} =
               Phoenix.ConnTest.build_conn()
               |> Phoenix.ConnTest.dispatch(SixnetAccountsWeb.Endpoint, :get, "/readyz")
               |> Phoenix.ConnTest.json_response(200)

      # A pass that cannot send them sounds the alarm, with the count.
      ControlStub.answer_with(fn _call -> :no_answer end)
      {counts, log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
      assert counts == %{sent: 0, failed: 2, waiting: 2, lapsed: 1}
      assert log =~ "ALARM device_expiry_undelivered"
      assert log =~ "lapsed: 1"
    end

    test "is not made while the service is paused", %{ada: ada} do
      device!(ada, sign_in_expires_at: in_days(10), sign_in_expiry_send: :set)
      ControlStub.expect_silence()
      capture_log(fn -> State.pause("for the test") end)
      assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
    end

    test "never sends a removed device's", %{ada: ada} do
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
    @version 20_261_228_000_300

    defp migration do
      file =
        Application.app_dir(
          :sixnet_accounts,
          "priv/repo/migrations/#{@version}_add_device_sign_in_expiry.exs"
        )

      module = SixnetAccounts.Repo.Migrations.AddDeviceSignInExpiry
      if not Code.ensure_loaded?(module), do: Code.compile_file(file)
      module
    end

    defp migrate(direction) do
      Repo.transaction(fn ->
        Ecto.Migration.Runner.run(
          Repo,
          Repo.config(),
          @version,
          migration(),
          :forward,
          direction,
          direction,
          log: false
        )
      end)
    end

    defp expiry(node_id) do
      %{rows: [[at, send]]} =
        Repo.query!(
          "SELECT sign_in_expires_at, sign_in_expiry_send FROM devices WHERE node_id = $1",
          [Ecto.UUID.dump!(node_id)]
        )

      {DateTime.from_naive!(at, "Etc/UTC"), send}
    end

    # As a release that knows nothing of expiry writes one.
    defp plain_device!(account, removed_at \\ nil) do
      id = UUIDv7.generate()

      Repo.query!(
        """
        INSERT INTO devices (node_id, account_id, name, first_seen_at, removed_at, inserted_at, updated_at)
        VALUES ($1, $2, 'laptop', now(), $3, now(), now() - interval '1 hour')
        """,
        [Ecto.UUID.dump!(id), Ecto.UUID.dump!(account.id), removed_at]
      )

      id
    end

    test "the migration gives every device there was the full period, and the control API is told",
         %{ada: ada} do
      migrate(:down)
      [one, two] = [plain_device!(ada), plain_device!(account!())]
      gone = plain_device!(ada, DateTime.utc_now())
      migrate(:up)

      # One instant for all of them: the moment it ran.
      {at, "set"} = expiry(one)
      assert {^at, "set"} = expiry(two)
      assert_in_delta from_now(at), @period, 60

      # Each is sent as a first expiry, once. The removed one is not.
      assert %{sent: 2, failed: 0, waiting: 0} = DeviceExpiry.deliver_waiting()
      calls = Map.new(expiry_calls())
      assert Enum.sort(Map.keys(calls)) == Enum.sort([one, two])
      refute Map.has_key?(calls, gone)

      for node <- [one, two] do
        assert calls[node].body == %{"expires_at" => DateTime.to_iso8601(at), "if_none" => true}
        assert {^at, nil} = expiry(node)
      end

      assert %{sent: 0, waiting: 0} = DeviceExpiry.deliver_waiting()
      assert expiry_calls() == []
    end

    test "a row written by a release that does not know of expiry has one all the same",
         %{ada: ada} do
      # While the old release and the new run side by side, after the migration.
      node = plain_device!(ada)

      {at, "set"} = expiry(node)
      assert_in_delta from_now(at), @period, 60
      refute DeviceExpiry.expired?(node)

      assert %{sent: 1, failed: 0, waiting: 0} = DeviceExpiry.deliver_waiting()
      assert [{^node, %{body: %{"if_none" => true}}}] = expiry_calls()

      # And no row can be without one.
      assert_raise Postgrex.Error, ~r/not_null_violation|null value/, fn ->
        Repo.query!("UPDATE devices SET sign_in_expires_at = NULL WHERE node_id = $1", [
          Ecto.UUID.dump!(node)
        ])
      end
    end

    test "a login before the first expiry was confirmed is still sent as a first expiry", %{
      ada: ada
    } do
      node = plain_device!(ada)
      ControlStub.answer_with(fn _call -> :no_answer end)
      capture_log(fn -> cli_login!(ada, %{"node_id" => node}) end)

      assert %Device{sign_in_expiry_send: :set} = Repo.get!(Device, node)
      assert [{_node, %{body: %{"if_none" => true}}}] = expiry_calls()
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

      assert [{^id, %{body: %{"if_none" => true, "expires_at" => sent}}}] = expiry_calls()
      assert sent == DateTime.to_iso8601(at)
      assert %Device{sign_in_expiry_send: nil} = Repo.get!(Device, id)
    end

    # A row is one claim. The node come to another account, or back to the
    # same one by another enrolment, is a claim with an expiry of its own.
    for {whose, how} <- [other: "another account's", same: "let go of and joined again"] do
      test "that was #{how} has the new claim's expiry, not the one the row had", %{
        ada: ada,
        personal: personal
      } do
        before = if unquote(whose) == :other, do: account!(), else: ada

        row =
          device!(before,
            enrollment_id: UUIDv7.generate(),
            sign_in_expires_at: DateTime.add(DateTime.utc_now(), -5 * @day),
            sign_in_expiry_send: :extend,
            removed_at: if(unquote(whose) == :same, do: DateTime.utc_now())
          )

        id = row.node_id
        at = DateTime.add(DateTime.utc_now(), @period)
        listed = %{"claim_expires_at" => DateTime.to_iso8601(at), "claim_lapsed" => false}
        seen!(personal, ControlStub.node(id, ada.id, "fd06::1", listed))

        assert %Device{account_id: owner, removed_at: nil} = device = Repo.get!(Device, id)
        assert owner == ada.id
        assert {device.sign_in_expires_at, device.sign_in_expiry_send} == {at, nil}
        ControlStub.expect_silence()
        assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
      end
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

  describe "a device in another organisation before it is in its owner's own" do
    setup %{ada: ada} do
      ControlStub.answer_with(fn _call -> :ok end)
      personal = request_network!(ada)
      assert Lanes.deliver(personal.id) == :done
      {:ok, acme} = SixnetAccounts.Orgs.create(ada, "Acme")
      assert Lanes.deliver(acme.id) == :done
      ControlStub.full_calls()
      %{personal: Repo.reload!(personal), acme: Repo.reload!(acme)}
    end

    test "has, seen there first, the expiry the control API gave it as it joined", %{
      ada: ada,
      acme: acme
    } do
      id = UUIDv7.generate()
      at = DateTime.add(DateTime.utc_now(), @period)
      listed = %{"claim_expires_at" => DateTime.to_iso8601(at), "claim_lapsed" => false}
      seen!(acme, ControlStub.node(id, ada.id, "fd06:1::1", listed))

      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = Repo.get!(Device, id)
    end

    # A hold is set against her own rows as well as her own network's list
    # (`elsewhere` in `SixnetAccounts.Control.Events`), and such a row has no
    # expiry of the claim's with it: that comes from reading the node where it
    # has an address. Read there, this one is a claim made since the row was
    # written, so the row is written again as that claim.
    for {given, what} <- [
          {true, "the expiry the control API gives that claim"},
          {false, "the full period, to be sent, where the control API gives none"}
        ] do
      test "found only there by a hold, and a new claim by then, has #{what}", %{
        ada: ada,
        personal: personal,
        acme: acme
      } do
        now = DateTime.utc_now()
        id = ControlStub.node_id_at(DateTime.add(now, -20))

        # The row is of an earlier claim of hers, whose sign-in had lapsed.
        device!(ada,
          node_id: id,
          enrollment_id: UUIDv7.generate(),
          registered_at: DateTime.add(now, -30),
          sign_in_expires_at: DateTime.add(now, -5 * @day),
          sign_in_expiry_send: :extend
        )

        Repo.insert!(%SixnetAccounts.Orgs.DeviceAddress{
          node_id: id,
          org_id: acme.id,
          address: "fd06:1::1"
        })

        ada
        |> Ecto.Changeset.change(
          enrolment_hold_from: DateTime.add(now, -120),
          enrolment_hold_until: DateTime.add(now, 480),
          enrolment_hold_assessed_at: nil
        )
        |> Repo.update!()

        at = DateTime.add(now, @period)
        expiry = if unquote(given), do: DateTime.to_iso8601(at)
        found = %{"claim_expires_at" => expiry, "claim_lapsed" => false}
        node = ControlStub.node(id, ada.id, "fd06:1::1", found)
        own = "/networks/#{personal.id}/nodes"
        there = "/networks/#{acme.id}/nodes/#{id}"

        ControlStub.answer_with(fn
          %{method: "GET", path: "/events"} -> {200, %{events: [], cursor: 0}}
          %{method: "GET", path: ^own} -> {200, %{nodes: []}}
          %{method: "GET", path: ^there} -> {200, node}
        end)

        assert Events.poll(wait: 0) == :ok
        assert Repo.reload!(ada).enrolment_hold_assessed_at

        device = Repo.get!(Device, id)
        assert device.enrollment_id == ControlStub.claim_of(id)

        if unquote(given) do
          assert {device.sign_in_expires_at, device.sign_in_expiry_send} == {at, nil}
        else
          assert device.sign_in_expiry_send == :set
          assert_in_delta from_now(device.sign_in_expires_at), @period, 60
        end
      end
    end
  end
end
