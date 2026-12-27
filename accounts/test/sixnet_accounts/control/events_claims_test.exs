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
      assert_receive {:email, %{subject: "laptop.ada was removed from 6net"}}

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
      assert_receive {:email, %{subject: "phone.ada was removed from 6net"}}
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
      assert_receive {:email, %{subject: "again.ada was removed from 6net"}}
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
end
