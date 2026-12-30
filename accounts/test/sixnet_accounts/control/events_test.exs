defmodule SixnetAccounts.Control.EventsTest do
  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]

  @endpoint SixnetAccountsWeb.Endpoint

  alias SixnetAccounts.Control.Anchor
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Events
  alias SixnetAccounts.Control.EventsConsumer
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.Reconcile
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Share

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    ada = account!("ada@example.com")
    personal = request_network!(ada)
    assert Lanes.deliver(personal.id) == :done
    {:ok, acme} = Orgs.create(ada, "Acme")
    assert Lanes.deliver(acme.id) == :done
    ControlStub.full_calls()
    flush_mail()
    %{ada: ada, personal: Repo.reload!(personal), acme: Repo.reload!(acme)}
  end

  defp flush_mail do
    receive do
      {:email, _mail} -> flush_mail()
    after
      0 -> :ok
    end
  end

  defp event(position, network, resource \\ "nodes") do
    %{
      "position" => position,
      "network_id" => network,
      "resource" => resource,
      "record_id" => UUIDv7.generate(),
      "occurred_at" => "2026-12-17T10:00:0#{rem(position, 10)}.000000Z"
    }
  end

  defp node(id, owner, address, name \\ "laptop.ada") do
    %{
      "node_id" => id,
      "name" => name,
      "owner" => %{"kind" => "user", "id" => owner, "name" => "ada"},
      "address" => address,
      "status" => "active"
    }
  end

  # Answers the feed with `page`, and each network's nodes from `lists`.
  defp control(page, lists) do
    ControlStub.answer_with(fn
      %{method: "GET", path: "/events", query: query} ->
        if query =~ "&limit=1" do
          # The anchor's check: the last event read, where it was.
          {200, %{events: [State.get().anchor], cursor: State.get().cursor}}
        else
          last = List.last(page)
          {200, %{events: page, cursor: if(last, do: last["position"], else: State.get().cursor)}}
        end

      %{method: "GET", path: "/networks/" <> rest} ->
        [network, "nodes"] = String.split(rest, "/")
        {200, %{nodes: Map.get(lists, network, [])}}
    end)
  end

  defp addresses do
    Repo.all(
      from(a in DeviceAddress,
        order_by: [a.org_id, a.node_id],
        select: {a.node_id, a.org_id, a.address}
      )
    )
  end

  test "a device's addresses are kept, it is mailed about once, and the cursor moves", %{
    ada: ada,
    personal: personal,
    acme: acme
  } do
    laptop = UUIDv7.generate()
    page = [event(1, personal.id), event(2, acme.id), event(3, acme.id, "services")]

    control(page, %{
      personal.id => [node(laptop, ada.id, "fd06::1")],
      acme.id => [
        node(laptop, ada.id, "fd06::2"),
        node(UUIDv7.generate(), UUIDv7.generate(), "fd06::3")
      ]
    })

    assert Events.poll(wait: 0) == :ok

    # One read of each network a `nodes` event names, and none for the rest.
    assert Enum.sort(ControlStub.calls()) ==
             Enum.sort([
               {"GET", "/events"},
               {"GET", "/networks/#{acme.id}/nodes"},
               {"GET", "/networks/#{personal.id}/nodes"}
             ])

    assert [%Device{node_id: ^laptop, account_id: owner, name: "laptop.ada"}] = Repo.all(Device)
    assert owner == ada.id

    assert Enum.sort(addresses()) ==
             Enum.sort([{laptop, personal.id, "fd06::1"}, {laptop, acme.id, "fd06::2"}])

    assert %{cursor: 3, anchor: %{"position" => 3}} = State.get()

    assert_receive {:email, mail}
    assert mail.to == [{"", "ada@example.com"}]
    assert mail.subject == "laptop.ada joined 6net"
    refute_receive {:email, _another}, 50

    # Read again from the start, as after a reconciliation: nothing new.
    Repo.update_all(State, set: [cursor: 0, anchor: nil])
    assert Events.poll(wait: 0) == :ok
    assert length(Repo.all(Device)) == 1
    refute_receive {:email, _mail}, 50
  end

  test "asks only for the page after the cursor, and checks the anchor first", %{
    personal: personal
  } do
    Anchor.keep(event(7, personal.id))
    control([event(8, personal.id, "reach")], %{})
    assert Events.poll(wait: 30) == :ok

    assert [anchor, page] = ControlStub.full_calls()
    assert anchor.query == "after=6&limit=1"
    assert page.query == "after=7&limit=500&wait=30"
    # Only `nodes` events make it read a network.
    assert State.get().cursor == 8
  end

  test "an address lost in one organisation is only that", %{
    ada: ada,
    personal: personal,
    acme: acme
  } do
    laptop = UUIDv7.generate()

    both = %{
      personal.id => [node(laptop, ada.id, "fd06::1")],
      acme.id => [node(laptop, ada.id, "fd06::2")]
    }

    control([event(1, personal.id), event(2, acme.id)], both)
    assert Events.poll(wait: 0) == :ok

    control([event(3, acme.id)], Map.delete(both, acme.id))
    assert Events.poll(wait: 0) == :ok
    assert addresses() == [{laptop, personal.id, "fd06::1"}]
    assert [%Device{removed_at: nil}] = Repo.all(Device)
  end

  test "a device in none of its owner's organisations, read afresh, is removed", %{
    ada: ada,
    personal: personal,
    acme: acme
  } do
    laptop = UUIDv7.generate()

    both = %{
      personal.id => [node(laptop, ada.id, "fd06::1")],
      acme.id => [node(laptop, ada.id, "fd06::2")]
    }

    control([event(1, personal.id), event(2, acme.id)], both)
    assert Events.poll(wait: 0) == :ok
    ControlStub.full_calls()

    # Gone from the personal network, it still has its address in Acme.
    control([event(3, personal.id)], %{})
    assert Events.poll(wait: 0) == :ok
    assert [%Device{removed_at: nil}] = Repo.all(Device)
    ControlStub.full_calls()

    # Gone from Acme too, it is looked for afresh in the personal network.
    control([event(4, acme.id)], %{})
    assert Events.poll(wait: 0) == :ok
    assert {"GET", "/networks/#{personal.id}/nodes"} in ControlStub.calls()
    assert [%Device{removed_at: removed}] = Repo.all(Device)
    assert removed
    assert addresses() == []
  end

  test "a device still listed where it is read afresh stays", %{
    ada: ada,
    personal: personal,
    acme: acme
  } do
    laptop = UUIDv7.generate()
    control([event(1, acme.id)], %{acme.id => [node(laptop, ada.id, "fd06::2")]})
    assert Events.poll(wait: 0) == :ok

    # Its personal address has not been read yet, but is there.
    control([event(2, acme.id)], %{personal.id => [node(laptop, ada.id, "fd06::1")]})
    assert Events.poll(wait: 0) == :ok
    assert [%Device{removed_at: nil}] = Repo.all(Device)
  end

  describe "what a device shares in an organisation" do
    setup %{ada: ada, personal: personal, acme: acme} do
      laptop = UUIDv7.generate()
      control([event(1, personal.id), event(2, acme.id)], everywhere(ada, personal, acme, laptop))
      assert Events.poll(wait: 0) == :ok
      %{laptop: laptop, share: share!(acme, ada, node_id: laptop)}
    end

    defp everywhere(ada, personal, acme, laptop) do
      %{
        personal.id => [node(laptop, ada.id, "fd06::1")],
        acme.id => [node(laptop, ada.id, "fd06::2")]
      }
    end

    defp unshares,
      do: Repo.all(from(c in Command, where: c.kind == :unshare_port, order_by: c.seq))

    defp withdrawn?(share), do: Repo.reload!(share).removed_at != nil

    test "is withdrawn when it is listed there no more, and only there", ctx do
      %{ada: ada, personal: personal, acme: acme, laptop: laptop} = ctx
      lists = everywhere(ada, personal, acme, laptop)
      phone = UUIDv7.generate()
      phones = node(phone, ada.id, "fd06::3", "phone.ada")

      control([event(3, acme.id)], %{lists | acme.id => [phones | lists[acme.id]]})
      assert Events.poll(wait: 0) == :ok
      refute withdrawn?(ctx.share)

      others = [share!(personal, ada, node_id: laptop), share!(acme, ada, node_id: phone)]
      gone = %{lists | acme.id => [phones]}
      control([event(4, acme.id)], gone)
      assert Events.poll(wait: 0) == :ok

      assert withdrawn?(ctx.share)
      refute Enum.any?(others, &withdrawn?/1)
      assert [%Command{lane: lane, actor: nil, body: %{"node_id" => ^laptop}}] = unshares()
      assert lane == acme.id
      assert Repo.get!(Device, laptop).removed_at == nil

      # Read again from the start, it is done already.
      Repo.update_all(State, set: [cursor: 0, anchor: nil])
      control([event(1, personal.id), event(4, acme.id)], gone)
      assert Events.poll(wait: 0) == :ok
      assert length(unshares()) == 1
    end

    test "is withdrawn though the device's place there was never read here", ctx do
      %{ada: ada, personal: personal, acme: acme, laptop: laptop} = ctx

      Repo.delete_all(
        from(a in DeviceAddress, where: a.node_id == ^laptop and a.org_id == ^acme.id)
      )

      gone = %{everywhere(ada, personal, acme, laptop) | acme.id => []}
      control([event(3, acme.id)], gone)
      assert Events.poll(wait: 0) == :ok
      assert withdrawn?(ctx.share)
    end

    test "stays where it is listed still, with an address or without", ctx do
      %{ada: ada, personal: personal, acme: acme, laptop: laptop} = ctx
      lists = everywhere(ada, personal, acme, laptop)
      control([event(3, acme.id)], %{lists | acme.id => [node(laptop, ada.id, nil)]})
      assert Events.poll(wait: 0) == :ok
      refute withdrawn?(ctx.share)
    end

    test "stays where the list was not given", ctx do
      ControlStub.answer_with(fn
        %{path: "/events", query: query} ->
          if query =~ "&limit=1",
            do: {200, %{events: [State.get().anchor], cursor: State.get().cursor}},
            else: {200, %{events: [event(3, ctx.acme.id)], cursor: 3}}

        _list ->
          :no_answer
      end)

      assert Events.poll(wait: 0) == :unknown
      refute withdrawn?(ctx.share)
    end

    test "stays where it was asked for after that list was asked for", ctx do
      %{ada: ada, acme: acme, laptop: laptop, share: share} = ctx

      # The device was let back while the list was on its way, and the port
      # shared: by a new share, or by the one that was still live here.
      asks = [
        fn ->
          Repo.delete!(share)
          share!(acme, ada, node_id: laptop)
        end,
        fn ->
          Repo.update_all(Share, set: [updated_at: DateTime.utc_now()])
        end
      ]

      for {ask, position} <- Enum.with_index(asks, 3) do
        missing_after(event(position, acme.id), ask)
        assert Events.poll(wait: 0) == :ok
        assert [share] = Repo.all(Share)
        refute withdrawn?(share)
        assert unshares() == []
      end
    end

    # `ask` is done while the network's list, which has no devices, is read.
    defp missing_after(event, ask) do
      ControlStub.answer_with(fn
        %{path: "/events", query: query} ->
          if query =~ "&limit=1",
            do: {200, %{events: [State.get().anchor], cursor: State.get().cursor}},
            else: {200, %{events: [event], cursor: event["position"]}}

        %{path: "/networks/" <> _rest} ->
          ask.()
          {200, %{nodes: []}}
      end)
    end
  end

  test "nothing is written when the control API does not answer", %{personal: personal} do
    ControlStub.answer_with(fn
      %{path: "/events"} -> {200, %{events: [event(1, personal.id)], cursor: 1}}
      %{path: "/networks/" <> _rest} -> :no_answer
    end)

    assert Events.poll(wait: 0) == :unknown
    assert State.get().cursor == 0
    assert Repo.all(Device) == []

    ControlStub.answer_with(fn _call -> {503, %{error: "unavailable"}} end)
    assert Events.poll(wait: 0) == :unknown
    refute State.paused?()
  end

  describe "pauses, and stops reading," do
    test "on an unknown cursor, with /readyz failing and /healthz not", %{personal: personal} do
      ControlStub.answer_with(fn _call -> {410, %{error: "unknown_cursor"}} end)
      log = capture_log(fn -> assert Events.poll(wait: 0) == :paused end)
      assert log =~ "ALARM control_paused"
      assert State.get().paused_reason =~ "410"

      ControlStub.expect_silence()
      assert Events.poll(wait: 0) == :paused

      assert get(build_conn(), "/readyz").status == 503
      assert get(build_conn(), "/healthz").status == 200
      assert personal
    end

    test "when the last event read has changed, before it polls", %{personal: personal} do
      Anchor.keep(event(4, personal.id))

      ControlStub.answer_in_turn([
        {200, %{events: [%{event(4, personal.id) | "record_id" => UUIDv7.generate()}], cursor: 4}}
      ])

      capture_log(fn -> assert Events.poll(wait: 0) == :paused end)
      assert State.get().paused_reason =~ "changed"
      assert State.get().cursor == 4
    end

    test "on a refused credential, a network we know that is not found, or nonsense", %{
      personal: personal
    } do
      for answer <- [
            fn _call -> {401, %{error: "unauthorized"}} end,
            fn
              %{path: "/events"} -> {200, %{events: [event(1, personal.id)], cursor: 1}}
              _nodes -> {404, %{error: "not_found"}}
            end,
            fn _call -> {200, %{events: [%{"position" => "one"}], cursor: 1}} end,
            fn _call -> {200, %{events: [event(0, personal.id)], cursor: 0}} end,
            fn _call -> {:text, 200, "hello"} end
          ] do
        Repo.update_all(State, set: [paused_at: nil, paused_reason: nil, cursor: 0, anchor: nil])
        ControlStub.answer_with(answer)
        capture_log(fn -> assert Events.poll(wait: 0) == :paused end)
        assert State.get().cursor == 0
      end
    end

    test "and a reconciliation reads again from the start", %{personal: personal} do
      Anchor.keep(event(9, personal.id))
      capture_log(fn -> State.pause("restored") end)
      ControlStub.answer_with(fn _call -> :ok end)
      capture_log(fn -> assert {:ok, _written} = Reconcile.run(ControlStub.tenant_id()) end)
      assert %{cursor: 0, anchor: nil, paused_at: nil} = State.get()
      control([], %{})
      assert Events.poll(wait: 0) == :ok
    end
  end

  describe "one reader" do
    test "at a time holds the lease", %{personal: personal} do
      Repo.update_all(State,
        set: [
          consumer_token: Ecto.UUID.generate(),
          consumer_expires_at: DateTime.add(DateTime.utc_now(), 60)
        ]
      )

      ControlStub.expect_silence()
      assert Events.poll(wait: 0) == :busy

      Repo.update_all(State, set: [consumer_expires_at: DateTime.add(DateTime.utc_now(), -1)])
      control([event(1, personal.id)], %{})
      assert Events.poll(wait: 0) == :ok
      assert %{consumer_token: nil, cursor: 1} = State.get()
    end

    test "writes nothing when the cursor moved while it read", %{ada: ada, personal: personal} do
      ControlStub.answer_with(fn
        %{path: "/events"} ->
          {200, %{events: [event(5, personal.id)], cursor: 5}}

        %{path: "/networks/" <> _rest} ->
          # Another reader, or a reconciliation, moves it meanwhile.
          Repo.update_all(State, set: [cursor: 2])
          {200, %{nodes: [node(UUIDv7.generate(), ada.id, "fd06::1")]}}
      end)

      assert Events.poll(wait: 0) == :ok
      assert State.get().cursor == 2
      assert Repo.all(Device) == []
    end
  end

  test "the consumer is not started in tests, and is when configured" do
    assert Process.whereis(EventsConsumer) == nil
    assert EventsConsumer.init([]) == :ignore
  end
end
