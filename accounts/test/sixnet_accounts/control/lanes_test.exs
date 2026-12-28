defmodule SixnetAccounts.Control.LanesTest do
  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Control
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.DeliverWorker
  alias SixnetAccounts.Control.Lane
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Control.SweepWorker
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.NetworkBudget
  alias SixnetAccounts.Orgs.Share

  setup do
    {account, org} = networked!()
    %{account: account, org: org}
  end

  defp commands(org),
    do: Repo.all(from(c in Command, where: c.lane == ^org.id, order_by: [c.seq, c.inserted_at]))

  defp states(org), do: for(c <- commands(org), do: {c.kind, c.state})
  defp error(status, name), do: {status, %{error: name}}

  defp delivered!(org) do
    ControlStub.answer_with(fn _call -> :ok end)
    assert Lanes.deliver(org.id) == :done
    ControlStub.full_calls()
  end

  # The wait before the next try is over.
  defp due!(org) do
    Repo.update_all(from(c in Command, where: c.lane == ^org.id), set: [next_attempt_at: nil])
  end

  defp quietly(fun) do
    {result, log} = with_log(fun)
    {result, log}
  end

  describe "the first device's commands" do
    test "are the network, then the person and their membership", %{account: account, org: org} do
      assert Orgs.network_status(org) == :taking_effect
      calls = delivered!(org)

      assert [
               %{method: "PUT", path: "/networks/" <> network, body: body},
               %{method: "PUT", path: "/people/" <> person, body: %{"label" => label}},
               %{method: "PUT", path: membership, body: %{}}
             ] = calls

      assert network == org.id and person == account.id and label == account.label
      assert body == %{"name" => org.name, "slug" => org.slug}
      assert membership == "/networks/#{org.id}/members/#{account.id}"

      for call <- calls do
        assert call.authorization == "Bearer sixnet_#{ControlStub.tenant_id()}_test-secret"
        assert call.actor == %{kind: "user", id: account.id, display: account.label}
      end

      org = Repo.reload!(org)
      assert org.prefix == ControlStub.prefix(org.id)
      assert Orgs.network_status(org) == :in_force
    end

    test "are asked for once", %{account: account, org: org} do
      assert request_network!(account).id == org.id
      assert length(commands(org)) == 2
      assert Repo.all(from(d in "network_days", select: d.used)) == [1]
    end

    test "need an active account" do
      account = account!()
      state!(account, :closing)
      assert Repo.transact(fn -> Orgs.request_network(account) end) == {:error, :account_closed}
      assert Repo.aggregate(from(c in Command, where: c.account_id == ^account.id), :count) == 0
    end
  end

  describe "each answer" do
    test "lost: the same call goes again, the same in every byte", %{org: org} do
      ControlStub.answer_in_turn([:no_answer])
      assert Lanes.deliver(org.id) == {:later, 5}
      assert states(org) == [put_network: :unanswered, add_member: :queued]
      assert [first] = ControlStub.full_calls()
      assert [%{id: id} | _rest] = commands(org)
      assert first.key == "cmd:#{id}:0:network"

      # Not before its time.
      ControlStub.expect_silence()
      assert {:later, _seconds} = Lanes.deliver(org.id)

      due!(org)
      assert [^first | _rest] = delivered!(org)
      assert states(org) == [put_network: :delivered, add_member: :delivered]
    end

    test "5xx and a key in use: again later, each time after longer", %{org: org} do
      for {answer, wait} <- [
            {{500, %{}}, 5},
            {error(503, "unavailable"), 10},
            {error(409, "idempotency_key_in_use"), 20},
            {{:text, 502, "Bad gateway"}, 40}
          ] do
        ControlStub.answer_in_turn([answer])
        assert Lanes.deliver(org.id) == {:later, wait}
        assert [%{state: :unanswered} | _rest] = commands(org)
        due!(org)
      end

      [call | _rest] = delivered!(org)
      assert call.key =~ ~r/:0:network\z/
    end

    test "a wait is never over five minutes", %{org: org} do
      Repo.update_all(Command, set: [attempts: 500])
      ControlStub.answer_in_turn([:no_answer])
      assert Lanes.deliver(org.id) == {:later, 300}
    end

    test "lost halfway through a command: both calls go again", %{org: org} do
      ControlStub.answer_in_turn([:ok, :ok, :no_answer])
      assert {:later, 5} = Lanes.deliver(org.id)
      [_network, person, member] = ControlStub.full_calls()
      due!(org)
      assert [^person, ^member] = delivered!(org)
    end

    test "a slug that was taken: another command in its place, with another slug", %{org: org} do
      taken = {409, %{error: "invalid", fields: %{slug: ["has already been taken"]}}}
      ControlStub.answer_in_turn([taken, :ok, :ok, :ok])
      assert Lanes.deliver(org.id) == :done

      [first, second | _rest] = ControlStub.full_calls()
      refute first.body["slug"] == second.body["slug"]
      refute first.key == second.key
      assert Repo.reload!(org).slug == second.body["slug"]

      assert states(org) == [
               put_network: :cancelled,
               put_network: :delivered,
               add_member: :delivered
             ]

      assert [1, 1, 2] = for(c <- commands(org), do: c.seq)
    end

    test "every slug taken: it does not go on for ever", %{org: org} do
      ControlStub.answer_with(fn _call ->
        {409, %{error: "invalid", fields: %{slug: ["taken"]}}}
      end)

      assert {:later, _seconds} = Lanes.deliver(org.id)
      assert length(ControlStub.calls()) == 3
    end

    test "no room: it waits, the owner is told, an operator is alerted", %{org: org} do
      for answer <- [
            error(409, "network_limit"),
            error(503, "prefix_space_exhausted"),
            error(409, "prefix_space_exhausted")
          ] do
        ControlStub.answer_in_turn([answer])
        {result, log} = quietly(fn -> Lanes.deliver(org.id) end)
        assert {:later, _seconds} = result
        assert log =~ "ALARM no_room_for_network"
        assert [%{state: :waiting} | _rest] = commands(org)
        assert Orgs.network_status(org) == :no_room
        refute State.paused?()
        due!(org)
      end

      delivered!(org)
      assert Orgs.network_status(Repo.reload!(org)) == :in_force
    end

    test "closed: cancelled if it is closed here too, and otherwise our mistake", %{
      account: account,
      org: org
    } do
      delivered!(org)
      add!(org, account)
      org |> Ecto.Changeset.change(closed_at: DateTime.utc_now()) |> Repo.update!()
      ControlStub.answer_in_turn([:ok, error(409, "network_closed")])
      assert Lanes.deliver(org.id) == :done
      assert List.last(commands(org)).state == :cancelled
    end

    test "our mistake: the lane stops, and nothing overtakes", %{account: account, org: org} do
      for answer <- [
            error(422, "idempotency_key_reused"),
            error(422, "invalid_idempotency_key"),
            error(422, "invalid"),
            error(409, "no_gateway"),
            error(409, "network_closed")
          ] do
        ControlStub.answer_in_turn([answer])
        {result, log} = quietly(fn -> Lanes.deliver(org.id) end)
        assert result == :stopped
        assert log =~ "ALARM lane_stopped"
        assert Orgs.network_status(org) == :held

        ControlStub.expect_silence()
        remove!(org, account)
        assert Lanes.deliver(org.id) == :stopped
        assert Commands.due_lanes() == []
        assert Commands.stopped_lanes() == 1
        refute State.paused?()

        Repo.update_all(Lane, set: [stopped_at: nil])
      end
    end

    test "another lane goes on when one has stopped", %{org: org} do
      {_bob, other} = networked!()
      ControlStub.answer_in_turn([error(422, "invalid")])
      quietly(fn -> assert Lanes.deliver(org.id) == :stopped end)
      delivered!(other)
    end

    test "a refused credential: everything stops", %{org: org} do
      {_bob, other} = networked!()

      for answer <- [error(401, "unauthorized"), error(429, "rate_limited")] do
        ControlStub.answer_in_turn([answer])
        {result, log} = quietly(fn -> Lanes.deliver(org.id) end)
        assert result == :paused
        assert log =~ "ALARM control_paused"
        assert State.paused?()
        assert [%{state: :waiting}, %{state: :queued}] = commands(org)

        ControlStub.expect_silence()
        assert Lanes.deliver(org.id) == :paused
        assert Lanes.deliver(other.id) == :paused
        assert Orgs.network_status(other) == :held
        Repo.update_all(State, set: [paused_at: nil, paused_reason: nil])
      end
    end

    test "something we were told of is not found: everything stops", %{org: org} do
      for answers <- [
            [error(404, "not_found")],
            [:ok, error(404, "not_found")],
            [{200, %{id: org.id, removed_at: nil}}, :ok, error(404, "not_found")]
          ] do
        Repo.update_all(Command, set: [state: :queued])
        Repo.update_all(State, set: [paused_at: nil])
        ControlStub.answer_in_turn(answers)
        {result, _log} = quietly(fn -> Lanes.deliver(org.id) end)
        assert result == :paused
      end
    end

    test "a person who is gone for good there pauses", %{account: account, org: org} do
      gone = {200, %{id: account.id, removed_at: DateTime.utc_now()}}
      ControlStub.answer_in_turn([:ok, gone])
      {result, _log} = quietly(fn -> Lanes.deliver(org.id) end)
      assert result == :paused
      assert [%{state: :delivered}, %{state: :waiting}] = commands(org)
    end

    test "an add for somebody who is leaving is refused, and the lane goes on", %{
      account: account,
      org: org
    } do
      remove!(org, account)
      state!(account, :closing)
      ControlStub.answer_in_turn([:ok, error(404, "not_found"), error(404, "not_found")])
      assert Lanes.deliver(org.id) == :done

      assert states(org) == [
               put_network: :delivered,
               add_member: :refused,
               remove_member: :delivered
             ]
    end

    test "what is kept of an answer is its status and the error's name", %{org: org} do
      ControlStub.answer_in_turn([{503, %{error: "unavailable", preauth_key: "hskey-secret"}}])
      Lanes.deliver(org.id)

      assert [%{last_answer: %{"status" => 503, "error" => "unavailable"} = kept} | _rest] =
               commands(org)

      assert map_size(kept) == 2
    end
  end

  describe "a removal that is not found" do
    setup %{org: org} do
      delivered!(org)
      :ok
    end

    test "pauses when we know the member was there", %{account: account, org: org} do
      remove!(org, account)
      ControlStub.answer_in_turn([error(404, "not_found")])
      {result, _log} = quietly(fn -> Lanes.deliver(org.id) end)
      assert result == :paused
      refute List.last(commands(org)).state == :delivered
    end

    test "is delivered when an earlier try may have done it", %{account: account, org: org} do
      remove!(org, account)

      ControlStub.answer_in_turn([:no_answer])
      Lanes.deliver(org.id)
      due!(org)
      ControlStub.answer_in_turn([error(404, "not_found")])
      assert Lanes.deliver(org.id) == :done
      assert %{state: :delivered, lost_answer: true} = List.last(commands(org))
    end

    test "is delivered when a worker died before hearing the answer", %{
      account: account,
      org: org
    } do
      command = remove!(org, account)
      # What such a worker leaves behind: the call begun, and no end to it.
      now = DateTime.utc_now()

      Repo.update_all(from(c in Command, where: c.id == ^command.id),
        set: [state: :unanswered, first_sent_at: now, last_sent_at: now]
      )

      ControlStub.answer_in_turn([error(404, "not_found")])
      assert Lanes.deliver(org.id) == :done
    end

    test "is delivered when it has been removed since it was added", %{account: account, org: org} do
      remove!(org, account)
      delivered!(org)
      remove!(org, account)
      ControlStub.answer_in_turn([error(404, "not_found")])
      assert Lanes.deliver(org.id) == :done
    end

    test "pauses for a device an event named", %{account: account, org: org} do
      claim = Ecto.UUID.generate()
      device = device!(account, removed_at: DateTime.utc_now(), enrollment_id: claim)
      command!(fn -> Commands.remove_device(org, device, nil) end)
      ControlStub.answer_in_turn([error(404, "not_found")])
      {result, _log} = quietly(fn -> Lanes.deliver(org.id) end)
      assert result == :paused
      assert ControlStub.calls() == [{"DELETE", "/enrollments/#{claim}"}]
    end

    test "that a proxy answered is not taken for gone", %{account: account, org: org} do
      remove!(org, account)
      ControlStub.answer_in_turn([{:text, 404, "404 page not found"}])
      {result, _log} = quietly(fn -> Lanes.deliver(org.id) end)
      assert result == :paused
      refute List.last(commands(org)).state == :delivered
    end
  end

  describe "removing a device" do
    setup %{org: org} do
      delivered!(org)
      :ok
    end

    # The personal network lists `nodes`, and finds each.
    defp network_with(nodes) do
      ControlStub.answer_with(fn
        %{method: "GET", path: "/networks/" <> rest} = call ->
          case String.split(rest, "/") do
            [_network, "nodes", id] ->
              case Enum.find(nodes, &(&1["node_id"] == id)) do
                nil -> {404, %{error: "not_found"}}
                node -> {200, node}
              end

            _other ->
              ControlStub.success(call)
          end

        %{method: "DELETE", path: "/enrollments/" <> claim} ->
          node = Enum.find(nodes, &(&1["enrollment_id"] == claim))
          {200, %{id: claim, status: "revoked", node_id: node && node["node_id"]}}

        call ->
          ControlStub.success(call)
      end)
    end

    defp deliver!(org) do
      ControlStub.full_calls()
      assert Lanes.deliver(org.id) == :done
      ControlStub.calls()
    end

    test "takes back the enrolment that made the claim, and marks that claim removed", %{
      account: account,
      org: org
    } do
      claim = Ecto.UUID.generate()
      device = device!(account, enrollment_id: claim)
      command = command!(fn -> Commands.remove_device(org, device, nil) end)
      assert command.body == %{"node_id" => device.node_id, "enrollment_id" => claim}

      network_with([])
      assert deliver!(org) == [{"DELETE", "/enrollments/#{claim}"}]
      assert Repo.reload!(device).removed_at
    end

    # The removal waited: the lane was busy, or the service was paused. By the
    # time it is delivered the machine has been given to somebody else, by
    # an enrolment of theirs. A device is one node whoever has it.
    test "queued for a claim that is over leaves the node's next owner alone", %{
      account: account,
      org: org
    } do
      device = device!(account)
      command!(fn -> Commands.remove_device(org, device, nil) end)

      other = account!()

      Repo.update_all(from(d in SixnetAccounts.Orgs.Device, where: d.node_id == ^device.node_id),
        set: [account_id: other.id, name: "theirs"]
      )

      # The account's own network has no such node any more.
      network_with([])
      calls = deliver!(org)

      # Nothing was taken away, and above all not by the node's id.
      refute {"DELETE", "/networks/#{org.id}/nodes/#{device.node_id}"} in calls
      assert calls == [{"GET", "/networks/#{org.id}/nodes/#{device.node_id}"}]

      assert %{account_id: owner, removed_at: nil} = Repo.reload!(device)
      assert owner == other.id
    end

    test "that names its claim leaves the next owner alone without reading anything", %{
      account: account,
      org: org
    } do
      claim = Ecto.UUID.generate()
      device = device!(account, enrollment_id: claim)
      command!(fn -> Commands.remove_device(org, device, nil) end)

      other = account!()
      theirs = Ecto.UUID.generate()

      Repo.update_all(from(d in SixnetAccounts.Orgs.Device, where: d.node_id == ^device.node_id),
        set: [account_id: other.id, enrollment_id: theirs]
      )

      network_with([])
      assert deliver!(org) == [{"DELETE", "/enrollments/#{claim}"}]

      assert %{account_id: owner, enrollment_id: ^theirs, removed_at: nil} = Repo.reload!(device)
      assert owner == other.id
    end

    test "leaves the account's own later claim on the same node alone", %{
      account: account,
      org: org
    } do
      claim = Ecto.UUID.generate()
      device = device!(account, enrollment_id: claim)
      command!(fn -> Commands.remove_device(org, device, nil) end)

      # Let go of some other way and given to the account again since.
      again = Ecto.UUID.generate()

      Repo.update_all(from(d in SixnetAccounts.Orgs.Device, where: d.node_id == ^device.node_id),
        set: [enrollment_id: again]
      )

      network_with([])
      assert deliver!(org) == [{"DELETE", "/enrollments/#{claim}"}]
      assert %{enrollment_id: ^again, removed_at: nil} = Repo.reload!(device)
    end

    test "of a row that names no claim reads the account's claim, and takes that back", %{
      account: account,
      org: org
    } do
      device = device!(account)
      command!(fn -> Commands.remove_device(org, device, nil) end)
      claim = ControlStub.claim_of(device.node_id)

      network_with([ControlStub.node(device.node_id, account.id, "fd06::1")])

      assert deliver!(org) == [
               {"GET", "/networks/#{org.id}/nodes/#{device.node_id}"},
               {"DELETE", "/enrollments/#{claim}"}
             ]

      assert Repo.reload!(device).removed_at
    end

    # A control API from before it named the enrolment of a claim. A claim is
    # let go of by its enrolment and in no other way: deleting the node would
    # take it from whoever has it when the call lands.
    test "removes nothing where the control API names no enrolment, and tells an operator", %{
      account: account,
      org: org
    } do
      device = device!(account)
      command = command!(fn -> Commands.remove_device(org, device, nil) end)

      listed =
        device.node_id
        |> ControlStub.node(account.id, "fd06::1")
        |> Map.delete("enrollment_id")

      network_with([listed])

      log =
        capture_log(fn ->
          assert deliver!(org) == [{"GET", "/networks/#{org.id}/nodes/#{device.node_id}"}]
        end)

      assert log =~ "ALARM device_removal_needs_attention"
      assert log =~ command.id
      refute log =~ account.email

      assert Repo.reload!(command).state == :refused
      refute Repo.reload!(device).removed_at
      refute Commands.removing_device?(org, device)

      # The device is still hers, and is shown to her as needing attention.
      assert Repo.reload!(device).removal_refused_at

      assert [%{removing: false, needs_attention: true}] =
               SixnetAccounts.Cli.Devices.list(account, live: false)
    end

    # A removal of it was refused once. The control API names the enrolment
    # now, she asks again, and this time the claim is let go of.
    test "takes off the mark an earlier refusal left, when it takes effect", %{
      account: account,
      org: org
    } do
      device = device!(account, removal_refused_at: DateTime.utc_now())
      command!(fn -> Commands.remove_device(org, device, nil) end)
      network_with([ControlStub.node(device.node_id, account.id, "fd06::1")])
      deliver!(org)

      assert %{removed_at: %DateTime{}, removal_refused_at: nil} = Repo.reload!(device)
    end
  end

  describe "a share" do
    setup %{account: account, org: org} do
      delivered!(org)
      share = share!(org, account)
      %{share: share, command: command!(fn -> Commands.share_port(org, share, nil) end)}
    end

    test "is declared and approved, and closed by the id that gave", %{org: org, share: share} do
      node = "/networks/#{org.id}/nodes/#{share.node_id}/services/22"
      service = "/networks/#{org.id}/services/#{ControlStub.service_id()}"
      assert [%{path: ^node, body: %{"kind" => "ssh"}}, %{path: approval}] = delivered!(org)
      assert approval == service <> "/approval"
      assert Repo.reload!(share).service_id == ControlStub.service_id()

      command!(fn -> Commands.unshare_port(org, share, nil) end)
      assert [%{method: "DELETE", path: ^service}] = delivered!(org)
    end

    test "is refused for what only the person can change, and the lane goes on", %{
      account: account,
      org: org,
      command: command
    } do
      add!(org, account)

      for answer <- [
            error(404, "not_found"),
            error(409, "node_not_active"),
            error(409, "port_taken"),
            error(422, "kind_not_allowed")
          ] do
        Repo.update_all(from(c in Command, where: c.id == ^command.id), set: [state: :queued])
        Repo.update_all(from(c in Command, where: c.seq > ^command.seq), set: [state: :queued])
        ControlStub.answer_in_turn([answer, :ok, :ok])
        assert Lanes.deliver(org.id) == :done

        assert [{:share_port, :refused}, {:add_member, :delivered}] =
                 org |> states() |> Enum.take(-2)
      end
    end

    test "whose service is not known is looked for by its port", %{org: org, share: share} do
      Repo.update_all(Command, set: [state: :cancelled])
      command!(fn -> Commands.unshare_port(org, share, nil) end)

      found = [
        %{id: UUIDv7.generate(), port: 80, state: "approved"},
        %{id: ControlStub.service_id(), port: 22, state: "approved"}
      ]

      ControlStub.answer_in_turn([{200, %{services: found}}, :ok])
      assert Lanes.deliver(org.id) == :done
      assert [look, %{method: "DELETE", path: path}] = ControlStub.full_calls()
      assert %{method: "GET", query: query, key: nil} = look
      assert query == "node_id=#{share.node_id}"
      assert String.ends_with?(path, ControlStub.service_id())
    end

    test "that never reached the control API needs no closing", %{org: org, share: share} do
      Repo.update_all(Command, set: [state: :cancelled])
      command!(fn -> Commands.unshare_port(org, share, nil) end)
      ControlStub.answer_in_turn([:ok])
      assert Lanes.deliver(org.id) == :done
      assert List.last(commands(org)).state == :delivered
      assert Repo.aggregate(Share, :count) == 1
    end
  end

  describe "the lease" do
    test "keeps other workers out until it runs out", %{org: org} do
      hold = fn offset ->
        Repo.update_all(Lane,
          set: [
            lease_token: Ecto.UUID.generate(),
            lease_expires_at: DateTime.add(DateTime.utc_now(), offset)
          ]
        )
      end

      hold.(30)
      ControlStub.expect_silence()
      assert Lanes.deliver(org.id) == :busy
      assert Commands.due_lanes() == []

      hold.(-1)
      assert Commands.due_lanes() == [org.id]
      delivered!(org)
      assert [%{lease_token: nil, lease_expires_at: nil}] = Repo.all(Lane)
    end

    test "is about a minute, by the database's clock, and renewed before each call", %{org: org} do
      ControlStub.answer_with(fn _call ->
        %{lease_expires_at: at} = Repo.get!(Lane, org.id)
        assert DateTime.diff(at, DateTime.utc_now()) in 55..61
        # As if the call before had taken most of it.
        Repo.update_all(Lane, set: [lease_expires_at: DateTime.add(DateTime.utc_now(), 5)])
        :ok
      end)

      assert Lanes.deliver(org.id) == :done
    end

    test "a worker that lost it records nothing", %{org: org} do
      ControlStub.answer_with(fn _call ->
        # Another worker takes the lane while this one waits for its answer.
        Repo.update_all(Lane, set: [lease_token: Ecto.UUID.generate()])
        :ok
      end)

      assert Lanes.deliver(org.id) == :busy
      assert [%{state: :unanswered, last_answer: nil}, %{state: :queued}] = commands(org)
      assert Repo.reload!(org).prefix == nil
      assert length(ControlStub.calls()) == 1
      # It did not give away what is no longer its own.
      assert [%{lease_token: token}] = Repo.all(Lane)
      assert token
    end

    test "an answer to a key that has been replaced is ignored", %{org: org} do
      ControlStub.answer_with(fn _call ->
        Repo.update_all(Command, inc: [key_epoch: 1])
        :ok
      end)

      assert Lanes.deliver(org.id) == :busy
      assert [%{state: :unanswered, key_epoch: 1} | _rest] = commands(org)
    end

    test "a pause between taking the lane and calling leaves the command unsent", %{
      account: account,
      org: org
    } do
      # The first command's answer arrives, and then somebody pauses.
      ControlStub.answer_with(fn _call ->
        quietly(fn -> State.pause("an operator") end)
        :ok
      end)

      assert Lanes.deliver(org.id) == :paused

      assert [%{state: :delivered}, %{state: :queued, first_sent_at: nil, lost_answer: false}] =
               commands(org)

      assert account
    end
  end

  describe "a key's age" do
    setup %{org: org} do
      ControlStub.answer_in_turn([:no_answer])
      Lanes.deliver(org.id)
      ControlStub.full_calls()
      due!(org)
      %{command: hd(commands(org))}
    end

    @day 86_400

    test "changes nothing for six days", %{org: org, command: command} do
      age(command, [:first_sent_at, :last_sent_at, :last_ended_at], 6 * @day - 60)
      assert [%{key: key} | _rest] = delivered!(org)
      assert key == "cmd:#{command.id}:0:network"
    end

    test "gives it a new one after that", %{org: org, command: command} do
      age(command, [:first_sent_at, :last_sent_at, :last_ended_at], 6 * @day)
      assert [%{key: key} | _rest] = delivered!(org)
      assert key == "cmd:#{command.id}:1:network"
      assert [%{key_epoch: 1, state: :delivered, first_sent_at: again} | _rest] = commands(org)
      assert DateTime.diff(DateTime.utc_now(), again) < 5
    end

    test "waits until the last call has been over for five minutes, and sends nothing", %{
      org: org,
      command: command
    } do
      age(command, [:first_sent_at], 6 * @day)
      command = age(command, [:last_sent_at, :last_ended_at], 290)
      ControlStub.expect_silence()
      assert {:later, seconds} = Lanes.deliver(org.id)
      assert seconds in 8..12

      age(command, [:last_sent_at, :last_ended_at], 12)
      assert [%{key: key} | _rest] = delivered!(org)
      assert key =~ ":1:"
    end

    test "counts a call whose end was never recorded as lasting its full time", %{
      org: org,
      command: command
    } do
      age(command, [:first_sent_at], 6 * @day)
      age(command, [:last_sent_at], 310)
      Repo.update_all(Command, set: [last_ended_at: nil])
      ControlStub.expect_silence()
      assert {:later, seconds} = Lanes.deliver(org.id)
      assert seconds in 3..7
    end
  end

  describe "removing a person" do
    test "waits for every lane that names them", %{account: account, org: org} do
      {_bob, other} = networked!()
      remove!(org, account)
      add!(other, account)
      remove!(other, account)
      state!(account, :closing)
      command!(fn -> Commands.remove_person(account.id, nil) end)

      ControlStub.expect_silence()
      assert {:later, _seconds} = Lanes.deliver(account.id)
      delivered!(org)
      ControlStub.expect_silence()
      assert {:later, _seconds} = Lanes.deliver(account.id)
      delivered!(other)

      assert [%{method: "DELETE", path: path}] = delivered!(%{id: account.id})
      assert path == "/people/#{account.id}"
    end

    test "of whom the control API never heard is done" do
      account = account!()
      state!(account, :closing)
      command!(fn -> Commands.remove_person(account.id, nil) end)
      ControlStub.answer_in_turn([error(404, "not_found")])
      assert Lanes.deliver(account.id) == :done
    end

    test "whom it was told of, and does not know, pauses", %{account: account, org: org} do
      delivered!(org)
      command!(fn -> Commands.remove_person(account.id, nil) end)
      ControlStub.answer_in_turn([error(404, "not_found")])
      {result, _log} = quietly(fn -> Lanes.deliver(account.id) end)
      assert result == :paused
    end
  end

  describe "the ways a lane is delivered" do
    test "the request does it when the answer is quick", %{org: org} do
      ControlStub.answer_with(fn _call -> :ok end)
      assert Control.deliver([org.id]) == :in_force
      assert Orgs.network_status(Repo.reload!(org)) == :in_force
    end

    test "the request stops waiting, and what it began goes on", %{org: org} do
      was = Application.fetch_env!(:sixnet_accounts, Control)
      Application.put_env(:sixnet_accounts, Control, Keyword.put(was, :request_wait_ms, 20))
      on_exit(fn -> Application.put_env(:sixnet_accounts, Control, was) end)
      test = self()

      ControlStub.answer_with(fn _call ->
        send(test, {:calling, self()})
        receive do: (:answer -> :ok)
      end)

      assert Control.deliver([org.id]) == :taking_effect
      # The network, the person and the membership.
      for _call <- 1..3 do
        assert_receive {:calling, pid}, 1_000
        send(pid, :answer)
      end

      wait_until(fn -> Orgs.network_status(org) == :in_force end)
    end

    test "a job written with the command does it when the request did not", %{org: org} do
      assert [%Oban.Job{args: %{"lane" => lane}, state: "scheduled"}] = jobs()
      assert lane == org.id

      ControlStub.answer_in_turn([:no_answer])
      assert perform(lane) == {:snooze, 5}
      due!(org)
      ControlStub.answer_with(fn _call -> :ok end)
      assert perform(lane) == :ok
    end

    test "no job is left when a change is undone", %{account: account, org: org} do
      Repo.delete_all(Oban.Job)

      Repo.transact(fn ->
        Commands.remove_member(org, account.id, nil)
        {:error, :undone}
      end)

      assert jobs() == []
      assert length(commands(org)) == 2
    end

    test "the sweep finds what both left behind", %{org: org} do
      Repo.delete_all(Oban.Job)
      assert SweepWorker.perform(%Oban.Job{}) == :ok
      assert [%{args: %{"lane" => lane}, state: "available"}] = jobs()
      assert lane == org.id

      # Not what has to wait, and nothing while paused.
      Repo.delete_all(Oban.Job)
      Repo.update_all(Command, set: [next_attempt_at: DateTime.add(DateTime.utc_now(), 60)])
      SweepWorker.perform(%Oban.Job{})
      assert jobs() == []
      due!(org)
      quietly(fn -> State.pause("an operator") end)
      SweepWorker.perform(%Oban.Job{})
      assert jobs() == []
    end

    test "the sweep says when a removal is over a minute late, paused or not", %{
      account: account,
      org: org
    } do
      command = remove!(org, account)
      assert {:ok, log} = quietly(fn -> SweepWorker.perform(%Oban.Job{}) end)
      refute log =~ "removal_late"
      age(command, [:inserted_at], 61)
      quietly(fn -> State.pause("an operator") end)
      assert {:ok, log} = quietly(fn -> SweepWorker.perform(%Oban.Job{}) end)
      assert log =~ "ALARM removal_late"
    end
  end

  test "an operator is alerted as networks are used up" do
    was = Application.fetch_env!(:sixnet_accounts, NetworkBudget)
    Application.put_env(:sixnet_accounts, NetworkBudget, new_networks_per_day: 5, max_networks: 4)
    on_exit(fn -> Application.put_env(:sixnet_accounts, NetworkBudget, was) end)

    # One was made in the setup, the first quarter of four.
    {_result, log} = quietly(&networked!/0)
    assert log =~ "networks_ever_made [used: 2, limit: 4, percent: 50]"
    refute log =~ "percent: 25"
    {_result, log} = quietly(&networked!/0)
    assert log =~ "percent: 75"
    refute log =~ "new_networks_today"
    {_result, log} = quietly(&networked!/0)
    assert log =~ "percent: 90"
    assert log =~ "new_networks_today [used: 4, limit: 5]"
    networked!()

    account = account!()

    assert Repo.transact(fn -> Orgs.request_network(account) end) ==
             {:error, :no_networks_left_today}

    assert Orgs.network_status(Orgs.personal(account)) == :none
  end

  defp jobs, do: Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(DeliverWorker)))
  defp perform(lane), do: DeliverWorker.perform(%Oban.Job{args: %{"lane" => lane}})

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("it did not happen")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end
