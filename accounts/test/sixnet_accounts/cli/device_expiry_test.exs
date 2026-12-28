defmodule SixnetAccounts.Cli.DeviceExpiryTest do
  @moduledoc """
  A device's sign-in expiry: where it comes from, how the control API is told,
  and what every device was given when expiry began.
  `SixnetAccountsWeb.DeviceExpiryWebTest` is what a lapse does to a CLI token.
  """

  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Cli.DeviceExpiryDelivery
  alias SixnetAccounts.Cli.DeviceExpiryWorker
  alias SixnetAccounts.Cli.Tokens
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

  # The jobs logins have queued and nothing has run yet, by the device each
  # is for.
  defp queued do
    Repo.all(
      from(j in Oban.Job,
        where: j.queue == "sign_ins" and j.state in ["available", "scheduled"],
        select: j.args["node_id"]
      )
    )
  end

  defp job(node, snoozed \\ 0),
    do: %Oban.Job{args: %{"node_id" => node}, meta: %{"snoozed" => snoozed}}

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
    test "renews its sign-in from now, and queues one job that tells the control API", %{
      ada: ada
    } do
      laptop = device!(ada, sign_in_expires_at: in_days(-3))
      assert DeviceExpiry.expired?(laptop.node_id)

      # The poll is answered with nothing sent: it does not wait for the
      # control API. The sign-in is in force here from that moment.
      started = approved_login!(ada, %{"node_id" => laptop.node_id})
      assert {:ok, %{access_token: text}} = poll(started)
      assert expiry_calls() == []
      assert {:ok, token, _account} = Tokens.authenticate("Bearer " <> text)
      assert token.node_id == laptop.node_id
      assert %Device{sign_in_expiry_send: :extend} = row(laptop)
      refute DeviceExpiry.expired?(laptop.node_id)

      # One job, of the `sign_ins` queue, which runs two at a time.
      assert queued() == [laptop.node_id]
      assert Application.fetch_env!(:sixnet_accounts, Oban)[:queues][:sign_ins] == 2
      assert %{success: 1, failure: 0, snoozed: 0} = sign_in_jobs!()
      assert queued() == []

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

    # The device was the account's when the login was approved, and is not
    # when the CLI picks the login up. The token is bound to none, so nothing
    # was renewed and there is nothing to tell the control API.
    for {how, change} <- [
          {"removed", quote(do: [removed_at: DateTime.utc_now()])},
          {"made another account's", quote(do: [account_id: account!().id])}
        ] do
      test "queues nothing where its device was #{how} before it was picked up", %{ada: ada} do
        laptop = device!(ada, sign_in_expires_at: in_days(20), sign_in_expiry_send: :extend)
        node = laptop.node_id
        started = approved_login!(ada, %{"node_id" => node})

        Repo.update_all(from(d in Device, where: d.node_id == ^node), set: unquote(change))
        before = row(laptop)

        assert {:ok, %{access_token: text}} = poll(started)
        assert {:ok, %CliToken{node_id: nil}, _account} = Tokens.authenticate("Bearer " <> text)
        assert queued() == []

        # The row waits to be sent, and it is not this login that sends it.
        assert %{success: 0, failure: 0, snoozed: 0} = sign_in_jobs!()
        assert expiry_calls() == []
        assert row(laptop) == before
      end
    end

    # The job is of the transaction that issues the token: where that does
    # not commit there is no job, as there is no token.
    test "queues its job in the transaction that issues its token, so one that fails leaves neither",
         %{ada: ada} do
      laptop = device!(ada, sign_in_expires_at: in_days(-3))
      before = row(laptop)
      started = approved_login!(ada, %{"node_id" => laptop.node_id})
      test = self()
      handler = {__MODULE__, :after_the_job}

      # Once the job is in, a statement that fails: it ends the transaction
      # it is made in, and outside one it ends nothing.
      :telemetry.attach(
        handler,
        [:oban, :engine, :insert_job, :stop],
        fn _event, _measurements, _metadata, _config ->
          if self() == test do
            send(test, {:queued, Repo.in_transaction?()})
            Repo.query("SELECT 1 / 0")
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      assert poll(started) == {:error, :rollback}
      :telemetry.detach(handler)

      assert_received {:queued, true}
      assert queued() == []
      assert Repo.all(CliToken) == []
      assert row(laptop) == before

      # The login is approved still, and picked up whole the next time.
      assert %{state: :approved} = Repo.one!(SixnetAccounts.Cli.DeviceAuthorization)
    end

    test "queues nothing where it names no device, and its job does nothing while the service is paused",
         %{ada: ada} do
      started = approved_login!(ada)
      assert {:ok, %{access_token: _text}} = poll(started)
      assert queued() == []

      laptop = device!(ada, sign_in_expires_at: in_days(10), sign_in_expiry_send: :extend)
      before = row(laptop)
      ControlStub.expect_silence()
      capture_log(fn -> State.pause("for the test") end)
      assert DeviceExpiryDelivery.perform(job(laptop.node_id)) == :ok
      assert row(laptop) == before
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
               Tokens.authenticate("Bearer " <> text)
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

    # A token of another account's is bound to the device, so the login asks
    # the control API whose the device is now (`SixnetAccounts.Cli.DeviceAuth`).
    test "that the control API says is not from a device of the account's renews nothing, and queues no job",
         %{ada: ada} do
      laptop = device!(ada, sign_in_expires_at: in_days(20))
      node = laptop.node_id
      before = row(laptop)
      bob = account!()
      {_text, his} = cli_login!(bob)

      Repo.update_all(from(t in CliToken, where: t.id == ^his.id),
        set: [node_id: node, last_used_at: DateTime.utc_now()]
      )

      whose = fn owner ->
        ControlStub.answer_with(fn
          %{method: "GET", path: "/networks/" <> rest} = call ->
            case String.split(rest, "/") do
              [_network, "nodes", ^node] -> {200, ControlStub.node(node, owner.id, "fd06::1")}
              _other -> ControlStub.success(call)
            end

          _call ->
            :ok
        end)
      end

      whose.(bob)
      assert {:ok, %{access_token: text}} = poll(approved_login!(ada, %{"node_id" => node}))
      assert {:ok, %CliToken{node_id: nil}, _account} = Tokens.authenticate("Bearer " <> text)
      assert row(laptop) == before
      assert queued() == []
      assert expiry_calls() == []

      # By the control API's word it is hers: renewed, and one job.
      whose.(ada)
      assert {:ok, %{access_token: text}} = poll(approved_login!(ada, %{"node_id" => node}))
      assert {:ok, %CliToken{node_id: ^node}, _account} = Tokens.authenticate("Bearer " <> text)
      assert %Device{sign_in_expiry_send: :extend} = row(laptop)
      assert queued() == [node]
    end

    test "that is not approved renews nothing", %{ada: ada} do
      ControlStub.expect_silence()
      laptop = device!(ada, sign_in_expires_at: in_days(-3))
      before = row(laptop)

      started = start_login!(%{"node_id" => laptop.node_id})
      assert {:error, :authorization_pending} = poll(started)
      assert row(laptop) == before
      assert queued() == []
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
  end

  # The control API holds a later time than the one kept here, and a delivery
  # has found it. Whatever moved the claim, it is brought down.
  describe "a later time in the control API than here" do
    # The control API as it treats a claim that has an expiry: a later time
    # moves it, an earlier one only with `shorten`, and `refusing` says what
    # it answers to a call that asks to shorten, if not that.
    #
    # The first call `gate` is true of is held on its way: the test is told
    # `{:in_flight, pid}`, and the call reaches the claim when it sends `:go`.
    defp holding(held, refusing \\ nil, gate \\ fn _body -> false end) do
      test = self()

      {:ok, control} =
        Agent.start_link(fn -> %{held: held, refusing: refusing, gated: false} end)

      ControlStub.answer_with(fn %{body: body} ->
        if gate.(body) and Agent.get_and_update(control, &{not &1.gated, %{&1 | gated: true}}) do
          send(test, {:in_flight, self()})

          receive do
            :go -> :ok
          after
            20_000 -> :ok
          end
        end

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
          {"answers that the claim has no expiry", {200, %{id: "node", claim_expires_at: nil}}},
          {"refuses", {422, %{error: "invalid"}}}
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

    # No answer says nothing of the claim. It is counted with what was not
    # delivered, and the next answer decides.
    test "sounds no alarm of its own for a call that got no answer: the next answer decides", %{
      ada: ada
    } do
      at = in_days(10)
      later = DateTime.add(at, 30 * @day)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend)
      node = laptop.node_id
      control = holding(later, :no_answer)

      for _delivery <- 1..2 do
        {result, log} = with_log(fn -> DeviceExpiry.deliver(node) end)
        assert result == :unknown
        assert [_plain, {^node, %{body: %{"shorten" => true}}}] = expiry_calls()
        refute log =~ "ALARM"
        assert log =~ "was not taken"
      end

      assert %Device{sign_in_expiry_send: :extend, sign_in_shorten_refused_at: nil} =
               row(laptop)

      # The pass says it was not delivered, as for any call that got no answer.
      Repo.update_all(from(d in Device, where: d.node_id == ^node),
        set: [updated_at: in_days(-1)]
      )

      {counts, log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
      assert %{sent: 0, failed: 1, waiting: 1} = counts
      assert log =~ "ALARM device_expiry_undelivered"
      refute log =~ "device_expiry_not_shortened"

      # An answer that it kept the later time is the one that sounds it.
      refuse(control, :keeps)
      {result, log} = with_log(fn -> DeviceExpiry.deliver(node) end)
      assert result == :unknown
      assert log =~ ~s(ALARM device_expiry_not_shortened [node_id: "#{node}"])

      # And an answer that it took it is the one that confirms it.
      refuse(control, nil)
      assert {:ok, _log} = with_log(fn -> DeviceExpiry.deliver(node) end)
      assert held(control) == at
      assert %Device{sign_in_expiry_send: nil, sign_in_shorten_refused_at: nil} = row(laptop)
    end

    # The claim was given an earlier time between the two calls. That is not
    # ours either: it is not a confirmation, and the next delivery renews it.
    test "that is answered with an earlier time than ours is not confirmed by it", %{ada: ada} do
      at = in_days(10)
      earlier = DateTime.add(at, -3 * @day)
      laptop = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend)
      node = laptop.node_id

      control =
        holding(
          DateTime.add(at, 30 * @day),
          {200, %{id: "node", claim_expires_at: DateTime.to_iso8601(earlier)}}
        )

      {result, log} = with_log(fn -> DeviceExpiry.deliver(node) end)
      assert result == :unknown
      assert log =~ "kept an earlier expiry"
      refute log =~ "ALARM"
      assert [_plain, {^node, %{body: %{"shorten" => true}}}] = expiry_calls()

      assert %Device{
               sign_in_expires_at: ^at,
               sign_in_expiry_send: :extend,
               sign_in_shorten_refused_at: nil
             } = row(laptop)

      # The claim as that answer said, and the control API as it is.
      move(control, earlier)
      refuse(control, nil)
      assert DeviceExpiry.deliver(node) == :ok
      assert [{^node, %{body: body}}] = expiry_calls()
      refute Map.has_key?(body, "shorten")
      assert held(control) == at
      assert %Device{sign_in_expiry_send: nil} = row(laptop)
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
  end

  describe "cutting sign-ins down" do
    test "brings every sign-in that runs later down to the days given, and leaves the rest", %{
      ada: ada
    } do
      bob = account!()
      far = device!(ada, sign_in_expires_at: in_days(170))
      first = device!(ada, sign_in_expires_at: in_days(170), sign_in_expiry_send: :set)
      near = device!(ada, sign_in_expires_at: in_days(20))
      gone = device!(ada, sign_in_expires_at: in_days(170), removed_at: DateTime.utc_now())
      bobs = device!(bob, sign_in_expires_at: in_days(170))
      untouched = Enum.map([near, gone], &row/1)

      # One account's, and then everybody's.
      assert DeviceExpiry.cut(30, ada.id) == 2
      assert %Device{sign_in_expires_at: at, sign_in_expiry_send: :extend} = row(far)
      assert_in_delta from_now(at), 30 * @day, 60
      # A first expiry not yet confirmed is still a first expiry.
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: :set} = row(first)
      assert_in_delta from_now(row(bobs).sign_in_expires_at), 170 * @day, 60

      assert DeviceExpiry.cut(30) == 1
      assert %Device{sign_in_expiry_send: :extend} = row(bobs)
      assert_in_delta from_now(row(bobs).sign_in_expires_at), 30 * @day, 60

      # Nothing that already ends sooner, and nothing removed, is written.
      assert Enum.map([near, gone], &row/1) == untouched
      assert DeviceExpiry.cut(30) == 0
    end

    test "is sent by the worker, and the control API is asked to shorten, with no alarm", %{
      ada: ada
    } do
      was = in_days(170)
      laptop = device!(ada, sign_in_expires_at: was)
      node = laptop.node_id
      control = holding(was)

      {output, _log} =
        with_log(fn ->
          ExUnit.CaptureIO.capture_io(fn ->
            assert SixnetAccounts.Release.cut_account_sign_ins(7, ada.id) == 1
          end)
        end)

      assert output =~ "cut: 1 device(s) of #{ada.id}"
      assert %Device{sign_in_expires_at: at, sign_in_expiry_send: :extend} = row(laptop)
      assert_in_delta from_now(at), 7 * @day, 60
      assert held(control) == was

      {result, log} = with_log(fn -> DeviceExpiryWorker.perform(%Oban.Job{}) end)
      assert result == :ok
      assert held(control) == at
      refute log =~ "ALARM"
      assert log =~ "shortened the sign-in expiry of device #{node}"

      assert [{^node, %{body: plain}}, {^node, %{body: %{"shorten" => true}}}] = expiry_calls()
      refute Map.has_key?(plain, "shorten")
      assert %Device{sign_in_expires_at: ^at, sign_in_expiry_send: nil} = row(laptop)
    end

    # A renewal that got no answer can reach the control API after a cut's
    # shorten was confirmed, and moves the claim later again (the README's
    # limits). This is the device as that leaves it: the cut's time here, with
    # nothing to send, and the login's time there.
    test "does not find a claim that was moved later since, which a cut to fewer days brings down and the same cut does not",
         %{ada: ada} do
      at = in_days(30)
      laptop = device!(ada, sign_in_expires_at: at)
      there = in_days(180)
      control = holding(there)

      # Nothing waits, so the pass sends nothing and sounds nothing.
      {result, log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
      assert %{sent: 0, failed: 0, waiting: 0, lapsed: 0} = result
      refute log =~ "ALARM"
      assert expiry_calls() == []

      # The same cut again reaches no device, since none runs later than it
      # here: nothing is sent, and the claim is where it was.
      assert DeviceExpiry.cut(30) == 0
      assert DeviceExpiry.cut(30, ada.id) == 0
      assert %{sent: 0, waiting: 0} = DeviceExpiry.deliver_waiting()
      assert held(control) == there

      # A cut to fewer days writes the device again, and its delivery finds
      # the later time there and has it shortened.
      assert DeviceExpiry.cut(29) == 1
      {result, log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
      assert %{sent: 1, failed: 0, waiting: 0} = result
      assert log =~ "holds a later sign-in expiry for device #{laptop.node_id}"
      assert %Device{sign_in_expires_at: now_here, sign_in_expiry_send: nil} = row(laptop)
      assert_in_delta from_now(now_here), 29 * @day, 60
      assert held(control) == now_here

      # After a cut to no days there are no fewer: the time here has passed,
      # so no cut reaches the device.
      bob = account!()
      lapsed = device!(bob, sign_in_expires_at: in_days(-1))
      control = holding(there)
      assert DeviceExpiry.cut(0, bob.id) == 0
      assert %{sent: 0, waiting: 0} = DeviceExpiry.deliver_waiting()
      assert held(control) == there
      assert DeviceExpiry.expired?(lapsed.node_id)
    end

    test "to no days at all refuses each device's token at once", %{ada: ada} do
      laptop = device!(ada)
      {text, _token} = cli_login!(ada, %{"node_id" => laptop.node_id})
      assert {:ok, _token, _account} = Tokens.authenticate("Bearer " <> text)

      assert DeviceExpiry.cut(0) == 1
      assert {:lapsed, _token, _account} = Tokens.authenticate("Bearer " <> text)
      assert DeviceExpiry.expired?(laptop.node_id)
    end

    test "takes a whole number of days", %{ada: ada} do
      laptop = device!(ada)

      for bad <- [-1, 1.5, "7", nil] do
        assert_raise FunctionClauseError, fn -> SixnetAccounts.Release.cut_sign_ins(bad) end

        assert_raise FunctionClauseError, fn ->
          SixnetAccounts.Release.cut_account_sign_ins(bad, ada.id)
        end
      end

      assert_in_delta from_now(row(laptop).sign_in_expires_at), @period, 60
    end

    # A script that lost its account must not cut everyone.
    test "for one account needs the account's id: with none it raises, and cuts nobody", %{
      ada: ada
    } do
      devices = [device!(ada), device!(account!())]

      # By `apply`, since the compiler knows a call with no id for wrong.
      assert_raise ArgumentError, ~r/an account id is required/, fn ->
        apply(SixnetAccounts.Release, :cut_account_sign_ins, [0, nil])
      end

      # Nor anything that is not an id as it is written: a name, an id with no
      # hyphens, or sixteen characters, which are the length of an id's raw
      # bytes and would be taken for an account nobody named.
      for bad <- ["ada", "ada@example.com", String.replace(ada.id, "-", ""), "0123456789abcdef"] do
        assert_raise ArgumentError, ~r/an account id is required, written as an id/, fn ->
          SixnetAccounts.Release.cut_account_sign_ins(0, bad)
        end
      end

      assert_raise FunctionClauseError, fn -> apply(DeviceExpiry, :cut, [0, nil]) end

      # And the command for everyone takes no account at all.
      refute function_exported?(SixnetAccounts.Release, :cut_sign_ins, 2)

      for device <- devices,
          do: assert_in_delta(from_now(row(device).sign_in_expires_at), @period, 60)

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          assert SixnetAccounts.Release.cut_sign_ins(0) == 2
        end)

      assert output =~ "cut: 2 device(s) now"
    end

    # What a cut is no answer to, after a compromise: the README says so.
    test "does not reach a token with no device row to go by, which signing out everywhere ends",
         %{ada: ada} do
      laptop = device!(ada)
      old = device!(ada)
      {unbound, %CliToken{node_id: nil}} = cli_login!(ada)
      {bound, _token} = cli_login!(ada, %{"node_id" => laptop.node_id})
      {rowless, _token} = cli_login!(ada, %{"node_id" => old.node_id})

      Repo.update_all(from(d in Device, where: d.node_id == ^old.node_id),
        set: [removed_at: DateTime.utc_now()]
      )

      assert DeviceExpiry.cut(0) == 1
      assert {:lapsed, _token, _account} = Tokens.authenticate("Bearer " <> bound)
      assert {:ok, _token, _account} = Tokens.authenticate("Bearer " <> unbound)
      assert {:ok, _token, _account} = Tokens.authenticate("Bearer " <> rowless)

      :ok = SixnetAccounts.Accounts.sign_out_everywhere(ada)

      for text <- [unbound, rowless, bound],
          do: refute(match?({:ok, _token, _account}, Tokens.authenticate("Bearer " <> text)))
    end
  end

  # One delivery of a device at a time. Each of these is two processes on two
  # connections, with a call of the first held on its way to the control API.
  describe "a delivery and a login on the device at once" do
    @describetag :unboxed

    # The service's one row of state is there and names its tenant, as in
    # any service that has made a call. In a database just emptied the first
    # call would write it, in its delivery's transaction, and the next to
    # read it would wait for that.
    setup do
      State.admit()
    end

    # Whether anything in this database is waiting for a lock.
    defp waiting_here? do
      %{rows: [[count]]} =
        Repo.query!("""
        SELECT count(*)
        FROM pg_locks AS lock
        JOIN pg_stat_activity AS activity ON activity.pid = lock.pid
        WHERE NOT lock.granted AND activity.datname = current_database()
        """)

      count > 0
    end

    # The worker's pass, with the gated call on its way; then a login on the
    # device, which is let run for as long as it can; then the call arrives,
    # and a job that found the delivery busy and put itself off has its turn.
    #
    # Answers the calls' bodies, and whether the login had to wait. It makes
    # no call of its own, and its job does not wait for the lock. But a
    # delivery that was answered once and is making its second call has
    # written the device's row, and a login's renewal of that row waits for
    # it: one call, of five seconds at the most.
    defp login_meanwhile(ada, node) do
      worker = Task.async(fn -> DeviceExpiry.deliver_waiting() end)
      assert_receive {:in_flight, flying}, 5_000
      login = Task.async(fn -> cli_login!(ada, %{"node_id" => node}) end)

      assert Enum.any?(1..400, fn _try ->
               waiting_here?() or not Process.alive?(login.pid) or
                 (Process.sleep(25) && false)
             end)

      waited? = Process.alive?(login.pid)
      send(flying, :go)
      Task.await(worker, 30_000)
      Task.await(login, 30_000)
      sign_in_jobs!(with_scheduled: true)
      assert queued() == []
      {for({^node, call} <- expiry_calls(), do: call.body), waited?}
    end

    # Every call for the device is held on its way until the test says `:go`.
    defp held_up(node) do
      test = self()

      ControlStub.answer_with(fn %{path: "/nodes/" <> rest} ->
        if String.starts_with?(rest, node) do
          send(test, {:in_flight, self()})

          receive do
            :go -> :ok
          after
            20_000 -> :ok
          end
        end

        :ok
      end)
    end

    # What must be so afterwards, whatever went first: both hold the login's
    # time, and nothing is left to send.
    defp agreed!(control, node) do
      assert %Device{
               sign_in_expires_at: at,
               sign_in_expiry_send: nil,
               sign_in_shorten_refused_at: nil
             } = Repo.get!(Device, node)

      assert_in_delta from_now(at), @period, 60
      assert held(control) == at
      assert DeviceExpiry.waiting() == %{unsent: 0, lapsed: 0}
    end

    test "leaves the login's time alone when an answer comes back for the older one", %{ada: ada} do
      at = in_days(10)
      node = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend).node_id
      old!(%Device{node_id: node}, 5)
      control = holding(in_days(5), nil, fn body -> not Map.has_key?(body, "shorten") end)

      {{bodies, waited?}, log} = with_log(fn -> login_meanwhile(ada, node) end)

      refute log =~ "ALARM"
      refute waited?
      assert Enum.all?(bodies, &(not Map.has_key?(&1, "shorten")))
      agreed!(control, node)
    end

    test "asks for no shortening to a time the login has replaced", %{ada: ada} do
      at = in_days(10)
      node = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend).node_id
      old!(%Device{node_id: node}, 5)
      # The claim holds a later time than the one on its way.
      control = holding(in_days(40), nil, fn body -> not Map.has_key?(body, "shorten") end)

      {{bodies, waited?}, log} = with_log(fn -> login_meanwhile(ada, node) end)

      refute log =~ "ALARM"
      refute waited?
      assert Enum.all?(bodies, &(not Map.has_key?(&1, "shorten")))
      agreed!(control, node)
    end

    # The one that went wrong: the login's renewal reached the control API
    # while a shorten to the older time was on its way, and the shorten then
    # brought the claim down with nothing left here to send.
    test "does not let a shorten on its way undo the login's renewal", %{ada: ada} do
      at = in_days(10)
      node = device!(ada, sign_in_expires_at: at, sign_in_expiry_send: :extend).node_id
      old!(%Device{node_id: node}, 5)
      control = holding(in_days(40), nil, &(&1["shorten"] == true))

      {{bodies, waited?}, log} = with_log(fn -> login_meanwhile(ada, node) end)

      refute log =~ "ALARM"
      assert waited?
      assert [%{"shorten" => true}] = Enum.filter(bodies, & &1["shorten"])
      agreed!(control, node)
    end

    test "does not let the shorten of a cut undo a login made after it", %{ada: ada} do
      was = in_days(170)
      node = device!(ada, sign_in_expires_at: was).node_id
      control = holding(was, nil, &(&1["shorten"] == true))

      assert DeviceExpiry.cut(30) == 1
      old!(%Device{node_id: node}, 5)

      {{bodies, waited?}, log} = with_log(fn -> login_meanwhile(ada, node) end)

      refute log =~ "ALARM"
      assert waited?
      assert [%{"shorten" => true}] = Enum.filter(bodies, & &1["shorten"])
      agreed!(control, node)
    end

    test "is one at a time: a second does not wait, sends nothing, and says that it is busy", %{
      ada: ada
    } do
      node =
        device!(ada, sign_in_expires_at: in_days(10), sign_in_expiry_send: :extend).node_id

      held_up(node)
      first = Task.async(fn -> DeviceExpiry.deliver(node) end)
      assert_receive {:in_flight, flying}, 5_000

      assert DeviceExpiry.deliver(node) == :busy
      refute waiting_here?()

      # A login's job puts itself off for a few seconds, a few times, and
      # then leaves the device to the minute's worker.
      assert DeviceExpiryDelivery.perform(job(node)) == {:snooze, 5}
      assert DeviceExpiryDelivery.perform(job(node, 4)) == {:snooze, 5}
      assert DeviceExpiryDelivery.perform(job(node, 5)) == :ok

      send(flying, :go)
      assert Task.await(first, 30_000) == :ok

      # One call was made, and the next delivery finds nothing left to send.
      assert DeviceExpiry.deliver(node) == :ok
      assert DeviceExpiryDelivery.perform(job(node)) == :ok
      assert [{^node, _only}] = expiry_calls()
    end

    test "is passed over by the minute's pass while another is on its way, counted, and met once",
         %{ada: ada} do
      [busy, next] =
        for minutes <- [20, 10] do
          old!(
            device!(ada, sign_in_expires_at: in_days(10), sign_in_expiry_send: :extend),
            minutes
          ).node_id
        end

      held_up(busy)
      first = Task.async(fn -> DeviceExpiry.deliver(busy) end)
      assert_receive {:in_flight, flying}, 5_000

      # It is the other delivery's to confirm: no alarm for it.
      {counts, log} = with_log(fn -> DeviceExpiry.deliver_waiting(budget_ms: 2_000) end)
      assert counts == %{sent: 1, failed: 0, busy: 1, waiting: 1, lapsed: 0}
      refute log =~ "ALARM"
      assert %Device{sign_in_expiry_send: nil} = Repo.get!(Device, next)

      send(flying, :go)
      assert Task.await(first, 30_000) == :ok
      assert DeviceExpiry.waiting() == %{unsent: 0, lapsed: 0}
      assert for({node, _call} <- expiry_calls(), do: node) == [busy, next]
    end

    # The queue as a started service has it: a second Oban on the same
    # table, with the queues the configuration gives, which the tests' own
    # Oban does not start. The job is its own process on its own connection.
    test "is told by the running queue once the login has committed, with nothing asked of it", %{
      ada: ada
    } do
      node = device!(ada, sign_in_expires_at: in_days(-3)).node_id
      Req.Test.set_req_test_to_shared()
      on_exit(&Req.Test.set_req_test_to_private/0)
      queues = Application.fetch_env!(:sixnet_accounts, Oban)[:queues]

      start_supervised!(
        {Oban,
         name: __MODULE__.Running,
         repo: Repo,
         queues: [sign_ins: queues[:sign_ins]],
         plugins: false,
         peer: false,
         stage_interval: 100}
      )

      assert {:ok, %{access_token: _text}} = poll(approved_login!(ada, %{"node_id" => node}))
      assert_receive {:control, %{method: "PUT", path: "/nodes/" <> rest}}, 5_000
      assert rest == node <> "/claim-expiry"

      assert Enum.any?(1..200, fn _try ->
               match?(%Device{sign_in_expiry_send: nil}, Repo.get!(Device, node)) or
                 (Process.sleep(25) && false)
             end)

      assert queued() == []
    end

    # Three logins on one device, each approved, picked up in the same moment
    # while the control API answers nothing.
    test "answers every poll of three logins on the device though the control API is silent, the newest token to its caller",
         %{ada: ada} do
      node = device!(ada, sign_in_expires_at: in_days(-3)).node_id
      ControlStub.answer_with(fn _call -> :no_answer end)
      logins = for _login <- 1..3, do: approved_login!(ada, %{"node_id" => node})

      answers = at_once(3, fn n -> poll(Enum.at(logins, n - 1)) end)
      assert [{:ok, _first}, {:ok, _second}, {:ok, _third}] = answers
      assert expiry_calls() == []

      # The device has one token left, the last issued, and the poll that
      # was answered with it is the one that holds it.
      assert [%CliToken{id: newest}] =
               Repo.all(from(t in CliToken, where: t.node_id == ^node and is_nil(t.revoked_at)))

      assert [{:ok, %CliToken{id: ^newest}, _account}] =
               for(
                 {:ok, %{access_token: text}} <- answers,
                 {:ok, _token, _account} = works <- [Tokens.authenticate("Bearer " <> text)],
                 do: works
               )

      refute DeviceExpiry.expired?(node)

      # Each login queued its job. None is confirmed, and the minute's pass
      # says so until the control API answers.
      assert queued() == [node, node, node]
      {counts, _log} = with_log(fn -> sign_in_jobs!() end)
      assert %{success: 3, failure: 0, snoozed: 0} = counts
      assert %Device{sign_in_expiry_send: :extend} = Repo.get!(Device, node)

      {counts, log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
      assert counts == %{sent: 0, failed: 1, busy: 0, waiting: 1, lapsed: 0}
      assert log =~ "ALARM device_expiry_undelivered"

      ControlStub.answer_with(fn _call -> :ok end)
      assert %{sent: 1, failed: 0, waiting: 0} = DeviceExpiry.deliver_waiting()
    end

    # A delivery holds a database connection while the control API answers,
    # and a connection held for longer than a transaction may be is taken
    # away: whatever the delivery does next raises.
    test "that outlasts its transaction does not raise, and does not stop the pass or its alarm",
         %{ada: ada} do
      Application.put_env(:sixnet_accounts, DeviceExpiry, transaction_ms: 300)
      on_exit(fn -> Application.delete_env(:sixnet_accounts, DeviceExpiry) end)

      [slow, next] =
        for minutes <- [20, 10] do
          old!(
            device!(ada, sign_in_expires_at: in_days(10), sign_in_expiry_send: :extend),
            minutes
          ).node_id
        end

      ControlStub.answer_with(fn %{path: "/nodes/" <> rest} ->
        if String.starts_with?(rest, slow), do: Process.sleep(1_500)
        :ok
      end)

      {counts, log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
      assert counts == %{sent: 1, failed: 1, busy: 0, waiting: 1, lapsed: 0}
      assert log =~ "a device's sign-in expiry delivery failed"
      assert log =~ "ALARM device_expiry_undelivered"
      assert %Device{sign_in_expiry_send: nil} = Repo.get!(Device, next)

      # It went to the back, as one that got no answer does, and a login's
      # job is answered the same way.
      assert %Device{sign_in_expiry_send: :extend, updated_at: tried} = Repo.get!(Device, slow)
      assert_in_delta from_now(tried), 0, 30
      {result, _log} = with_log(fn -> DeviceExpiryDelivery.perform(job(slow)) end)
      assert result == :ok

      # Within its time it is sent as ever.
      Application.delete_env(:sixnet_accounts, DeviceExpiry)
      assert DeviceExpiry.deliver(slow) == :ok
      assert DeviceExpiry.waiting() == %{unsent: 0, lapsed: 0}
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
      assert counts == %{sent: 3, failed: 2, busy: 0, waiting: 2, lapsed: 0}
      assert for({node, _call} <- expiry_calls(), do: node) == [silent, refused | fine]
      for node <- fine, do: assert(%Device{sign_in_expiry_send: nil} = Repo.get!(Device, node))

      # An operator is told how many.
      assert log =~ "ALARM device_expiry_undelivered"
      assert log =~ "failed: 2"
      assert log =~ "waiting: 2"

      # The next pass tries the two again, and every later one does.
      for _pass <- 1..2 do
        {counts, _log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
        assert counts == %{sent: 0, failed: 2, busy: 0, waiting: 2, lapsed: 0}
        assert for({node, _call} <- expiry_calls(), do: node) == [silent, refused]
      end

      ControlStub.answer_with(fn _call -> :ok end)
      {counts, log} = with_log(fn -> DeviceExpiry.deliver_waiting() end)
      assert counts == %{sent: 2, failed: 0, busy: 0, waiting: 0, lapsed: 0}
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
      assert counts == %{sent: 0, failed: 2, busy: 0, waiting: 2, lapsed: 1}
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

    # As a release that knows nothing of expiry writes one. Its times are
    # UTC, as every time this service writes is, whatever zone the database
    # session is in: a bare `now()` in a column with no zone is the session's.
    defp plain_device!(account, removed_at \\ nil) do
      id = UUIDv7.generate()

      Repo.query!(
        """
        INSERT INTO devices (node_id, account_id, name, first_seen_at, removed_at, inserted_at, updated_at)
        VALUES ($1, $2, 'laptop', now() AT TIME ZONE 'UTC', $3, now() AT TIME ZONE 'UTC',
                (now() AT TIME ZONE 'UTC') - interval '1 hour')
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
            sign_in_shorten_refused_at: DateTime.utc_now(),
            removed_at: if(unquote(whose) == :same, do: DateTime.utc_now())
          )

        id = row.node_id
        at = DateTime.add(DateTime.utc_now(), @period)
        listed = %{"claim_expires_at" => DateTime.to_iso8601(at), "claim_lapsed" => false}
        seen!(personal, ControlStub.node(id, ada.id, "fd06::1", listed))

        assert %Device{account_id: owner, removed_at: nil} = device = Repo.get!(Device, id)
        assert owner == ada.id
        assert {device.sign_in_expires_at, device.sign_in_expiry_send} == {at, nil}
        # The alarm's mark was the last claim's: a refusal for this one is told.
        assert device.sign_in_shorten_refused_at == nil
        ControlStub.expect_silence()
        assert DeviceExpiryWorker.perform(%Oban.Job{}) == :ok
      end
    end

    # Ending by going unused is only read. The row being live again must not
    # make a token that had ended work again.
    test "that was removed and is claimed again does not bring back a token that had ended", %{
      ada: ada,
      personal: personal
    } do
      [ended, in_use] =
        for unused_days <- [120, 10] do
          device = device!(ada, enrollment_id: UUIDv7.generate())
          {text, token} = cli_login!(ada, %{"node_id" => device.node_id})
          age(token, [:inserted_at, :last_used_at], unused_days * @day)

          # As the reader marks a node that left: its tokens are not ended.
          Repo.update_all(from(d in Device, where: d.node_id == ^device.node_id),
            set: [removed_at: DateTime.utc_now()]
          )

          %{node: device.node_id, text: text, token: token}
        end

      assert Tokens.authenticate("Bearer " <> ended.text) == :error
      assert {:ok, _token, _account} = Tokens.authenticate("Bearer " <> in_use.text)
      age(in_use.token, [:last_used_at], 10 * @day)

      for %{node: node} <- [ended, in_use] do
        Repo.update_all(State, set: [cursor: 0, anchor: nil])
        at = DateTime.add(DateTime.utc_now(), @period)
        listed = %{"claim_expires_at" => DateTime.to_iso8601(at), "claim_lapsed" => false}
        seen!(personal, ControlStub.node(node, ada.id, "fd06::1", listed))
        assert %Device{removed_at: nil, account_id: owner} = Repo.get!(Device, node)
        assert owner == ada.id
      end

      # The one that had ended has ended for good, and is no longer in the
      # way of a token that binds the device.
      refute Tokens.live?(ended.token.id)
      assert Tokens.authenticate("Bearer " <> ended.text) == :error
      assert %CliToken{revoked_at: %DateTime{}} = Repo.get!(CliToken, ended.token.id)

      # One that had not ended is left as it was.
      assert %CliToken{revoked_at: nil} = Repo.get!(CliToken, in_use.token.id)
      assert {:ok, _token, _account} = Tokens.authenticate("Bearer " <> in_use.text)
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

        hold!(ada, DateTime.add(now, -120), DateTime.add(now, 480))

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
        assert [%{assessed_at: %DateTime{}}] = holds(ada)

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
