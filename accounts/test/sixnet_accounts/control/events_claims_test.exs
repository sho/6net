defmodule SixnetAccounts.Control.EventsClaimsTest do
  @moduledoc """
  What the events reader does about a claim on a node: a hold that begins
  after its device was seen, a time the control API does not give, a node that
  changes account, and a listing a later answer contradicts.
  """

  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Enrolling
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Events
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    ada = account!("ada@example.com")
    personal = request_network!(ada)
    assert Lanes.deliver(personal.id) == :done
    ControlStub.full_calls()
    flush_mail()
    %{ada: ada, personal: Repo.reload!(personal), now: DateTime.utc_now()}
  end

  defp flush_mail do
    receive do
      {:email, _mail} -> flush_mail()
    after
      0 -> :ok
    end
  end

  defp hold!(account, from, until) do
    account
    |> Ecto.Changeset.change(enrolment_hold_from: from, enrolment_hold_until: until)
    |> Repo.update!()
  end

  defp removed do
    Repo.all(
      from(c in Command,
        where: c.kind == :remove_device,
        order_by: c.inserted_at,
        select: fragment("?->>'node_id'", c.body)
      )
    )
  end

  defp addresses(node_id) do
    Repo.all(
      from(a in DeviceAddress,
        where: a.node_id == ^node_id,
        order_by: a.address,
        select: {a.org_id, a.address}
      )
    )
  end

  # The control API as the test says it is. `lists!/2` sets the nodes each
  # network lists, by network, and puts one `nodes` event about each in the
  # feed; `finds!/2` sets what reading one node answers when that is to differ
  # from the list, which is a list read a moment too early.
  defp control! do
    {:ok, world} = Agent.start_link(fn -> %{lists: %{}, finds: nil, news: []} end)

    ControlStub.answer_with(fn
      %{method: "GET", path: "/events", query: query} ->
        cursor = State.get().cursor

        cond do
          query =~ "&limit=1" ->
            {200, %{events: [State.get().anchor], cursor: cursor}}

          true ->
            news = Agent.get_and_update(world, &{&1.news, %{&1 | news: []}})

            events =
              for {network, n} <- Enum.with_index(news, 1) do
                %{
                  "position" => cursor + n,
                  "network_id" => network,
                  "resource" => "nodes",
                  "record_id" => UUIDv7.generate(),
                  "occurred_at" => "2027-01-01T00:00:00.000000Z"
                }
              end

            {200, %{events: events, cursor: cursor + length(events)}}
        end

      %{method: "GET", path: "/networks/" <> rest} = call ->
        %{lists: lists, finds: finds} = Agent.get(world, & &1)

        case String.split(rest, "/") do
          [network, "nodes"] ->
            {200, %{nodes: Map.get(lists, network, [])}}

          [network, "nodes", id] ->
            case Enum.find(finds || Map.get(lists, network, []), &(&1["node_id"] == id)) do
              nil -> {404, %{error: "not_found"}}
              node -> {200, node}
            end

          _other ->
            ControlStub.success(call)
        end

      call ->
        ControlStub.success(call)
    end)

    world
  end

  defp lists!(world, lists) do
    lists = Map.new(lists, fn {org, nodes} -> {org.id, nodes} end)
    Agent.update(world, &%{&1 | lists: Map.merge(&1.lists, lists), news: Map.keys(lists)})
  end

  defp finds!(world, nodes), do: Agent.update(world, &%{&1 | finds: nodes})

  describe "a hold that begins after its device was seen" do
    # The device joined with a key its token asked for, and was seen. Then
    # the token was ended, with no device bound to it: the hold opens at when
    # the key was asked for, which is before the device registered.
    test "removes the device, which no later event is about", %{ada: ada, personal: personal} do
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -20))
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})

      assert Events.poll(wait: 0) == :ok
      assert removed() == []
      assert_receive {:email, %{subject: "laptop.ada joined 6net"}}
      assert %Device{removed_at: nil} = Repo.get!(Device, laptop)

      ControlStub.answer_with(fn _call -> :ok end)
      {_text, token} = cli_login!(ada)
      {:ok, _answer} = Enrolling.enrol(ada, token, "laptop", "the-key")
      [enrolment] = Repo.all(Enrolment)
      age(enrolment, [:started_at, :minted_at], 30)
      assert :ok = Tokens.revoke(ada, token.id)
      assert Repo.reload!(ada).enrolment_hold_until

      # Nothing has happened to the node since, so the feed is silent.
      world = control!()

      Agent.update(
        world,
        &%{&1 | lists: %{personal.id => [ControlStub.node(laptop, ada.id, "fd06::1")]}}
      )

      assert Events.poll(wait: 0) == :ok

      assert removed() == [laptop]
      assert_receive {:email, %{subject: "laptop.ada is being removed from 6net"}}

      # Once: the next poll finds the hold looked at, and reads nothing for it.
      ControlStub.full_calls()
      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      refute {"GET", "/networks/#{personal.id}/nodes"} in ControlStub.calls()
    end

    test "leaves a device that registered before it, and looks again when it widens", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      world = control!()
      early = ControlStub.node_id_at(DateTime.add(now, -7_200))
      late = ControlStub.node_id_at(DateTime.add(now, -1_200))

      lists!(world, %{
        personal => [
          ControlStub.node(early, ada.id, "fd06::1", %{"name" => "desktop.ada"}),
          ControlStub.node(late, ada.id, "fd06::2", %{"name" => "phone.ada"})
        ]
      })

      assert Events.poll(wait: 0) == :ok
      flush_mail()

      hold!(ada, DateTime.add(now, -600), DateTime.add(now, 600))
      assert Events.poll(wait: 0) == :ok
      assert removed() == []

      # Another token ends whose key was asked for half an hour ago.
      {:ok, :ok} =
        Repo.transact(fn ->
          Tokens.lock_account(ada.id)
          {_text, token} = cli_login!(ada)

          Repo.insert!(%Enrolment{
            account_id: ada.id,
            cli_token_id: token.id,
            key: "k",
            attempt: 1,
            label: "laptop",
            started_at: DateTime.add(now, -1_800),
            minted_at: DateTime.add(now, -1_800),
            expires_at: DateTime.add(now, 900)
          })

          {:ok, Tokens.end_token(token, DateTime.utc_now())}
        end)

      assert Events.poll(wait: 0) == :ok
      assert removed() == [late]
      assert_receive {:email, %{subject: "phone.ada is being removed from 6net"}}
    end
  end

  describe "a claim the control API gives no time for" do
    # An older control API, or an answer without the field. The time in the
    # node's id is long before the hold, and is not when she came to have it.
    test "is taken to have been made in the hold", %{ada: ada, personal: personal, now: now} do
      hold!(ada, DateTime.add(now, -600), DateTime.add(now, 600))
      world = control!()
      untimed = ControlStub.node_id_at(DateTime.add(now, -86_400))
      absent = ControlStub.node_id_at(DateTime.add(now, -86_400))

      lists!(world, %{
        personal => [
          ControlStub.node(untimed, ada.id, "fd06::1", %{"registered_at" => nil}),
          absent |> ControlStub.node(ada.id, "fd06::2") |> Map.delete("registered_at")
        ]
      })

      assert Events.poll(wait: 0) == :ok
      assert Enum.sort(removed()) == Enum.sort([untimed, absent])
    end

    # The row is hers and marked removed, and nothing says which claim it was.
    # The node is there when it is read again, so she has it again.
    test "on a node she had removed is hers again, and held to the hold", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      hold!(ada, DateTime.add(now, -600), DateTime.add(now, 600))
      was_hers = device!(ada, name: "old.ada", removed_at: DateTime.add(now, -1_800))
      world = control!()

      lists!(world, %{
        personal => [
          ControlStub.node(was_hers.node_id, ada.id, "fd06::1", %{
            "name" => "again.ada",
            "registered_at" => nil
          })
        ]
      })

      assert Events.poll(wait: 0) == :ok
      assert removed() == [was_hers.node_id]
      assert_receive {:email, %{subject: "again.ada is being removed from 6net"}}
    end
  end

  describe "a node that goes to another account" do
    # Bob had it, with an address in his personal organisation. It is Ada's
    # now, and only her organisations were read.
    test "takes none of the last owner's addresses with it", %{ada: ada, personal: personal} do
      bob = account!("bob@example.com")
      bobs = Orgs.personal(bob)
      node = UUIDv7.generate()
      device!(bob, node_id: node, name: "laptop.bob")
      now = DateTime.utc_now()

      Repo.insert_all(DeviceAddress, [
        %{node_id: node, org_id: bobs.id, address: "fd06::b0b", inserted_at: now, updated_at: now}
      ])

      world = control!()
      lists!(world, %{personal => [ControlStub.node(node, ada.id, "fd06::ada")]})
      assert Events.poll(wait: 0) == :ok

      assert %Device{account_id: owner, removed_at: nil} = Repo.get!(Device, node)
      assert owner == ada.id
      assert addresses(node) == [{personal.id, "fd06::ada"}]

      assert [%{addresses: [%{org_id: org_id, address: "fd06::ada"}]}] =
               Devices.list(ada, live: false)

      assert org_id == personal.id
      assert Devices.list(bob, live: false) == []
    end
  end

  describe "a removal still queued when the node has gone to another account" do
    # Ada asked for her laptop to be removed, and the lane had not delivered
    # it. The node is Bob's by the time it does, by a claim of his own.
    test "takes back her claim and leaves his device alone", %{ada: ada, personal: personal} do
      bob = account!("bob@example.com")
      bobs = request_network!(bob)
      assert Lanes.deliver(bobs.id) == :done

      world = control!()
      node = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -3_600))
      lists!(world, %{personal => [ControlStub.node(node, ada.id, "fd06::ada")]})
      assert Events.poll(wait: 0) == :ok
      assert {:ok, lane} = Devices.remove(ada, node)

      his = %{"enrollment_id" => Ecto.UUID.generate(), "name" => "laptop.bob"}
      lists!(world, %{personal => [], bobs => [ControlStub.node(node, bob.id, "fd06::b0b", his)]})
      assert Events.poll(wait: 0) == :ok
      assert %Device{account_id: owner, removed_at: nil} = Repo.get!(Device, node)
      assert owner == bob.id

      ControlStub.full_calls()
      assert Lanes.deliver(lane) == :done

      sent = for %{method: "DELETE", path: path} <- ControlStub.full_calls(), do: path
      refute "/networks/#{personal.id}/nodes/#{node}" in sent
      assert %Device{account_id: ^owner, removed_at: nil} = Repo.get!(Device, node)
      assert [%{node_id: ^node}] = Devices.list(bob)
    end
  end

  describe "a listing that a later answer contradicts" do
    # The reviewer's case: the claim was made two seconds before our removal
    # of it, the list was read before that removal, and the node is gone when
    # it is read again.
    test "does not bring back a device she removed", %{ada: ada, personal: personal, now: now} do
      hold!(ada, DateTime.add(now, -3_600), DateTime.add(now, 3_600))
      removed_at = DateTime.add(now, -30)
      going = device!(ada, name: "going.ada", removed_at: removed_at)
      world = control!()

      lists!(world, %{
        personal => [
          ControlStub.node(going.node_id, ada.id, "fd06::1", %{
            "name" => "going.ada",
            "registered_at" => removed_at |> DateTime.add(-2) |> DateTime.to_iso8601()
          })
        ]
      })

      finds!(world, [])
      assert Events.poll(wait: 0) == :ok

      assert %Device{removed_at: ^removed_at} = Repo.get!(Device, going.node_id)
      assert removed() == []
      assert addresses(going.node_id) == []
      refute_receive {:email, _mail}, 50
      assert State.get().cursor == 1
    end

    test "does not write a device that was gone by the time it was read again", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      hold!(ada, DateTime.add(now, -3_600), DateTime.add(now, 3_600))
      world = control!()
      gone = ControlStub.node_id_at(DateTime.add(now, -60))
      lists!(world, %{personal => [ControlStub.node(gone, ada.id, "fd06::1")]})
      finds!(world, [])

      assert Events.poll(wait: 0) == :ok
      assert Repo.all(Device) == []
      assert addresses(gone) == []
      assert removed() == []
      refute_receive {:email, _mail}, 50
    end

    # Read again, it is somebody else's: what the list said of it is not hers.
    test "does not write a device that was another account's when read again", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      hold!(ada, DateTime.add(now, -3_600), DateTime.add(now, 3_600))
      bob = account!("bob@example.com")
      world = control!()
      node = ControlStub.node_id_at(DateTime.add(now, -60))
      lists!(world, %{personal => [ControlStub.node(node, ada.id, "fd06::1")]})
      finds!(world, [ControlStub.node(node, bob.id, "fd06::1")])

      assert Events.poll(wait: 0) == :ok
      assert Repo.all(Device) == []
      assert removed() == []
    end
  end

  describe "a hold that was over before devices were set against holds" do
    alias SixnetAccounts.Control.HistoricalHolds

    # The statement the migration runs, from the migration.
    defp grandfather! do
      migration = Module.concat(SixnetAccounts.Repo.Migrations, GrandfatherEndedHolds)

      # Loaded already where this run of the tests migrated the database.
      if not Code.ensure_loaded?(migration),
        do: Code.require_file("priv/repo/migrations/20261228000200_grandfather_ended_holds.exs")

      Repo.query!(apply(migration, :grandfather, []))
    end

    # Two accounts as they were before any of this: ada's hold ended
    # yesterday, bob's has 299 seconds left, and each has a device that
    # joined inside its hold and was seen, by a row that names no claim.
    defp before_claims!(ada, personal, now) do
      bob = account!("bob@example.com")
      bobs = request_network!(bob)
      assert Lanes.deliver(bobs.id) == :done
      flush_mail()

      ended = {DateTime.add(now, -26 * 3_600), DateTime.add(now, -24 * 3_600)}
      running = {DateTime.add(now, -301), DateTime.add(now, 299)}
      ada = hold!(ada, elem(ended, 0), elem(ended, 1))
      bob = hold!(bob, elem(running, 0), elem(running, 1))

      seen = DateTime.add(now, -25 * 3_600)
      old = ControlStub.node_id_at(seen)
      new = ControlStub.node_id_at(DateTime.add(now, -120))
      device!(ada, node_id: old, name: "old.ada", first_seen_at: seen)
      device!(bob, node_id: new, name: "new.bob", first_seen_at: DateTime.add(now, -110))

      world = control!()

      lists!(world, %{
        personal => [ControlStub.node(old, ada.id, "fd06::1", %{"name" => "old.ada"})],
        Repo.reload!(bobs) => [ControlStub.node(new, bob.id, "fd06::2", %{"name" => "new.bob"})]
      })

      %{ada: ada, bob: bob, old: old, new: new, seen: seen, ended: ended, running: running}
    end

    for zone <- ["UTC", "Asia/Bangkok", "America/Los_Angeles"] do
      test "in a session in #{zone}: nothing is removed for it, and one still running is enforced",
           %{ada: ada, personal: personal, now: now} do
        was = before_claims!(ada, personal, now)

        # The session the migration runs in, and everything after it here.
        Repo.query!("SET LOCAL TIME ZONE '#{unquote(zone)}'")
        assert %{rows: [[unquote(zone)]]} = Repo.query!("SHOW TIME ZONE")
        grandfather!()

        {from, until} = was.ended
        ada = Repo.reload!(was.ada)
        assert {ada.enrolment_hold_from, ada.enrolment_hold_until} == {nil, nil}
        assert ada.enrolment_hold_historical_from == from
        assert ada.enrolment_hold_historical_until == until

        bob = Repo.reload!(was.bob)
        assert {bob.enrolment_hold_from, bob.enrolment_hold_until} == was.running
        assert bob.enrolment_hold_historical_until == nil
        assert bob.enrolment_hold_assessed_at == nil

        # The first poll after it, with both networks in the feed.
        assert Events.poll(wait: 0) == :ok

        # Hers is where it was, and is first seen when it was.
        assert removed() == [was.new]
        seen = was.seen
        assert %Device{removed_at: nil, first_seen_at: ^seen} = Repo.get!(Device, was.old)
        assert addresses(was.old) == [{personal.id, "fd06::1"}]

        # His is on its way out, and he is told once.
        assert_receive {:email, %{subject: "new.bob is being removed from 6net"}}
        refute_receive {:email, _mail}, 50

        # And nothing comes of it later.
        assert Events.poll(wait: 0) == :ok
        assert removed() == [was.new]
        refute_receive {:email, _mail}, 50
        assert Repo.reload!(bob).enrolment_hold_assessed_at

        # What a person is given to decide by: hers, with its window.
        assert %{accounts: 1, unanswered: [], devices: [listed]} = HistoricalHolds.report()
        claimed = was.seen |> DateTime.truncate(:millisecond) |> DateTime.to_unix(:millisecond)

        assert %{account_id: account, node_id: node, hold_from: ^from, hold_until: ^until} =
                 listed

        assert {account, node} == {ada.id, was.old}
        assert DateTime.to_unix(listed.claimed_at, :millisecond) == claimed
        assert listed.enrollment_id == ControlStub.claim_of(was.old)
      end
    end

    test "a later hold of the same account does not reach back into it", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      was = before_claims!(ada, personal, now)
      grandfather!()
      assert Events.poll(wait: 0) == :ok
      flush_mail()

      # A token of hers is ended now, with material out.
      ControlStub.answer_with(fn _call -> :ok end)
      {_text, token} = cli_login!(was.ada)
      {:ok, _answer} = Enrolling.enrol(was.ada, token, "laptop", "the-key")
      assert :ok = Tokens.revoke(was.ada, token.id)

      ada = Repo.reload!(was.ada)
      assert DateTime.compare(ada.enrolment_hold_from, DateTime.add(now, -3_600)) == :gt
      assert ada.enrolment_hold_historical_until == elem(was.ended, 1)

      world = control!()

      Agent.update(
        world,
        &%{&1 | lists: %{personal.id => [ControlStub.node(was.old, ada.id, "fd06::1")]}}
      )

      assert Events.poll(wait: 0) == :ok
      assert was.old not in removed()
      assert %Device{removed_at: nil} = Repo.get!(Device, was.old)
    end

    test "the report says which accounts the control API did not answer for, and changes nothing",
         %{ada: ada, personal: personal, now: now} do
      was = before_claims!(ada, personal, now)
      grandfather!()

      ControlStub.answer_with(fn
        %{method: "GET", path: "/networks/" <> _rest} -> {500, %{}}
        call -> ControlStub.success(call)
      end)

      commands = Repo.aggregate(Command, :count)
      assert %{accounts: 1, devices: [], unanswered: [unanswered]} = HistoricalHolds.report()
      assert unanswered == was.ada.id
      assert Repo.aggregate(Command, :count) == commands
      assert %Device{removed_at: nil} = Repo.get!(Device, was.old)
    end
  end

  # Another organisation of hers, with a network, that a device can be in
  # before it is in her own.
  defp acme!(ada) do
    ControlStub.answer_with(fn _call -> :ok end)
    {:ok, acme} = Orgs.create(ada, "Acme")
    assert Lanes.deliver(acme.id) == :done
    Repo.reload!(acme)
  end

  # Ends a token of hers that has a key out, asked for `ago` seconds ago and
  # good for `left` more: her enrolling is held from then until then.
  defp end_token_with_key!(ada, now, ago, left) do
    {:ok, :ok} =
      Repo.transact(fn ->
        Tokens.lock_account(ada.id)
        {_text, token} = cli_login!(ada)

        Repo.insert!(%Enrolment{
          account_id: ada.id,
          cli_token_id: token.id,
          key: "k-#{System.unique_integer([:positive])}",
          attempt: 1,
          label: "laptop",
          started_at: DateTime.add(now, -ago),
          minted_at: DateTime.add(now, -ago),
          expires_at: DateTime.add(now, left)
        })

        {:ok, Tokens.end_token(token, DateTime.utc_now())}
      end)

    Repo.reload!(ada)
  end

  defp alarms(fun) do
    test = self()
    name = "alarms-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      name,
      [:sixnet_accounts, :alarm],
      fn _event, _measures, %{name: alarm}, _config -> send(test, {:alarm, alarm}) end,
      nil
    )

    try do
      ExUnit.CaptureLog.capture_log(fun)
    after
      :telemetry.detach(name)
    end

    sounded(test, [])
  end

  defp sounded(test, alarms) do
    receive do
      {:alarm, alarm} -> sounded(test, [alarm | alarms])
    after
      0 -> Enum.reverse(alarms)
    end
  end

  defp mails(mails \\ []) do
    receive do
      {:email, %{subject: subject}} -> mails([subject | mails])
    after
      0 -> Enum.reverse(mails)
    end
  end

  describe "a device that is in another organisation before it is in its owner's own" do
    # Each address is given by a job of its own, so the personal one can come
    # last. The hold is set against her devices in between.
    test "is removed by a hold that finds it only in the other organisation", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      acme = acme!(ada)
      flush_mail()
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -20))
      lists!(world, %{acme => [ControlStub.node(laptop, ada.id, "fd06:1::1")]})

      assert Events.poll(wait: 0) == :ok
      assert mails() == ["laptop.ada joined 6net"]
      assert removed() == []

      end_token_with_key!(ada, now, 120, 480)
      assert Events.poll(wait: 0) == :ok

      assert removed() == [laptop]
      assert mails() == ["laptop.ada is being removed from 6net"]

      # Its address in her own network comes after. Nothing more is asked.
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      assert mails() == []
    end

    test "is left where the other organisation says it is gone, or not hers", %{
      ada: ada,
      now: now
    } do
      acme = acme!(ada)
      flush_mail()
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -20))
      lists!(world, %{acme => [ControlStub.node(laptop, ada.id, "fd06:1::1")]})
      assert Events.poll(wait: 0) == :ok
      flush_mail()

      # It went between the listing and the hold: there is nothing to remove.
      finds!(world, [])
      end_token_with_key!(ada, now, 120, 480)
      assert Events.poll(wait: 0) == :ok
      assert removed() == []
      assert mails() == []
      assert Repo.reload!(ada).enrolment_hold_assessed_at
    end

    # The hold was set against her devices, and this one was missed. It is
    # its row's claim, made in the hold, live, with no removal on its way.
    test "is removed when it is next listed, if a hold that covers it missed it", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -20))
      node = ControlStub.node(laptop, ada.id, "fd06::1")
      lists!(world, %{personal => [node]})
      assert Events.poll(wait: 0) == :ok
      flush_mail()

      ada
      |> Ecto.Changeset.change(
        enrolment_hold_from: DateTime.add(now, -120),
        enrolment_hold_until: DateTime.add(now, 480),
        enrolment_hold_assessed_at: now
      )
      |> Repo.update!()

      lists!(world, %{personal => [node]})
      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      assert mails() == ["laptop.ada is being removed from 6net"]

      # Listed again while the removal is on its way: once is enough.
      lists!(world, %{personal => [node]})
      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      assert mails() == []
    end

    test "is left when it was made outside the hold", %{ada: ada, personal: personal, now: now} do
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -3_600))
      node = ControlStub.node(laptop, ada.id, "fd06::1")
      lists!(world, %{personal => [node]})
      assert Events.poll(wait: 0) == :ok
      flush_mail()

      end_token_with_key!(ada, now, 120, 480)
      lists!(world, %{personal => [node]})
      assert Events.poll(wait: 0) == :ok
      assert removed() == []
      assert mails() == []
    end
  end

  describe "a hold that is over and was never set against her devices" do
    # The reader was not running for the first hold. A second token ends.
    test "is kept by the next hold, which runs from its start", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      first_from = DateTime.add(now, -3_600)
      hold!(ada, first_from, DateTime.add(now, -3_000))
      held = end_token_with_key!(ada, now, 60, 540)

      assert DateTime.compare(held.enrolment_hold_from, first_from) == :eq
      assert DateTime.diff(held.enrolment_hold_until, now) in 539..541
      refute held.enrolment_hold_assessed_at

      # The device that joined in the first hold is found, and removed.
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -3_300))
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      assert mails() == ["laptop.ada is being removed from 6net"]
    end

    test "is replaced once it has been set against them", %{ada: ada, now: now} do
      hold!(ada, DateTime.add(now, -3_600), DateTime.add(now, -3_000))
      control!()
      assert Events.poll(wait: 0) == :ok
      assert Repo.reload!(ada).enrolment_hold_assessed_at

      held = end_token_with_key!(ada, now, 60, 540)
      assert DateTime.diff(held.enrolment_hold_from, now) in -61..-59
    end
  end

  describe "the CLI token bound to a device a hold removes" do
    # The node may stay on 6net, for another tenant. A live token bound to it
    # would keep the next owner, and her own next login, from binding.
    test "ends with it", %{ada: ada, personal: personal, now: now} do
      {_text, token} = cli_login!(ada)
      {_text, other} = cli_login!(ada)
      laptop = ControlStub.node_id_at(DateTime.add(now, -20))

      Repo.update_all(from(t in SixnetAccounts.Cli.CliToken, where: t.id == ^token.id),
        set: [node_id: laptop, last_used_at: now]
      )

      hold!(ada, DateTime.add(now, -120), DateTime.add(now, 480))
      world = control!()
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok

      assert removed() == [laptop]
      refute Tokens.live?(token.id)
      assert Tokens.live?(other.id)

      # So a token of whoever has the node next is not refused for it.
      refute Repo.exists?(from(t in Tokens.live(), where: t.node_id == ^laptop))
    end
  end

  describe "a claim made in a hold whose enrolment the control API does not name" do
    # A control API from before it could say. A claim is let go of by its
    # enrolment and in no other way, so this one cannot be.
    test "is not removed, and its owner and an operator are told once", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      hold!(ada, DateTime.add(now, -600), DateTime.add(now, 600))
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -7_200))

      unnamed =
        laptop
        |> ControlStub.node(ada.id, "fd06::1")
        |> Map.drop(["enrollment_id", "registered_at"])

      sounded =
        alarms(fn ->
          for _event <- 1..3 do
            lists!(world, %{personal => [unnamed]})
            assert Events.poll(wait: 0) == :ok
          end
        end)

      assert sounded == [:device_removal_needs_attention]
      assert mails() == ["laptop.ada joined 6net"]
      assert removed() == []

      assert [%{node_id: ^laptop, removing: false, needs_attention: true}] =
               Devices.list(ada, live: false)

      # Set against her devices again, the hold says nothing new of it.
      Repo.update_all(from(a in SixnetAccounts.Accounts.Account, where: a.id == ^ada.id),
        set: [enrolment_hold_assessed_at: nil]
      )

      assert alarms(fn -> assert Events.poll(wait: 0) == :ok end) == []
      assert mails() == []
      assert removed() == []

      # The control API comes to name the enrolment, and the claim is in the
      # hold: now it can be let go of, and is.
      named = ControlStub.node_id_at(DateTime.add(now, -30))

      lists!(world, %{
        personal => [Map.put(ControlStub.node(named, ada.id, "fd06::1"), "node_id", laptop)]
      })

      assert alarms(fn -> assert Events.poll(wait: 0) == :ok end) == []
      assert removed() == [laptop]
      assert mails() == ["laptop.ada is being removed from 6net"]

      assert [%{node_id: ^laptop, removing: true, needs_attention: false}] =
               Devices.list(ada, live: false)
    end

    test "is not removed by a hold that begins after it was seen, and is not mailed", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -7_200))

      unnamed =
        laptop
        |> ControlStub.node(ada.id, "fd06::1")
        |> Map.drop(["enrollment_id", "registered_at"])

      lists!(world, %{personal => [unnamed]})
      assert Events.poll(wait: 0) == :ok
      assert mails() == ["laptop.ada joined 6net"]

      hold!(ada, DateTime.add(now, -600), DateTime.add(now, 600))

      sounded =
        alarms(fn ->
          assert Events.poll(wait: 0) == :ok
          lists!(world, %{personal => [unnamed]})
          assert Events.poll(wait: 0) == :ok
        end)

      assert sounded == [:device_removal_needs_attention]
      assert mails() == []
      assert removed() == []
      assert [%{needs_attention: true}] = Devices.list(ada, live: false)
    end
  end
end
