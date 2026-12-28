defmodule SixnetAccounts.Control.EventsClaimsTest do
  @moduledoc """
  What the events reader does about a claim on a node: a hold that begins
  after its device was seen, a time the control API does not give, a node that
  changes account, and a listing a later answer contradicts.
  """

  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureIO

  alias SixnetAccounts.Accounts.EnrolmentHold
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
  alias SixnetAccounts.Release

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

  # A hold as the release before this one kept it: on the account's own row.
  defp legacy_hold!(account, from, until, assessed \\ nil) do
    account
    |> Ecto.Changeset.change(
      enrolment_hold_from: from,
      enrolment_hold_until: until,
      enrolment_hold_assessed_at: assessed
    )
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
  # from the list, which is a list read a moment too early; `meanwhile!/3`
  # sets what happens, once, as one node is read by itself.
  defp control! do
    {:ok, world} =
      Agent.start_link(fn ->
        %{lists: %{}, finds: nil, news: [], fails: [], silent: [], meanwhile: nil}
      end)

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
        with [_network, "nodes", id] <- String.split(rest, "/"), do: meanwhile(world, id)
        %{lists: lists, finds: finds, fails: fails, silent: silent} = Agent.get(world, & &1)

        [network | _more] = String.split(rest, "/")

        case if(network in silent, do: :silent, else: String.split(rest, "/")) do
          :silent ->
            :no_answer

          [network, "nodes"] ->
            if network in fails,
              do: {500, %{error: "internal"}},
              else: {200, %{nodes: Map.get(lists, network, [])}}

          [network, "nodes", id] ->
            found = Enum.find(finds || Map.get(lists, network, []), &(&1["node_id"] == id))

            cond do
              network in fails -> {500, %{error: "internal"}}
              found -> {200, found}
              true -> {404, %{error: "not_found"}}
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

  # What happens while the reader reads this node by itself, the first time.
  defp meanwhile!(world, node_id, fun),
    do: Agent.update(world, &%{&1 | meanwhile: {node_id, fun}})

  defp meanwhile(world, id) do
    world
    |> Agent.get_and_update(fn
      %{meanwhile: {^id, fun}} = state -> {fun, %{state | meanwhile: nil}}
      state -> {nil, state}
    end)
    |> case do
      nil -> :ok
      fun -> fun.()
    end
  end

  # The control API answers for this network's nodes with a failure.
  defp fails!(world, org), do: Agent.update(world, &%{&1 | fails: [org.id]})

  # The control API gives no answer for this network's nodes.
  defp silent!(world, org), do: Agent.update(world, &%{&1 | silent: [org.id]})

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
      assert [_hold] = holds(ada)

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

    test "leaves a device that registered before it, and looks again when another reaches back",
         %{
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
      ada = legacy_hold!(ada, elem(ended, 0), elem(ended, 1))
      bob = legacy_hold!(bob, elem(running, 0), elem(running, 1))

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

        # The first poll after it, with both networks in the feed. His hold,
        # which is on his account's row and nowhere else, is taken up as a
        # window by it. Hers is no hold any more, and is not.
        assert Events.poll(wait: 0) == :ok
        {running_from, running_until} = was.running
        assert [%{held_from: ^running_from, held_until: ^running_until}] = holds(bob)
        assert holds(ada) == []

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
        # Taken up once, however often it is found on his row.
        assert [%{assessed_at: %DateTime{}}] = holds(bob)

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
      assert [%{held_from: from}] = holds(ada)
      assert DateTime.compare(from, DateTime.add(now, -3_600)) == :gt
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
      assert [%{assessed_at: %DateTime{}}] = holds(ada)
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

      hold!(ada, DateTime.add(now, -120), DateTime.add(now, 480), assessed_at: now)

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

  describe "a hold that was over when the next began" do
    # The reader was not running for the first hold. A second token ends. The
    # first stays as it was, and the second is a window beside it.
    test "stays as it was, and a device that registered in it is removed", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      first_from = DateTime.add(now, -3_600)
      first_until = DateTime.add(now, -3_000)
      hold!(ada, first_from, first_until)
      end_token_with_key!(ada, now, 60, 540)

      assert [
               %{held_from: ^first_from, held_until: ^first_until, assessed_at: nil},
               %{held_from: second_from, held_until: second_until, assessed_at: nil}
             ] = holds(ada)

      assert DateTime.diff(second_from, now) in -61..-59
      assert DateTime.diff(second_until, now) in 539..541

      # The device that joined in the first hold is found, and removed.
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -3_300))
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      assert mails() == ["laptop.ada is being removed from 6net"]
      assert [%{assessed_at: %DateTime{}}, %{assessed_at: %DateTime{}}] = holds(ada)
    end

    # Between two holds she could enrol, with a token that was good. What she
    # added then is hers, whichever of the holds had been looked at.
    for {name, assessed} <- [
          {"never set against her devices", nil},
          {"set against them part-way through", -3_500},
          {"set against them after it was over", -2_000}
        ] do
      test "leaves a device she added between the two, the first #{name}", %{
        ada: ada,
        personal: personal,
        now: now
      } do
        hold!(ada, DateTime.add(now, -3_600), DateTime.add(now, -3_000),
          assessed_at: ago(now, unquote(assessed))
        )

        end_token_with_key!(ada, now, 60, 540)

        world = control!()
        phone = ControlStub.node_id_at(DateTime.add(now, -1_800))

        lists!(world, %{
          personal => [ControlStub.node(phone, ada.id, "fd06::2", %{"name" => "phone.ada"})]
        })

        assert Events.poll(wait: 0) == :ok
        assert removed() == []
        assert mails() == ["phone.ada joined 6net"]

        # And listed again, it is still hers.
        lists!(world, %{
          personal => [ControlStub.node(phone, ada.id, "fd06::2", %{"name" => "phone.ada"})]
        })

        assert Events.poll(wait: 0) == :ok
        assert removed() == []
        assert %Device{removed_at: nil} = Repo.get!(Device, phone)
      end
    end

    # Her devices were set against the first hold while it was on. One
    # registered in it after that, the hold ended, and a second began before
    # the reader saw the device.
    test "still removes a device that registered in it after it was looked at", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      hold!(ada, DateTime.add(now, -3_600), DateTime.add(now, -3_000),
        assessed_at: DateTime.add(now, -3_500)
      )

      end_token_with_key!(ada, now, 60, 540)

      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -3_300))
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      assert mails() == ["laptop.ada is being removed from 6net"]
    end

    # The first hold was looked at once it was over, so it is not read for
    # again. A device that registered in it and is only heard of now is still
    # one it removes.
    test "removes a device heard of late, when it had been looked at after it was over", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      looked = DateTime.add(now, -2_000)
      hold!(ada, DateTime.add(now, -3_600), DateTime.add(now, -3_000), assessed_at: looked)
      end_token_with_key!(ada, now, 60, 540)

      # The second hold is looked at, with nothing of hers listed yet.
      world = control!()
      assert Events.poll(wait: 0) == :ok
      assert [%{assessed_at: ^looked}, %{assessed_at: %DateTime{}}] = holds(ada)

      laptop = ControlStub.node_id_at(DateTime.add(now, -3_300))
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      assert mails() == ["laptop.ada is being removed from 6net"]
    end

    test "and a third leaves both", %{ada: ada, personal: personal, now: now} do
      hold!(ada, DateTime.add(now, -7_200), DateTime.add(now, -6_600))
      hold!(ada, DateTime.add(now, -3_600), DateTime.add(now, -3_000))
      end_token_with_key!(ada, now, 60, 540)
      assert [_first, _second, _third] = holds(ada)

      world = control!()
      first = ControlStub.node_id_at(DateTime.add(now, -6_900))
      between = ControlStub.node_id_at(DateTime.add(now, -5_000))
      second = ControlStub.node_id_at(DateTime.add(now, -3_300))

      lists!(world, %{
        personal => [
          ControlStub.node(first, ada.id, "fd06::1"),
          ControlStub.node(between, ada.id, "fd06::2"),
          ControlStub.node(second, ada.id, "fd06::3")
        ]
      })

      assert Events.poll(wait: 0) == :ok
      assert Enum.sort(removed()) == Enum.sort([first, second])
      assert %Device{removed_at: nil} = Repo.get!(Device, between)
    end
  end

  describe "a hold that is on while another is" do
    test "holds a device that registered in both once", %{ada: ada, personal: personal, now: now} do
      hold!(ada, DateTime.add(now, -300), DateTime.add(now, 300))
      hold!(ada, DateTime.add(now, -100), DateTime.add(now, 500))

      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -50))
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      assert mails() == ["laptop.ada is being removed from 6net"]
      assert [%{assessed_at: %DateTime{}}, %{assessed_at: %DateTime{}}] = holds(ada)
    end
  end

  describe "a hold that was set against her devices while it was on" do
    # A device registered in it after that, and no event about it reached the
    # reader. The hold is over now, and nothing more can register in it.
    test "is set against them again once it is over, and then no more", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      hold!(ada, DateTime.add(now, -600), DateTime.add(now, -100),
        assessed_at: DateTime.add(now, -500)
      )

      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -200))

      # The feed is silent.
      Agent.update(
        world,
        &%{&1 | lists: %{personal.id => [ControlStub.node(laptop, ada.id, "fd06::1")]}}
      )

      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      assert mails() == ["laptop.ada is being removed from 6net"]

      ControlStub.full_calls()
      assert Events.poll(wait: 0) == :ok
      refute {"GET", "/networks/#{personal.id}/nodes"} in ControlStub.calls()
    end

    # Over by this clock, but a device could still be taken to have
    # registered in it (`Tokens.settle_seconds/0`).
    test "is not, while something could still register in it", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      hold!(ada, DateTime.add(now, -600), DateTime.add(now, -5),
        assessed_at: DateTime.add(now, -500)
      )

      control!()
      ControlStub.full_calls()
      assert Events.poll(wait: 0) == :ok
      refute {"GET", "/networks/#{personal.id}/nodes"} in ControlStub.calls()
    end
  end

  describe "an account whose devices the control API fails to answer for" do
    setup %{ada: ada, now: now} do
      ControlStub.answer_with(fn _call -> :ok end)
      grace = account!("grace@example.com")
      hers = request_network!(grace)
      assert Lanes.deliver(hers.id) == :done
      flush_mail()
      tablet = ControlStub.node_id_at(DateTime.add(now, -20))

      # Ada is the one read for first.
      assert ada.id < grace.id
      %{grace: grace, hers: Repo.reload!(hers), tablet: tablet}
    end

    # Ada's hold cannot be judged. Grace's can, and is.
    test "is passed over, and the others' holds are still judged", %{
      ada: ada,
      personal: personal,
      now: now,
      grace: grace,
      hers: hers,
      tablet: tablet
    } do
      hold!(ada, DateTime.add(now, -120), DateTime.add(now, 480))
      hold!(grace, DateTime.add(now, -120), DateTime.add(now, 480))

      world = control!()
      fails!(world, personal)

      Agent.update(
        world,
        &%{&1 | lists: %{hers.id => [ControlStub.node(tablet, grace.id, "fd06:2::1")]}}
      )

      log = ExUnit.CaptureLog.capture_log(fn -> assert Events.poll(wait: 0) == :ok end)

      assert removed() == [tablet]
      assert [%{assessed_at: %DateTime{}}] = holds(grace)
      assert [%{assessed_at: nil}] = holds(ada)
      assert log =~ ada.id
      refute log =~ grace.id

      # Once the control API answers for hers again, hers is judged too.
      Agent.update(world, &%{&1 | fails: []})
      assert Events.poll(wait: 0) == :ok
      assert [%{assessed_at: %DateTime{}}] = holds(ada)
    end

    # No answer at all for Ada's network, while the events are answered for.
    # It used to stop the poll before an event was read, every time.
    test "that gives no answer is passed over too, and the events are read", %{
      ada: ada,
      personal: personal,
      now: now,
      grace: grace,
      hers: hers,
      tablet: tablet
    } do
      hold!(ada, DateTime.add(now, -120), DateTime.add(now, 480))
      hold!(grace, DateTime.add(now, -120), DateTime.add(now, 480))

      world = control!()
      silent!(world, personal)
      lists!(world, %{hers => [ControlStub.node(tablet, grace.id, "fd06:2::1")]})
      cursor = State.get().cursor

      for _poll <- 1..3 do
        log = ExUnit.CaptureLog.capture_log(fn -> assert Events.poll(wait: 0) == :ok end)
        assert log =~ ada.id
      end

      assert State.get().cursor == cursor + 1
      assert removed() == [tablet]
      assert [%{assessed_at: %DateTime{}}] = holds(grace)
      # Hers is still to be done, and is not deleted undone.
      assert [%{assessed_at: nil}] = holds(ada)

      Agent.update(world, &%{&1 | silent: []})
      assert Events.poll(wait: 0) == :ok
      assert [%{assessed_at: %DateTime{}}] = holds(ada)
    end

    # Her own network is answered for. Her device is in another organisation
    # only, and that is the one that fails.
    test "in another organisation is passed over as well", %{
      ada: ada,
      now: now,
      grace: grace,
      hers: hers,
      tablet: tablet
    } do
      acme = acme!(ada)
      flush_mail()
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -20))
      lists!(world, %{acme => [ControlStub.node(laptop, ada.id, "fd06:1::1")]})
      assert Events.poll(wait: 0) == :ok
      flush_mail()

      hold!(ada, DateTime.add(now, -120), DateTime.add(now, 480))
      hold!(grace, DateTime.add(now, -120), DateTime.add(now, 480))
      fails!(world, acme)

      Agent.update(
        world,
        &%{
          &1
          | lists: Map.put(&1.lists, hers.id, [ControlStub.node(tablet, grace.id, "fd06:2::1")])
        }
      )

      log = ExUnit.CaptureLog.capture_log(fn -> assert Events.poll(wait: 0) == :ok end)

      assert removed() == [tablet]
      assert [%{assessed_at: nil}] = holds(ada)
      assert log =~ ada.id

      Agent.update(world, &%{&1 | fails: []})
      assert Events.poll(wait: 0) == :ok
      assert Enum.sort(removed()) == Enum.sort([tablet, laptop])
    end
  end

  describe "a device that is in two organisations before it is in its owner's own" do
    # It has left one of them, and the event that says so has not been read.
    # Whichever that is, the other still has it, and it is hers there.
    for left <- [:acme, :beta] do
      test "is removed by a hold when it has left #{left} and not the other", %{
        ada: ada,
        now: now
      } do
        orgs = %{acme: acme!(ada), beta: org!(ada, "Beta")}
        flush_mail()
        world = control!()
        laptop = ControlStub.node_id_at(DateTime.add(now, -20))

        lists!(world, %{
          orgs.acme => [ControlStub.node(laptop, ada.id, "fd06:1::1")],
          orgs.beta => [ControlStub.node(laptop, ada.id, "fd06:2::1")]
        })

        assert Events.poll(wait: 0) == :ok
        assert mails() == ["laptop.ada joined 6net"]
        assert length(addresses(laptop)) == 2

        # Gone from one, with nothing in the feed about it.
        Agent.update(world, &%{&1 | lists: Map.put(&1.lists, orgs[unquote(left)].id, [])})

        end_token_with_key!(ada, now, 120, 480)
        assert Events.poll(wait: 0) == :ok

        assert removed() == [laptop]
        assert mails() == ["laptop.ada is being removed from 6net"]
      end
    end

    test "is left when both say it is gone", %{ada: ada, now: now} do
      orgs = %{acme: acme!(ada), beta: org!(ada, "Beta")}
      flush_mail()
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -20))

      lists!(world, %{
        orgs.acme => [ControlStub.node(laptop, ada.id, "fd06:1::1")],
        orgs.beta => [ControlStub.node(laptop, ada.id, "fd06:2::1")]
      })

      assert Events.poll(wait: 0) == :ok
      flush_mail()

      Agent.update(world, &%{&1 | lists: %{}})
      end_token_with_key!(ada, now, 120, 480)
      assert Events.poll(wait: 0) == :ok

      assert removed() == []
      assert mails() == []
      assert [%{assessed_at: %DateTime{}}] = holds(ada)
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

  describe "a CLI token another account bound to a node a hold removes" do
    # The node was Bob's before it was hers, and a token of his is still
    # bound to it, with a key out. Her hold removes her claim. His token ends
    # because the node is not his any more, under his own account's row, and
    # the key it had out holds his enrolling, not hers.
    test "ends as the last owner's, and holds its own account", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      bob = account!("bob@example.com")
      laptop = ControlStub.node_id_at(DateTime.add(now, -20))
      his = bound!(bob, laptop, key: true)

      hold!(ada, DateTime.add(now, -120), DateTime.add(now, 480))
      world = control!()
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok

      assert removed() == [laptop]
      refute Tokens.live?(his.id)
      assert [%EnrolmentHold{account_id: held}] = Repo.all(EnrolmentHold) -- holds(ada)
      assert held == bob.id
      assert [_her_one] = holds(ada)
    end
  end

  # A token of the account's bound to the node, as a device that enrolled
  # with it leaves it: used, and with the key it joined by still out if
  # `key` says so.
  defp bound!(account, node_id, opts \\ []) do
    {_text, token} = cli_login!(account)
    now = DateTime.utc_now()

    Repo.update_all(from(t in SixnetAccounts.Cli.CliToken, where: t.id == ^token.id),
      set: [node_id: node_id, last_used_at: now]
    )

    if opts[:key] do
      Repo.insert!(%Enrolment{
        account_id: account.id,
        cli_token_id: token.id,
        key: "k-#{System.unique_integer([:positive])}",
        attempt: 1,
        label: "laptop",
        started_at: DateTime.add(now, -60),
        minted_at: DateTime.add(now, -60),
        expires_at: DateTime.add(now, 540)
      })
    end

    Repo.reload!(token)
  end

  # Every mail there is, as who it was sent to and its subject.
  defp sent(mails \\ []) do
    receive do
      {:email, %{to: [{_name, to}], subject: subject}} -> sent([{to, subject} | mails])
    after
      0 -> Enum.reverse(mails)
    end
  end

  describe "a CLI token left bound to a node that is another account's now" do
    # Bob had the laptop: it is in his personal network, and the token it
    # enrolled with is bound to it, the key that token asked for still out.
    # The node is Ada's now, by a claim of her own, made by a token of hers.
    setup %{ada: ada, personal: personal} do
      bob = account!("bob@example.com")
      bobs = request_network!(bob)
      assert Lanes.deliver(bobs.id) == :done
      bobs = Repo.reload!(bobs)
      flush_mail()

      node = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -3_600))
      device!(bob, node_id: node, name: "laptop.bob", enrollment_id: Ecto.UUID.generate())
      at = DateTime.utc_now()

      Repo.insert_all(DeviceAddress, [
        %{node_id: node, org_id: bobs.id, address: "fd06::b0b", inserted_at: at, updated_at: at}
      ])

      # Her token, and the enrolment she takes the node by.
      ControlStub.answer_with(fn _call -> :ok end)
      {_text, hers} = cli_login!(ada)
      {:ok, _answer} = Enrolling.enrol(ada, hers, "laptop", "her-key")

      # Her claim is made now: within the times of the window that ending his
      # token is about to open, give or take the clocks.
      claim = Ecto.UUID.generate()

      listed =
        ControlStub.node(node, ada.id, "fd06::ada", %{
          "enrollment_id" => claim,
          "registered_at" => DateTime.to_iso8601(DateTime.utc_now())
        })

      world = control!()
      lists!(world, %{personal => [listed], bobs => []})
      flush_mail()

      %{bob: bob, bobs: bobs, node: node, hers: Repo.reload!(hers), world: world, claim: claim}
    end

    # What is hers, and is to stay as it is whatever is done about his token.
    defp hers_untouched(%{ada: ada, personal: personal, node: node, hers: hers}) do
      assert %Device{account_id: owner, removed_at: nil, removal_refused_at: nil} =
               Repo.get!(Device, node)

      assert owner == ada.id
      assert addresses(node) == [{personal.id, "fd06::ada"}]
      assert removed() == []
      assert holds(ada) == []
      assert Tokens.live?(hers.id)
      assert Repo.reload!(hers).node_id == node
      assert [%{id: id}] = Tokens.list(ada)
      assert id == hers.id

      assert [%{node_id: ^node, removing: false, addresses: [%{address: "fd06::ada"}]}] =
               Devices.list(ada, live: false)
    end

    test "is ended by the reader when it writes the claim as hers, and nothing of hers is touched",
         %{ada: ada, bob: bob, node: node, hers: hers} = context do
      his = bound!(bob, node, key: true)
      assert Events.poll(wait: 0) == :ok

      # His token ends, and the key it had out holds his enrolling. She is
      # told the device joined, which it did, and he is told nothing.
      refute Tokens.live?(his.id)
      assert Repo.reload!(his).revoked_at
      assert [%EnrolmentHold{account_id: held}] = Repo.all(EnrolmentHold)
      assert held == bob.id
      assert sent() == [{ada.email, "laptop.ada joined 6net"}]

      # So her token is not refused for it.
      assert {:ok, :bound} = Devices.bind(ada, hers, node)
      hers_untouched(context)

      # His window is set against his devices, and then again once it is
      # over. Her claim was made within its times, and is not his.
      assert Events.poll(wait: 0) == :ok
      assert [%EnrolmentHold{assessed_at: %DateTime{}} = window] = Repo.all(EnrolmentHold)
      row = Repo.get!(Device, node)
      assert Devices.registered_within?(row.registered_at, window.held_from, window.held_until)

      Repo.update_all(EnrolmentHold,
        set: [
          held_from: DateTime.add(window.held_from, -600),
          held_until: DateTime.add(window.held_until, -600),
          assessed_at: DateTime.add(window.assessed_at, -600)
        ]
      )

      assert Events.poll(wait: 0) == :ok
      hers_untouched(context)
      assert sent() == []

      # He has neither the device nor the sign-in on his page.
      assert Devices.list(bob, live: false) == []
      assert Tokens.list(bob) == []
    end

    test "is ended by her binding, when the control API says the node is hers, and nothing of hers is touched",
         %{ada: ada, bob: bob, node: node, hers: hers} = context do
      his = bound!(bob, node, key: true)
      # The row is his still, and does not say when his claim was made: the
      # reader has read nothing since the node became hers.
      Repo.update_all(from(d in Device, where: d.node_id == ^node), set: [registered_at: nil])

      assert {:ok, :bound} = Devices.bind(ada, hers, node)

      refute Tokens.live?(his.id)
      assert Repo.reload!(his).revoked_at
      assert [%EnrolmentHold{account_id: held}] = Repo.all(EnrolmentHold)
      assert held == bob.id
      assert Tokens.live?(hers.id)
      assert Repo.reload!(hers).node_id == node
      # Nobody is told anything by a binding.
      assert sent() == []
      # He has the device on his page until the reader reads that it is
      # hers, and not the sign-in.
      assert [%{node_id: ^node}] = Devices.list(bob, live: false)
      assert Tokens.list(bob) == []

      # The reader sets his window against his devices first. The row it
      # finds is his by what it says, and the control API says the node is
      # not: it is left, and then written as hers.
      assert Events.poll(wait: 0) == :ok
      assert [%EnrolmentHold{assessed_at: %DateTime{}}] = Repo.all(EnrolmentHold)
      assert sent() == [{ada.email, "laptop.ada joined 6net"}]
      hers_untouched(context)

      assert Events.poll(wait: 0) == :ok
      hers_untouched(context)
      assert sent() == []
      assert Devices.list(bob, live: false) == []
    end

    # The reader ends such a token when it writes the node as hers. A node
    # that was hers already, by the claim listed, is not written again, and
    # is not read again: the token is left for her binding, or her login
    # from the device, to end.
    test "is left by the reader when the node was hers already", %{
      ada: ada,
      bob: bob,
      node: node,
      hers: hers,
      claim: claim
    } do
      his = bound!(bob, node, key: true)

      Repo.update_all(from(d in Device, where: d.node_id == ^node),
        set: [account_id: ada.id, enrollment_id: claim]
      )

      assert Events.poll(wait: 0) == :ok
      assert Tokens.live?(his.id)
      assert Repo.all(EnrolmentHold) == []
      assert sent() == []

      assert {:ok, :bound} = Devices.bind(ada, hers, node)
      refute Tokens.live?(his.id)
    end

    # The row was written as hers before the reader ended such tokens, so
    # the reader does not come to it again. The pass that is run once after
    # that release is deployed ends it, as the reader would have.
    defp hers_before!(%{ada: ada, personal: personal, node: node, claim: claim}) do
      at = DateTime.utc_now()

      Repo.update_all(from(d in Device, where: d.node_id == ^node),
        set: [account_id: ada.id, name: "laptop.ada", enrollment_id: claim]
      )

      Repo.delete_all(from(a in DeviceAddress, where: a.node_id == ^node))

      Repo.insert_all(DeviceAddress, [
        %{
          node_id: node,
          org_id: personal.id,
          address: "fd06::ada",
          inserted_at: at,
          updated_at: at
        }
      ])
    end

    test "is ended by the pass run once, when the node was hers already and the control API says so",
         %{ada: ada, bob: bob, node: node} = context do
      his = bound!(bob, node, key: true)
      hers_before!(context)
      assert Events.poll(wait: 0) == :ok
      assert Tokens.live?(his.id)

      assert {1, said} = with_io(&Release.end_left_tokens/0)
      assert said == "ended: 1 tokens; left as they are: 0\n"

      refute Tokens.live?(his.id)
      assert [%EnrolmentHold{account_id: held}] = Repo.all(EnrolmentHold)
      assert held == bob.id
      assert sent() == []
      assert removed() == []
      assert %Device{account_id: owner, removed_at: nil} = Repo.get!(Device, node)
      assert owner == ada.id

      assert {0, "ended: 0 tokens; left as they are: 0\n"} = with_io(&Release.end_left_tokens/0)
      assert [%EnrolmentHold{}] = Repo.all(EnrolmentHold)
      assert sent() == []
    end

    test "is left by that pass when the control API does not say the node is hers",
         %{bob: bob, bobs: bobs, node: node, personal: personal, world: world} = context do
      his = bound!(bob, node, key: true)
      hers_before!(context)

      # His again, in his network; gone; and a failure to answer.
      back = fn ->
        lists!(world, %{personal => [], bobs => [ControlStub.node(node, bob.id, "fd06::b0b")]})
      end

      for change <- [back, fn -> finds!(world, []) end, fn -> fails!(world, personal) end] do
        change.()
        assert {0, "ended: 0 tokens; left as they are: 1\n"} = with_io(&Release.end_left_tokens/0)
        assert Tokens.live?(his.id)
        assert Repo.all(EnrolmentHold) == []
        assert sent() == []
      end

      # A row that says the device has left her is nobody's, and is not
      # looked at.
      Repo.update_all(from(d in Device, where: d.node_id == ^node),
        set: [removed_at: DateTime.utc_now()]
      )

      assert {0, "ended: 0 tokens; left as they are: 0\n"} = with_io(&Release.end_left_tokens/0)
      assert Tokens.live?(his.id)
    end

    # The list was read a moment before the node went back to him, or was
    # never right. The reader ends a token on what the node says when it is
    # read again, and not on the list.
    test "is not ended by the reader on a listing that the node, read again, contradicts", %{
      bob: bob,
      node: node,
      world: world
    } do
      his = bound!(bob, node, key: true)

      for again <- [[ControlStub.node(node, bob.id, "fd06::b0b")], []] do
        finds!(world, again)
        Agent.update(world, &%{&1 | news: Map.keys(&1.lists)})
        assert Events.poll(wait: 0) == :ok

        assert Tokens.live?(his.id)
        assert Repo.all(EnrolmentHold) == []
        assert %Device{account_id: owner} = Repo.get!(Device, node)
        assert owner == bob.id
        assert sent() == []
      end
    end

    # One the device has not used for longer than a token lasts unused. It
    # names the node until it is ended, whether or not it still works.
    test "and long unused is ended by the reader as well", %{bob: bob, node: node} = context do
      his = bound!(bob, node)
      age(his, [:inserted_at, :last_used_at], 100 * 86_400)

      assert Events.poll(wait: 0) == :ok
      assert Repo.reload!(his).revoked_at
      assert Repo.all(EnrolmentHold) == []
      assert {:ok, :bound} = Devices.bind(context.ada, context.hers, node)
      hers_untouched(context)
    end

    # Dead by disuse, as this service reads it: his device's sign-in lapsed
    # longer ago than an unused token is given, and the token has not been
    # used since. Two things could end it as the node is written as hers:
    # the revoking of tokens that had ended by themselves, and the ending of
    # a token left on a node that is another account's now. The first does,
    # and the second then finds none. So it is ended once and nobody is told
    # of it. His enrolling is not held, as it is not for any token that ends
    # by going unused: the key here is one no such token could have asked
    # for, and is there to show which of the two ended it.
    test "and dead by disuse already is revoked once as the node is written as hers, with no hold",
         %{ada: ada, bob: bob, node: node} = context do
      his = bound!(bob, node, key: true)
      long_ago = DateTime.add(DateTime.utc_now(), -100 * 86_400)
      age(his, [:inserted_at, :last_used_at], 100 * 86_400)

      Repo.update_all(from(d in Device, where: d.node_id == ^node),
        set: [sign_in_expires_at: long_ago]
      )

      refute Tokens.live?(his.id)

      assert Events.poll(wait: 0) == :ok
      assert %{revoked_at: %DateTime{} = ended} = Repo.reload!(his)
      assert Repo.all(EnrolmentHold) == []
      assert sent() == [{ada.email, "laptop.ada joined 6net"}]

      # The next poll has nothing left to end, to hold, or to say.
      assert Events.poll(wait: 0) == :ok
      assert Repo.reload!(his).revoked_at == ended
      assert Repo.all(EnrolmentHold) == []
      assert sent() == []

      assert {:ok, :bound} = Devices.bind(ada, context.hers, node)
      hers_untouched(context)
    end

    test "and long unused does not keep her from binding", %{bob: bob, node: node} = context do
      his = bound!(bob, node)
      age(his, [:inserted_at, :last_used_at], 100 * 86_400)

      assert {:ok, :bound} = Devices.bind(context.ada, context.hers, node)
      assert Repo.reload!(his).revoked_at
      assert Repo.all(EnrolmentHold) == []
      assert Events.poll(wait: 0) == :ok
      hers_untouched(context)
    end

    # Her binding ends his token on the control API's answer to that request
    # and on nothing kept here.
    test "is not ended by her binding when the control API does not say the node is hers", %{
      ada: ada,
      bob: bob,
      bobs: bobs,
      personal: personal,
      node: node,
      hers: hers,
      world: world
    } do
      his = bound!(bob, node, key: true)
      # What is kept here says it is hers.
      Repo.update_all(from(d in Device, where: d.node_id == ^node), set: [account_id: ada.id])

      untouched = fn ->
        assert Tokens.live?(his.id)
        assert Repo.reload!(hers).node_id == nil
        assert Repo.all(EnrolmentHold) == []
        assert sent() == []
      end

      # It is nobody's: her network has no such node.
      lists!(world, %{personal => [], bobs => []})
      assert {:error, :not_found} = Devices.bind(ada, hers, node)
      untouched.()

      # It is his.
      lists!(world, %{personal => [ControlStub.node(node, bob.id, "fd06::b0b")]})
      assert {:error, :not_found} = Devices.bind(ada, hers, node)
      untouched.()

      # It is hers, by a claim made before her token's enrolment began.
      early = %{"registered_at" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -900))}
      lists!(world, %{personal => [ControlStub.node(node, ada.id, "fd06::ada", early)]})
      assert {:error, :too_early} = Devices.bind(ada, hers, node)
      untouched.()

      # It gives no time for her claim.
      lists!(world, %{
        personal => [ControlStub.node(node, ada.id, "fd06::ada", %{"registered_at" => nil})]
      })

      assert {:error, :unknown} = Devices.bind(ada, hers, node)
      untouched.()

      # It answers with a failure, and then not at all.
      fails!(world, personal)
      assert {:error, :unknown} = Devices.bind(ada, hers, node)
      untouched.()

      ControlStub.answer_with(fn
        %{method: "GET"} -> :no_answer
        _call -> :ok
      end)

      assert {:error, :unknown} = Devices.bind(ada, hers, node)
      untouched.()
    end

    # His device is gone from every organisation of his, and nobody else has
    # been seen to have it: the reader has read only his network. That is
    # what a device that leaves 6net by itself looks like, and its login is
    # his to end.
    defp gone!(%{bob: bob, bobs: bobs, node: node, world: world}) do
      his = bound!(bob, node, key: true)
      Agent.update(world, &%{&1 | news: [bobs.id]})

      assert Events.poll(wait: 0) == :ok
      assert %Device{account_id: owner, removed_at: %DateTime{}} = Repo.get!(Device, node)
      assert owner == bob.id
      his
    end

    test "is left when his device is only gone", context do
      his = gone!(context)

      assert Tokens.live?(his.id)
      assert Repo.all(EnrolmentHold) == []
      assert sent() == []
      assert removed() == []
      assert [%{id: id}] = Tokens.list(context.bob)
      assert id == his.id
    end

    test "is ended when the node that was gone is seen to be hers, by the reader",
         %{ada: ada, bob: bob, personal: personal, node: node, hers: hers, world: world} = context do
      his = gone!(context)
      Agent.update(world, &%{&1 | news: [personal.id]})
      assert Events.poll(wait: 0) == :ok

      refute Tokens.live?(his.id)
      assert [%EnrolmentHold{account_id: held}] = Repo.all(EnrolmentHold)
      assert held == bob.id
      assert sent() == [{ada.email, "laptop.ada joined 6net"}]
      assert {:ok, :bound} = Devices.bind(ada, hers, node)
      hers_untouched(context)

      # His window is set against his devices, and reaches nothing of hers.
      assert Events.poll(wait: 0) == :ok
      assert [%EnrolmentHold{assessed_at: %DateTime{}}] = Repo.all(EnrolmentHold)
      hers_untouched(context)
      assert sent() == []
    end

    test "is ended when the node that was gone is hers by the control API's word, by her binding",
         %{ada: ada, bob: bob, personal: personal, node: node, hers: hers, world: world} = context do
      his = gone!(context)
      assert {:ok, :bound} = Devices.bind(ada, hers, node)

      refute Tokens.live?(his.id)
      assert [%EnrolmentHold{account_id: held}] = Repo.all(EnrolmentHold)
      assert held == bob.id
      assert sent() == []

      Agent.update(world, &%{&1 | news: [personal.id]})
      assert Events.poll(wait: 0) == :ok
      assert [%EnrolmentHold{assessed_at: %DateTime{}}] = Repo.all(EnrolmentHold)
      assert sent() == [{ada.email, "laptop.ada joined 6net"}]
      hers_untouched(context)

      assert Events.poll(wait: 0) == :ok
      hers_untouched(context)
      assert sent() == []
    end
  end

  describe "a CLI token its owner binds while the reader is reading" do
    # Bob's token, and the enrolment he takes a node by.
    setup %{} do
      bob = account!("bob@example.com")
      bobs = request_network!(bob)
      assert Lanes.deliver(bobs.id) == :done
      {_text, his} = cli_login!(bob)
      {:ok, _answer} = Enrolling.enrol(bob, his, "laptop", "his-key")
      flush_mail()
      %{bob: bob, bobs: Repo.reload!(bobs), his: Repo.reload!(his)}
    end

    # The node as the control API has it once it is Bob's: by a claim made
    # now, after his enrolment began.
    defp his_now(node, bob) do
      ControlStub.node(node, bob.id, "fd06::b0b", %{
        "name" => "laptop.bob",
        "enrollment_id" => Ecto.UUID.generate(),
        "registered_at" => DateTime.to_iso8601(DateTime.utc_now())
      })
    end

    # The list the reader reads says the laptop is Ada's, by a new claim: a
    # node it does not read again. While it reads another node of the page
    # again, the laptop goes to Bob on the control API, and his token is
    # bound to it on the control API's word. That token was not there when
    # the reader looked, on a node the reader did not ask about afterwards.
    test "to a node of the page that is not read again, is left",
         %{ada: ada, personal: personal, bob: bob, bobs: bobs, his: his} do
      laptop = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -3_600))
      device!(bob, node_id: laptop, name: "laptop.bob", enrollment_id: Ecto.UUID.generate())

      # Another node of hers on the page, which the reader has to read again:
      # its row is marked removed and names no claim.
      desk = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -7_200))
      device!(ada, node_id: desk, name: "desk.ada", removed_at: DateTime.utc_now())

      hers =
        ControlStub.node(laptop, ada.id, "fd06::ada", %{
          "enrollment_id" => Ecto.UUID.generate(),
          "registered_at" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -2))
        })

      her_desk =
        ControlStub.node(desk, ada.id, "fd06::de5c", %{"enrollment_id" => Ecto.UUID.generate()})

      world = control!()
      lists!(world, %{personal => [hers, her_desk]})
      test = self()

      meanwhile!(world, desk, fn ->
        Agent.update(world, fn state ->
          %{state | lists: %{personal.id => [her_desk], bobs.id => [his_now(laptop, bob)]}}
        end)

        send(test, {:bound, Devices.bind(bob, his, laptop)})
      end)

      assert Events.poll(wait: 0) == :ok
      assert_received {:bound, {:ok, :bound}}

      assert Tokens.live?(his.id)
      assert Repo.reload!(his).node_id == laptop
      assert Repo.all(EnrolmentHold) == []

      # The events that follow list it as his. Nothing of his is removed,
      # and he is told of no removal.
      Agent.update(world, &%{&1 | news: [bobs.id, personal.id]})
      assert Events.poll(wait: 0) == :ok

      assert %Device{account_id: owner, removed_at: nil} = Repo.get!(Device, laptop)
      assert owner == bob.id
      assert removed() == []
      assert Tokens.live?(his.id)
      assert Repo.all(EnrolmentHold) == []
      refute Enum.any?(sent(), fn {_to, subject} -> subject =~ "removed" end)
    end

    # Her hold is set against two claims of hers, each read again in turn.
    # While the second is read, the first goes to Bob on the control API and
    # his token is bound to it. The reader read that node before his token
    # was there, and what it was told then says nothing about him.
    test "to a node a hold covers, after that node was read again, is left",
         %{ada: ada, personal: personal, now: now, bob: bob, bobs: bobs, his: his} do
      first = ControlStub.node_id_at(DateTime.add(now, -30))
      second = ControlStub.node_id_at(DateTime.add(now, -20))
      true = first < second
      hold!(ada, DateTime.add(now, -120), DateTime.add(now, 480))

      her_first = ControlStub.node(first, ada.id, "fd06::1")
      her_second = ControlStub.node(second, ada.id, "fd06::2")
      world = control!()
      lists!(world, %{personal => [her_first, her_second]})
      test = self()

      meanwhile!(world, second, fn ->
        Agent.update(world, fn state ->
          %{state | lists: %{personal.id => [her_second], bobs.id => [his_now(first, bob)]}}
        end)

        send(test, {:bound, Devices.bind(bob, his, first)})
      end)

      flush_mail()
      assert Events.poll(wait: 0) == :ok
      assert_received {:bound, {:ok, :bound}}

      assert Tokens.live?(his.id)
      assert Repo.reload!(his).node_id == first
      assert Repo.all(EnrolmentHold) -- holds(ada) == []
      assert [%EnrolmentHold{assessed_at: %DateTime{}}] = holds(ada)
      refute Enum.any?(sent(), fn {to, _subject} -> to == bob.email end)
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
      Repo.update_all(from(h in EnrolmentHold, where: h.account_id == ^ada.id),
        set: [assessed_at: nil]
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

  describe "a hold's window" do
    @month 30 * 86_400

    # Over for a month, and set against her devices after it was over.
    defp old_hold!(ada, now) do
      hold!(ada, DateTime.add(now, -@month - 600), DateTime.add(now, -@month - 60),
        assessed_at: DateTime.add(now, -@month)
      )
    end

    test "is deleted a month after it ended, by a poll that has nothing left to read", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      old_hold!(ada, now)
      recent_until = DateTime.add(now, -3_000)
      hold!(ada, DateTime.add(now, -3_600), recent_until, assessed_at: DateTime.add(now, -2_000))

      # A poll that reads an event may have more to read, about a device
      # that registered in a window.
      world = control!()
      lists!(world, %{personal => []})
      assert Events.poll(wait: 0) == :ok
      assert [_old, _recent] = holds(ada)

      assert Events.poll(wait: 0) == :ok
      assert [%{held_until: ^recent_until}] = holds(ada)
    end

    # It is over, and old, and was only looked at while it was on. What
    # registered in it late is found before it goes.
    test "is set against her devices a last time before it is", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      from = DateTime.add(now, -@month - 600)
      hold!(ada, from, DateTime.add(now, -@month - 60), assessed_at: DateTime.add(from, 10))
      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -@month - 200))

      Agent.update(
        world,
        &%{&1 | lists: %{personal.id => [ControlStub.node(laptop, ada.id, "fd06::1")]}}
      )

      assert Events.poll(wait: 0) == :ok
      assert removed() == [laptop]
      assert holds(ada) == []
    end

    # It was only looked at while it was on, and her devices cannot be read
    # now. It stays until they have been.
    test "is kept while it has not been set against her devices since it ended", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      from = DateTime.add(now, -@month - 600)
      hold!(ada, from, DateTime.add(now, -@month - 60), assessed_at: DateTime.add(from, 10))
      world = control!()
      fails!(world, personal)

      ExUnit.CaptureLog.capture_log(fn -> assert Events.poll(wait: 0) == :ok end)
      assert [%{held_from: ^from}] = holds(ada)
    end

    # Three of her devices could not be removed, and say so. One registered
    # in the old window. One names no time, and is held by any window she
    # has. One was never in a hold: its mark is from her own removal of it.
    test "takes with it the mark on a claim that no window holds any more", %{ada: ada, now: now} do
      old_hold!(ada, now)
      mark = [removal_refused_at: DateTime.add(now, -60)]
      in_old = device!(ada, [registered_at: DateTime.add(now, -@month - 300)] ++ mark)
      her_own = device!(ada, [registered_at: DateTime.add(now, -86_400)] ++ mark)
      untimed = device!(ada, mark)

      # With another window still there, the one with no time stays held.
      hold!(ada, DateTime.add(now, -3_600), DateTime.add(now, -3_000),
        assessed_at: DateTime.add(now, -2_000)
      )

      control!()
      assert Events.poll(wait: 0) == :ok
      assert [_recent] = holds(ada)

      refute Repo.reload!(in_old).removal_refused_at
      assert Repo.reload!(her_own).removal_refused_at
      assert Repo.reload!(untimed).removal_refused_at

      needing = for d <- Devices.list(ada, live: false), d.needs_attention, do: d.node_id
      assert Enum.sort(needing) == Enum.sort([her_own.node_id, untimed.node_id])
    end

    test "and the last one takes the mark on a claim that names no time", %{ada: ada, now: now} do
      old_hold!(ada, now)
      untimed = device!(ada, removal_refused_at: DateTime.add(now, -60))

      control!()
      assert Events.poll(wait: 0) == :ok
      assert holds(ada) == []
      refute Repo.reload!(untimed).removal_refused_at
    end

    # She asked for these to be removed herself, and each still cannot be:
    # one removal was refused, one is waiting. A claim that names no time is
    # inside every window, and one registered in the old window. Deleting
    # the window does not make either a device that is to stay.
    test "leaves the mark on a claim she asked to have removed, refused or still to be done", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      old_hold!(ada, now)
      mark = [removal_refused_at: DateTime.add(now, -60)]
      untimed = device!(ada, mark)
      in_old = device!(ada, [registered_at: DateTime.add(now, -@month - 300)] ++ mark)
      # Another, that only the reader was to remove, for the hold.
      held = device!(ada, [registered_at: DateTime.add(now, -@month - 300)] ++ mark)

      asked = fn device, actor, state ->
        fn -> SixnetAccounts.Control.Commands.remove_device(personal, device, actor) end
        |> command!()
        |> Ecto.Changeset.change(state: state)
        |> Repo.update!()
      end

      her = SixnetAccounts.Control.Commands.actor(ada)
      asked.(untimed, her, :refused)
      asked.(in_old, her, :waiting)
      asked.(held, nil, :refused)

      control!()
      assert Events.poll(wait: 0) == :ok
      assert holds(ada) == []

      assert Repo.reload!(untimed).removal_refused_at
      assert Repo.reload!(in_old).removal_refused_at
      refute Repo.reload!(held).removal_refused_at

      needing = for d <- Devices.list(ada, live: false), d.needs_attention, do: d.node_id
      assert needing == [untimed.node_id]
    end
  end

  describe "the mark on a device that could not be removed" do
    # Her own removal of it was refused: the control API did not say which
    # enrolment made the claim. No hold has anything to do with it.
    setup %{ada: ada, now: now} do
      laptop = ControlStub.node_id_at(DateTime.add(now, -7_200))

      device!(ada,
        node_id: laptop,
        name: "laptop.ada",
        removal_refused_at: DateTime.add(now, -60)
      )

      assert [%{needs_attention: true}] = Devices.list(ada, live: false)
      %{laptop: laptop}
    end

    test "goes when the control API names the claim's enrolment", %{
      ada: ada,
      personal: personal,
      laptop: laptop
    } do
      world = control!()
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok

      claim = ControlStub.claim_of(laptop)

      assert %Device{enrollment_id: ^claim, removal_refused_at: nil, removed_at: nil} =
               Repo.get!(Device, laptop)

      assert [%{needs_attention: false}] = Devices.list(ada, live: false)
      assert removed() == []
      assert mails() == []
    end

    test "stays while it still does not", %{ada: ada, personal: personal, laptop: laptop} do
      world = control!()

      unnamed =
        laptop |> ControlStub.node(ada.id, "fd06::1") |> Map.drop(["enrollment_id"])

      lists!(world, %{personal => [unnamed]})
      assert Events.poll(wait: 0) == :ok
      assert [%{needs_attention: true}] = Devices.list(ada, live: false)
    end

    test "goes when the device is gone from every organisation of hers", %{
      ada: ada,
      personal: personal,
      laptop: laptop
    } do
      Repo.insert!(%DeviceAddress{node_id: laptop, org_id: personal.id, address: "fd06::1"})
      world = control!()
      lists!(world, %{personal => []})
      assert Events.poll(wait: 0) == :ok

      assert %Device{removed_at: %DateTime{}, removal_refused_at: nil} =
               Repo.get!(Device, laptop)

      assert Devices.list(ada, live: false) == []
    end
  end

  describe "the holds accounts had on their own rows" do
    # The statement the migration runs, from the migration.
    defp copy_holds! do
      migration = Module.concat(SixnetAccounts.Repo.Migrations, KeepEnrolmentHoldsAsWindows)

      if not Code.ensure_loaded?(migration) do
        Code.require_file(
          "priv/repo/migrations/20261229000200_keep_enrolment_holds_as_windows.exs"
        )
      end

      Repo.query!(apply(migration, :copy, []))
    end

    test "are each copied as a window, and not taken up a second time", %{ada: ada, now: now} do
      {from, until, assessed} =
        {DateTime.add(now, -120), DateTime.add(now, 480), DateTime.add(now, -60)}

      legacy_hold!(ada, from, until, assessed)
      bob = legacy_hold!(account!("bob@example.com"), from, until)
      none = account!("carol@example.com")

      copy_holds!()

      assert [%{held_from: ^from, held_until: ^until, assessed_at: ^assessed}] = holds(ada)
      assert [%{held_from: ^from, held_until: ^until, assessed_at: nil}] = holds(bob)
      assert holds(none) == []

      # They are still on the accounts' rows, where the reader looks for one
      # written since.
      control!()
      assert Events.poll(wait: 0) == :ok
      assert [_one] = holds(ada)
      assert [_one] = holds(bob)
    end

    # The release before this one is still running when the copy is made,
    # and writes a hold where it always did.
    test "and one written there afterwards is taken up by the reader, and holds", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      copy_holds!()
      assert holds(ada) == []

      {from, until} = {DateTime.add(now, -120), DateTime.add(now, 480)}
      legacy_hold!(ada, from, until)

      world = control!()
      laptop = ControlStub.node_id_at(DateTime.add(now, -20))
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok

      assert [%{held_from: ^from, held_until: ^until, assessed_at: %DateTime{}}] = holds(ada)
      assert removed() == [laptop]
      assert DateTime.compare(Tokens.held_until(ada), until) == :gt
    end

    # What the release before this one does when a token with a key out
    # ends: its `hold/3`, as it is on `main`.
    defp old_release_hold!(account, from, until) do
      row = Repo.reload!(account)
      earliest = fn a, b -> if DateTime.compare(a, b) == :gt, do: b, else: a end
      latest = fn a, b -> if DateTime.compare(a, b) == :gt, do: a, else: b end

      {from, until} =
        if row.enrolment_hold_until &&
             (is_nil(row.enrolment_hold_assessed_at) or
                DateTime.compare(row.enrolment_hold_until, from) == :gt),
           do:
             {earliest.(row.enrolment_hold_from || from, from),
              latest.(row.enrolment_hold_until, until)},
           else: {from, until}

      Repo.update_all(from(a in SixnetAccounts.Accounts.Account, where: a.id == ^account.id),
        set: [
          enrolment_hold_from: from,
          enrolment_hold_until: until,
          enrolment_hold_assessed_at: nil,
          updated_at: DateTime.utc_now()
        ]
      )

      Repo.reload!(account)
    end

    # The two releases take turns while this one is put out. The release
    # before joins a new hold onto one on the row that it does not know to
    # have been set against her devices, however old.
    test "and the release before does not join its next hold onto one this reader has done", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      # It ended a token two hours ago, and this reader made a window of
      # that and set it against her devices.
      {from, until} = {DateTime.add(now, -7_300), DateTime.add(now, -6_700)}
      old_release_hold!(ada, from, until)
      world = control!()
      assert Events.poll(wait: 0) == :ok
      assert [%{held_from: ^from, held_until: ^until, assessed_at: %DateTime{}}] = holds(ada)
      assert %DateTime{} = Repo.reload!(ada).enrolment_hold_assessed_at

      # An hour ago, when she could enrol, a device of hers joined.
      laptop = ControlStub.node_id_at(DateTime.add(now, -3_600))
      lists!(world, %{personal => [ControlStub.node(laptop, ada.id, "fd06::1")]})
      assert Events.poll(wait: 0) == :ok
      assert mails() == ["laptop.ada joined 6net"]

      # Now it ends another token, with a key asked for a minute ago.
      {later_from, later_until} = {DateTime.add(now, -60), DateTime.add(now, 540)}
      ada = old_release_hold!(ada, later_from, later_until)
      assert ada.enrolment_hold_from == later_from

      assert Events.poll(wait: 0) == :ok
      assert Events.poll(wait: 0) == :ok

      assert [%{held_from: ^from}, %{held_from: ^later_from, held_until: ^later_until}] =
               holds(ada)

      assert removed() == []
      assert mails() == []
      assert %Device{removed_at: nil} = Repo.get!(Device, laptop)
    end

    # The reader has not made a window of it yet, and the release before
    # already refuses her an enrolment for it.
    test "and one the reader has not taken up yet already keeps her from enrolling", %{
      ada: ada,
      now: now
    } do
      until = DateTime.add(now, 480)
      ada = old_release_hold!(ada, DateTime.add(now, -120), until)
      assert holds(ada) == []

      assert Tokens.held_until(ada) == DateTime.add(until, Tokens.settle_seconds())

      ControlStub.answer_with(fn _call -> :ok end)
      {_text, token} = cli_login!(ada)
      assert {:error, {:held, _until}} = Enrolling.enrol(ada, token, "laptop", "a-key")
      assert Repo.all(Enrolment) == []
    end

    test "but not one so old that its window would be gone", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      legacy_hold!(ada, DateTime.add(now, -40 * 86_400), DateTime.add(now, -39 * 86_400))
      control!()
      ControlStub.full_calls()
      assert Events.poll(wait: 0) == :ok
      assert holds(ada) == []
      # Nothing was read for it either.
      refute {"GET", "/networks/#{personal.id}/nodes"} in ControlStub.calls()
    end
  end

  defp ago(_now, nil), do: nil
  defp ago(now, seconds), do: DateTime.add(now, seconds)

  defp org!(ada, name) do
    ControlStub.answer_with(fn _call -> :ok end)
    {:ok, org} = Orgs.create(ada, name)
    assert Lanes.deliver(org.id) == :done
    Repo.reload!(org)
  end
end
