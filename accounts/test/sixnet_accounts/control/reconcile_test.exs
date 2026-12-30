defmodule SixnetAccounts.Control.ReconcileTest do
  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias SixnetAccounts.Control.Anchor
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.Lane
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Share
  alias SixnetAccounts.Release

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    :ok
  end

  # An account whose personal network is in force there.
  defp settled! do
    {account, org} = networked!()
    assert Lanes.deliver(org.id) == :done
    {account, Repo.reload!(org)}
  end

  # An organisation made on purpose, which the next change adds a page for.
  defp org!(owner, fields \\ []) do
    org =
      Repo.insert!(
        struct!(
          %Org{
            name: "Acme",
            slug: "acme-#{System.unique_integer([:positive])}",
            network_requested_at: DateTime.utc_now(),
            prefix: "fd06:6e7:0:9::/80"
          },
          fields
        )
      )

    membership!(org, owner, role: :owner)
    org
  end

  defp pause!, do: capture_log(fn -> State.pause("the database was restored") end)

  defp reconcile!(tenant \\ ControlStub.tenant_id()) do
    ControlStub.full_calls()
    {output, _log} = with_log(fn -> capture_io(fn -> Release.reconcile_control(tenant) end) end)
    output
  end

  defp refused!(tenant \\ ControlStub.tenant_id()) do
    before = Repo.all(from(c in Command, order_by: c.id))
    error = assert_raise RuntimeError, fn -> Release.reconcile_control(tenant) end
    assert Repo.all(from(c in Command, order_by: c.id)) == before
    error.message
  end

  defp report, do: with_io(&Release.control_report/0) |> elem(0)

  defp written(lane) do
    Repo.all(
      from(c in Command,
        where: c.lane == ^lane and c.reconciling,
        order_by: c.seq,
        select: {c.kind, c.account_id}
      )
    )
  end

  # The control API as it has these services, each in its own network.
  defp there(services) do
    ControlStub.answer_with(fn call ->
      case {call.method, String.split(call.path, "/", trim: true)} do
        {"GET", ["networks", id, "services"]} -> {200, %{services: services[id] || []}}
        _other -> :ok
      end
    end)
  end

  defp service(share, state, fields \\ %{}) do
    Map.merge(
      %{
        id: share.service_id || UUIDv7.generate(),
        node_id: share.node_id,
        port: share.port,
        kind: share.kind,
        state: state
      },
      fields
    )
  end

  defp deliver_all do
    for lane <- Commands.due_lanes(), do: Lanes.deliver(lane)
  end

  describe "the report" do
    test "says that all is well, and changes nothing" do
      {_account, org} = settled!()
      before = Repo.get!(State, 1)

      assert %{
               tenant: :ok,
               paused: nil,
               networks_made: 1,
               networks_found: 1,
               missing_networks: []
             } = seen = report()

      assert seen.tenant_id == ControlStub.tenant_id()
      assert Repo.get!(State, 1) == before
      assert {"GET", "/networks/#{org.id}"} in ControlStub.calls()
    end

    # A database that has no state row yet, or one with no tenant recorded:
    # the report still reads, and still leaves it so.
    test "writes nothing where no tenant is recorded yet, and shows the credential's" do
      {account, org} = settled!()

      Repo.update_all(State, set: [tenant_id: nil])
      before = Repo.get!(State, 1)
      assert %{tenant: :ok, networks_found: 1} = seen = report()
      assert seen.tenant_id == ControlStub.tenant_id()
      assert Repo.get!(State, 1) == before

      Repo.delete_all(State)
      assert %{tenant: :ok, paused: nil, networks_found: 1} = seen = report()
      assert seen.tenant_id == ControlStub.tenant_id()
      assert Repo.all(State) == []
      assert {"GET", "/networks/#{org.id}"} in ControlStub.calls()

      # And so does the list of what joined in a historical hold.
      now = DateTime.utc_now()

      account
      |> Ecto.Changeset.change(
        enrolment_hold_historical_from: DateTime.add(now, -600),
        enrolment_hold_historical_until: now
      )
      |> Repo.update!()

      assert %{accounts: 1, unanswered: []} = SixnetAccounts.Control.HistoricalHolds.report()
      assert {"GET", "/networks/#{org.id}/nodes"} in ControlStub.calls()
      assert Repo.all(State) == []
    end

    test "reads while paused, and only reads" do
      settled!()
      ControlStub.full_calls()
      pause!()
      assert %{paused: "the database was restored", networks_found: 1} = report()
      assert Enum.all?(ControlStub.calls(), &match?({"GET", _path}, &1))
    end

    test "names what is missing there, what we do not know, and what should be gone" do
      {account, org} = settled!()
      {_bob, gone} = settled!()
      removed = device!(account, removed_at: DateTime.utc_now())
      kept = device!(account)
      stranger = UUIDv7.generate()

      nodes = [
        %{node_id: removed.node_id, owner: %{kind: "user", id: account.id}},
        %{node_id: kept.node_id, owner: %{kind: "user", id: account.id}},
        %{node_id: stranger, owner: %{kind: "user", id: UUIDv7.generate()}},
        # The platform's gateway is in every network.
        %{node_id: UUIDv7.generate(), owner: %{kind: "machine", id: UUIDv7.generate()}}
      ]

      ControlStub.answer_with(fn call ->
        cond do
          call.path == "/networks/#{gone.id}" -> {404, %{error: "not_found"}}
          String.ends_with?(call.path, "/nodes") -> {200, %{nodes: nodes}}
          true -> :ok
        end
      end)

      seen = report()
      assert seen.missing_networks == [gone.id]
      assert seen.unknown_nodes == [%{node_id: stranger, network_id: org.id}]
      assert seen.removed_devices_active == [removed.node_id]
    end

    test "counts the shares that reconciling would withdraw, and withdraws none" do
      {ada, org} = settled!()
      [open, closed, unknown] = for port <- 1..3, do: share!(org, ada, port: port)
      asked = share!(org, ada, port: 4)
      command!(fn -> Commands.share_port(org, asked, nil) end)
      shares = Repo.all(from(s in Share, order_by: s.id))

      there(%{org.id => [service(open, "approved"), service(closed, "removed")]})
      assert %{shares_to_withdraw: 2, unanswered: []} = report()
      assert Repo.all(from(s in Share, order_by: s.id)) == shares
      refute Repo.reload!(unknown).removed_at

      # A network that is not there has none of them.
      ControlStub.answer_with(fn _call -> {404, %{error: "not_found"}} end)
      assert %{shares_to_withdraw: 3} = report()

      # Of one that did not answer, nothing is said.
      ControlStub.answer_with(fn call ->
        if call.path =~ "/services", do: :no_answer, else: :ok
      end)

      assert %{shares_to_withdraw: 0, unanswered: [_org]} = report()
    end

    test "asks nothing with a credential that names another tenant" do
      settled!()
      ControlStub.full_calls()
      ControlStub.configure(credential: "sixnet_0193a000-0000-7000-8000-0000000000ff_x")
      assert %{tenant: {:error, _reason}, networks_made: 0} = report()
      assert ControlStub.calls() == []
    end
  end

  describe "reconciling is refused" do
    test "unless paused, for this tenant, with answers about networks it knows" do
      {_account, org} = settled!()
      assert refused!() =~ "not paused"
      pause!()
      assert refused!("0193a000-0000-7000-8000-0000000000ff") =~ "tenant is not"

      ControlStub.answer_with(fn _call -> {404, %{error: "not_found"}} end)
      assert refused!() =~ "none of the networks"

      ControlStub.answer_with(fn _call -> :no_answer end)
      assert refused!() =~ "did not answer"

      ControlStub.answer_with(fn _call -> {401, %{error: "unauthorized"}} end)
      assert refused!() =~ "did not answer"

      # Its services are read as well, and all of it must be answered.
      for answer <- [
            :no_answer,
            {404, %{error: "not_found"}},
            {503, %{error: "unavailable"}},
            {200, %{services: nil}}
          ] do
        ControlStub.answer_with(fn call ->
          if call.path == "/networks/#{org.id}/services", do: answer, else: :ok
        end)

        assert refused!() =~ "did not answer"
      end

      ControlStub.answer_with(fn _call -> :ok end)
      ControlStub.full_calls()

      Repo.update_all(from(l in Lane, where: l.lane == ^org.id),
        set: [lease_expires_at: DateTime.add(DateTime.utc_now(), 30)]
      )

      # Nothing is read before that call has ended: it may change what is read.
      assert refused!() =~ "still being made"
      assert ControlStub.calls() == []

      Repo.update_all(from(l in Lane, where: l.lane == ^org.id), set: [lease_expires_at: nil])

      ControlStub.configure(credential: "sixnet_0193a000-0000-7000-8000-0000000000ff_x")
      assert refused!("0193a000-0000-7000-8000-0000000000ff") =~ "another tenant"
      assert State.paused?()
    end
  end

  describe "reconciling" do
    test "replaces every unfinished command with the state as it is now, and resumes" do
      {ada, org} = settled!()
      add!(org, ada)
      stale = remove!(org, ada)

      Repo.update_all(from(l in Lane, where: l.lane == ^org.id),
        set: [stopped_at: DateTime.utc_now(), stopped_reason: "422"]
      )

      Anchor.keep(%{"position" => 9, "record_id" => "r", "occurred_at" => "t"})
      pause!()

      assert reconcile!() =~ "resumed: 2 commands written"
      assert Repo.reload!(stale).state == :cancelled
      assert written(org.id) == [put_network: nil, add_member: ada.id]
      # The events are read again from the start.
      assert %{paused_at: nil, cursor: 0, anchor: nil} = State.get()
      assert Commands.stopped_lanes() == 0

      ControlStub.full_calls()
      assert Commands.due_lanes() == [org.id]
      deliver_all()
      assert Enum.map(ControlStub.full_calls(), & &1.actor.id) |> Enum.uniq() == [nil]
      assert Commands.lane_status(org.id) == :empty
    end

    test "keeps somebody who left and came back, and does not remove them on the way" do
      {ada, _personal} = settled!()
      {bob, _personal} = settled!()
      acme = org!(ada)
      membership!(acme, bob, ended_at: DateTime.utc_now())
      membership!(acme, bob)
      pause!()
      reconcile!()
      people = Enum.sort([ada.id, bob.id])
      assert written(acme.id) == [{:put_network, nil} | Enum.map(people, &{:add_member, &1})]
    end

    test "removes before it adds, once for each person however often they left" do
      {ada, _personal} = settled!()
      {bob, _personal} = settled!()
      acme = org!(ada)
      for _n <- 1..2, do: membership!(acme, bob, ended_at: DateTime.utc_now())
      pause!()
      reconcile!()
      assert written(acme.id) == [remove_member: bob.id, put_network: nil, add_member: ada.id]
    end

    test "a 404 to any of its removals is success, whatever was known before" do
      {ada, personal} = settled!()
      acme = org!(ada, closed_at: DateTime.utc_now())
      {bob, _personal} = settled!()
      add!(acme, bob)
      Lanes.deliver(acme.id)
      membership!(acme, bob, ended_at: DateTime.utc_now())
      device!(ada, removed_at: DateTime.utc_now())
      share!(personal, ada, removed_at: DateTime.utc_now(), service_id: UUIDv7.generate())
      share!(personal, ada, removed_at: DateTime.utc_now(), port: 80)
      pause!()
      reconcile!()

      ControlStub.answer_with(fn call ->
        if call.method == "DELETE" or call.path =~ ~r/closure|services/,
          do: {404, %{error: "not_found"}},
          else: :ok
      end)

      assert deliver_all() |> Enum.uniq() == [:done]
      refute State.paused?()
      assert Commands.due_lanes() == []
    end

    test "closes what was closed here, and opens nothing in it" do
      {ada, _personal} = settled!()
      acme = org!(ada, closed_at: DateTime.utc_now())
      pause!()
      reconcile!()
      assert written(acme.id) == [close_network: nil]
    end

    test "revokes devices that were removed, through their owner's personal network" do
      {ada, personal} = settled!()
      acme = org!(ada)
      claim = Ecto.UUID.generate()
      device = device!(ada, removed_at: DateTime.utc_now(), enrollment_id: claim)
      device!(ada)
      pause!()
      reconcile!()

      assert [remove_device: ada.id, put_network: nil, add_member: ada.id] == written(personal.id)
      assert written(acme.id) == [put_network: nil, add_member: ada.id]
      ControlStub.full_calls()
      Lanes.deliver(personal.id)

      # The claim that was removed, by its enrolment: the node may be somebody
      # else's since, and theirs is not ours to take away again.
      assert hd(ControlStub.calls()) == {"DELETE", "/enrollments/#{claim}"}
      refute {"DELETE", "/networks/#{personal.id}/nodes/#{device.node_id}"} in ControlStub.calls()
    end

    test "reads the claim of a removed device whose row does not name it, and finds none" do
      {ada, personal} = settled!()
      device = device!(ada, removed_at: DateTime.utc_now())
      pause!()
      reconcile!()
      ControlStub.full_calls()
      Lanes.deliver(personal.id)

      # The stub's network has no such node: nothing of the account's is left
      # to let go of, and nothing is deleted.
      assert hd(ControlStub.calls()) ==
               {"GET", "/networks/#{personal.id}/nodes/#{device.node_id}"}

      refute Enum.any?(ControlStub.calls(), &match?({"DELETE", _path}, &1))
    end

    test "closes a withdrawn share whose command it replaced" do
      {ada, personal} = settled!()
      share = share!(personal, ada, service_id: UUIDv7.generate(), removed_at: DateTime.utc_now())
      pending = command!(fn -> Commands.unshare_port(personal, share, nil) end)
      pause!()
      reconcile!()

      assert Repo.reload!(pending).state == :cancelled
      assert [{:unshare_port, _ada} | _rest] = written(personal.id)
      ControlStub.full_calls()
      Lanes.deliver(personal.id)

      assert hd(ControlStub.calls()) ==
               {"DELETE", "/networks/#{personal.id}/services/#{share.service_id}"}
    end

    test "leaves a port that has been shared again open" do
      {ada, personal} = settled!()
      old = share!(personal, ada, service_id: UUIDv7.generate(), removed_at: DateTime.utc_now())
      again = share!(personal, ada, service_id: old.service_id, node_id: old.node_id)
      closing = command!(fn -> Commands.unshare_port(personal, old, nil) end)
      there(%{personal.id => [service(again, "approved")]})
      pause!()
      reconcile!()
      assert Repo.reload!(closing).state == :cancelled
      assert written(personal.id) == [put_network: nil, add_member: ada.id]
      refute Repo.reload!(again).removed_at
    end

    test "opens no port again: a live share is kept, asked for or withdrawn" do
      {ada, personal} = settled!()

      cases = [
        # Whether it is still being asked for, what is on its port there, and
        # what becomes of it.
        {:finished, "approved", :kept},
        {:finished, "declared", :withdrawn},
        {:finished, "removed", :withdrawn},
        {:finished, nil, :withdrawn},
        {:finished, "another kind", :withdrawn},
        {:queued, "approved", :kept},
        {:queued, "declared", :sent},
        {:queued, "removed", :withdrawn},
        {:queued, nil, :sent},
        {:queued, "another kind", :withdrawn},
        {:unanswered, nil, :sent},
        {:waiting, nil, :sent}
      ]

      shares =
        for {{asked, state, fate}, port} <- Enum.with_index(cases, 1) do
          share = share!(personal, ada, port: port, service_id: UUIDv7.generate())
          command = command!(fn -> Commands.share_port(personal, share, nil) end)
          asked = if asked == :finished, do: :delivered, else: asked
          Repo.update_all(from(c in Command, where: c.id == ^command.id), set: [state: asked])

          service =
            case state do
              nil -> nil
              "another kind" -> service(share, "approved", %{kind: "db"})
              state -> service(share, state)
            end

          {share, service, fate}
        end

      # The same ports of another device, which say nothing of this one's.
      others = for {share, _, _} <- shares, do: service(share, "approved", %{node_id: "other"})
      services = for {_share, service, _fate} <- shares, service, do: service
      there(%{personal.id => services ++ others})
      pause!()
      assert %{shares_to_withdraw: 6} = report()
      reconcile!()

      fates =
        for {share, _service, _fate} <- shares do
          kinds =
            Repo.all(
              from(c in Command,
                where: c.reconciling and fragment("?->>'share_id'", c.body) == ^share.id,
                select: c.kind
              )
            )

          case {Repo.reload!(share).removed_at, kinds} do
            {nil, []} -> :kept
            {nil, [:share_port]} -> :sent
            {%DateTime{}, [:unshare_port]} -> :withdrawn
          end
        end

      assert fates == for({_asked, _state, fate} <- cases, do: fate)

      # Closed first, and opened last.
      kinds = personal.id |> written() |> Keyword.keys()

      assert kinds ==
               List.duplicate(:unshare_port, 6) ++
                 [:put_network, :add_member] ++ List.duplicate(:share_port, 4)
    end

    test "closes a port that was unshared, though another kind is being asked for on it" do
      {ada, personal} = settled!()
      old = share!(personal, ada, service_id: UUIDv7.generate(), removed_at: DateTime.utc_now())
      asked = share!(personal, ada, node_id: old.node_id, kind: "api")
      command!(fn -> Commands.share_port(personal, asked, nil) end)
      there(%{personal.id => [service(old, "approved")]})
      pause!()
      assert %{shares_to_withdraw: 1} = report()
      reconcile!()
      assert Repo.reload!(asked).removed_at
      assert Keyword.keys(written(personal.id)) == [:unshare_port, :put_network, :add_member]
    end

    test "holds a share against its own network's service" do
      {ada, personal} = settled!()
      acme = org!(ada)
      open = share!(personal, ada, [])
      closed = share!(acme, ada, node_id: open.node_id)

      there(%{
        personal.id => [service(open, "approved")],
        acme.id => [service(closed, "removed")]
      })

      pause!()
      assert %{shares_to_withdraw: 1} = report()
      reconcile!()
      refute Repo.reload!(open).removed_at
      assert Repo.reload!(closed).removed_at
    end

    test "is refused where a service in the list cannot be read" do
      {ada, personal} = settled!()
      share = share!(personal, ada, [])
      open = service(share, "approved")

      for service <- [%{}, Map.delete(open, :state), %{open | port: "22"}, %{open | state: "new"}] do
        there(%{personal.id => [service]})
        pause!()
        assert refused!() =~ "did not answer"
        refute Repo.reload!(share).removed_at
      end
    end

    test "is refused where a call began, or another run ended, as the services were read" do
      {ada, personal} = settled!()
      share = share!(personal, ada, [])

      begins = fn ->
        Repo.update_all(from(l in Lane, where: l.lane == ^personal.id),
          set: [lease_expires_at: DateTime.add(DateTime.utc_now(), 30)]
        )
      end

      ends = fn -> Repo.update_all(State, set: [paused_at: nil, paused_reason: nil]) end

      # And the service was paused again after it.
      ends_and_pauses = fn ->
        Repo.update_all(State, set: [paused_at: DateTime.add(DateTime.utc_now(), 1)])
      end

      for {meanwhile, why} <- [
            {begins, "still being made"},
            {ends, "resumed meanwhile"},
            {ends_and_pauses, "resumed meanwhile"}
          ] do
        Repo.update_all(Lane, set: [lease_expires_at: nil])
        pause!()

        ControlStub.answer_with(fn call ->
          if call.path == "/networks/#{personal.id}/services", do: meanwhile.()
          :ok
        end)

        assert refused!() =~ why
        refute Repo.reload!(share).removed_at
      end
    end

    test "withdraws the shares of a network that is not there, but for one still asked for" do
      {ada, personal} = settled!()
      {_bob, _found} = settled!()
      had = share!(personal, ada, service_id: UUIDv7.generate())
      asked = share!(personal, ada, port: 80)
      command!(fn -> Commands.share_port(personal, asked, nil) end)

      ControlStub.answer_with(fn call ->
        if call.path == "/networks/#{personal.id}",
          do: {404, %{error: "not_found"}},
          else: :ok
      end)

      pause!()
      reconcile!()
      assert Repo.reload!(had).removed_at
      refute Repo.reload!(asked).removed_at

      assert written(personal.id) ==
               [unshare_port: ada.id, put_network: nil, add_member: ada.id, share_port: ada.id]
    end

    test "loses neither an unfinished share nor an unfinished unshare, and restores neither" do
      {ada, _personal} = settled!()
      {bob, _personal} = settled!()
      acme = org!(ada)
      membership!(acme, bob)
      laptop = device!(ada)

      # Shared, and its `share` not sent yet.
      live = share!(acme, ada, node_id: laptop.node_id, port: 22)
      sharing = command!(fn -> Commands.share_port(acme, live, nil) end)

      # Withdrawn, and its `unshare` not sent yet.
      gone =
        share!(acme, ada,
          node_id: laptop.node_id,
          port: 8080,
          kind: "api",
          service_id: UUIDv7.generate(),
          removed_at: DateTime.utc_now()
        )

      unsharing = command!(fn -> Commands.unshare_port(acme, gone, nil) end)

      # Bob's, on a device he has since removed: not opened again.
      bobs = device!(bob, removed_at: DateTime.utc_now())
      share!(acme, bob, node_id: bobs.node_id, port: 22)
      # Bob has left another organisation, and his share there went with him.
      beta = org!(ada, name: "Beta", slug: "beta-#{System.unique_integer([:positive])}")
      membership!(beta, bob, ended_at: DateTime.utc_now())
      share!(beta, bob, port: 443, kind: "api")

      pause!()
      reconcile!()

      assert Repo.reload!(sharing).state == :cancelled
      assert Repo.reload!(unsharing).state == :cancelled

      people = Enum.sort([ada.id, bob.id])

      assert written(acme.id) ==
               [{:unshare_port, ada.id}, {:put_network, nil}] ++
                 Enum.map(people, &{:add_member, &1}) ++ [{:share_port, ada.id}]

      refute {:share_port, bob.id} in written(beta.id)

      ControlStub.full_calls()
      assert Lanes.deliver(acme.id) == :done

      calls = ControlStub.calls()

      assert Enum.take(calls, 2) == [
               {"DELETE", "/networks/#{acme.id}/services/#{gone.service_id}"},
               {"PUT", "/networks/#{acme.id}"}
             ]

      assert Enum.take(calls, -2) == [
               {"PUT", "/networks/#{acme.id}/nodes/#{laptop.node_id}/services/22"},
               {"PUT", "/networks/#{acme.id}/services/#{ControlStub.service_id()}/approval"}
             ]

      assert Repo.reload!(live).service_id == ControlStub.service_id()
      assert Repo.reload!(gone).removed_at
    end

    test "removes those who have left 6net from everywhere, and only then the person" do
      {ada, personal} = settled!()
      {bob, _personal} = settled!()
      acme = org!(bob)
      membership!(acme, ada, ended_at: DateTime.utc_now())
      state!(ada, :closing)
      personal |> Ecto.Changeset.change(closed_at: DateTime.utc_now()) |> Repo.update!()
      pause!()
      reconcile!()

      assert written(personal.id) == [remove_member: ada.id, close_network: nil]
      assert [{:remove_member, left} | _rest] = written(acme.id)
      assert left == ada.id
      assert written(ada.id) == [remove_person: ada.id]

      assert {:later, _seconds} = Lanes.deliver(ada.id)
      for lane <- [personal.id, acme.id], do: assert(Lanes.deliver(lane) == :done)
      assert Lanes.deliver(ada.id) == :done
    end

    test "asks for no network that was never asked for" do
      settled!()
      account = account!()
      ControlStub.full_calls()
      pause!()
      reconcile!()
      refute Repo.exists?(from(c in Command, where: c.account_id == ^account.id))
      assert Repo.all(from(d in "network_days", select: d.used)) == [1]
    end

    test "takes the lane from a worker that stopped answering" do
      {_ada, org} = settled!()

      Repo.update_all(Lane,
        set: [
          lease_token: Ecto.UUID.generate(),
          lease_expires_at: DateTime.add(DateTime.utc_now(), -1)
        ]
      )

      pause!()
      reconcile!()
      assert Repo.get!(Lane, org.id).lease_token == nil
    end

    test "takes the events from a reader that began before the pause" do
      _exists = State.get()

      Repo.update_all(from(s in State, where: s.id == 1),
        set: [
          consumer_token: Ecto.UUID.generate(),
          consumer_expires_at: DateTime.add(DateTime.utc_now(), 60)
        ]
      )

      pause!()
      reconcile!()
      assert %{consumer_token: nil, consumer_expires_at: nil, cursor: 0} = State.get()
    end
  end

  test "pause_control pauses, with the operator's reason" do
    {output, log} =
      with_log(fn -> capture_io(fn -> Release.pause_control("restoring control/") end) end)

    assert output =~ "paused: restoring control/"
    assert log =~ "ALARM control_paused"
    assert State.get().paused_reason == "restoring control/"
  end
end
