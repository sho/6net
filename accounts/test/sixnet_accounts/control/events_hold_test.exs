defmodule SixnetAccounts.Control.EventsHoldTest do
  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Cli.Enrolling
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Events
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs.Device

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    ada = account!("ada@example.com")
    personal = request_network!(ada)
    assert Lanes.deliver(personal.id) == :done
    ControlStub.full_calls()
    flush_mail()

    # A CLI token ended an hour ago, with join material that works for two.
    now = DateTime.utc_now()

    ada =
      ada
      |> Ecto.Changeset.change(
        enrolment_hold_from: DateTime.add(now, -3_600),
        enrolment_hold_until: DateTime.add(now, 3_600)
      )
      |> Repo.update!()

    %{ada: ada, personal: Repo.reload!(personal), now: now}
  end

  defp flush_mail do
    receive do
      {:email, _mail} -> flush_mail()
    after
      0 -> :ok
    end
  end

  # A node id minted at `at`, as the control API mints one when it registers.
  defp node_id_at(at), do: ControlStub.node_id_at(at)

  defp removed do
    Repo.all(
      from(c in Command,
        where: c.kind == :remove_device,
        select: fragment("?->>'node_id'", c.body)
      )
    )
  end

  # The feed has one `nodes` event, after the hold has ended; the network
  # lists `nodes`, and finds each.
  defp control(personal, nodes) do
    ControlStub.answer_with(fn
      %{method: "GET", path: "/events", query: query} ->
        if query =~ "&limit=1" do
          {200, %{events: [State.get().anchor], cursor: State.get().cursor}}
        else
          event = %{
            "position" => 1,
            "network_id" => personal.id,
            "resource" => "nodes",
            "record_id" => UUIDv7.generate(),
            "occurred_at" => "2027-01-01T00:00:00.000000Z"
          }

          {200, %{events: [event], cursor: 1}}
        end

      %{method: "GET", path: "/networks/" <> rest} ->
        case String.split(rest, "/") do
          [_network, "nodes"] ->
            {200, %{nodes: nodes}}

          [_network, "nodes", id] ->
            case Enum.find(nodes, &(&1["node_id"] == id)) do
              nil -> {404, %{error: "not_found"}}
              node -> {200, node}
            end
        end

      call ->
        ControlStub.success(call)
    end)
  end

  test "a device registered while enrolling was held is removed, and its owner told", %{
    ada: ada,
    personal: personal,
    now: now
  } do
    inside = node_id_at(DateTime.add(now, -60))
    before = node_id_at(DateTime.add(now, -7_200))

    # The control API's own time wins over the one in the id.
    said = node_id_at(DateTime.add(now, -60))

    control(personal, [
      ControlStub.node(inside, ada.id, "fd06::1"),
      ControlStub.node(before, ada.id, "fd06::2", %{"name" => "desktop.ada"}),
      ControlStub.node(said, ada.id, "fd06::3", %{
        "name" => "phone.ada",
        "registered_at" => now |> DateTime.add(-7_200) |> DateTime.to_iso8601()
      })
    ])

    assert Events.poll(wait: 0) == :ok

    # Each new device's time was read from the node itself.
    calls = ControlStub.calls()

    for id <- [inside, before, said] do
      assert {"GET", "/networks/#{personal.id}/nodes/#{id}"} in calls
    end

    assert length(Repo.all(Device)) == 3

    assert [%Command{kind: :remove_device, body: %{"node_id" => ^inside}}] =
             Repo.all(from(c in Command, where: c.kind == :remove_device))

    mails =
      for _n <- 1..3 do
        assert_receive {:email, mail}
        mail
      end

    subjects = mails |> Enum.map(& &1.subject) |> Enum.sort()

    assert subjects == [
             "desktop.ada joined 6net",
             "laptop.ada was removed from 6net",
             "phone.ada joined 6net"
           ]

    removed = Enum.find(mails, &(&1.subject =~ "removed"))
    assert removed.text_body =~ "ended"

    ControlStub.answer_with(fn _call -> :ok end)
    assert Lanes.deliver(personal.id) == :done
    assert Repo.get!(Device, inside).removed_at
    refute Repo.get!(Device, before).removed_at
  end

  describe "a device that was on 6net before it came to this account" do
    # Its id says when it first joined anything, which was long before the
    # hold. What counts is when the account came to have it.
    test "is removed if it came while enrolling was held", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      given = node_id_at(DateTime.add(now, -86_400))
      long_hers = node_id_at(DateTime.add(now, -86_400))

      control(personal, [
        ControlStub.node(given, ada.id, "fd06::1", %{
          "registered_at" => now |> DateTime.add(-60) |> DateTime.to_iso8601()
        }),
        ControlStub.node(long_hers, ada.id, "fd06::2", %{
          "name" => "desktop.ada",
          "registered_at" => now |> DateTime.add(-86_400) |> DateTime.to_iso8601()
        })
      ])

      assert Events.poll(wait: 0) == :ok
      assert removed() == [given]
      assert_receive {:email, %{subject: "laptop.ada was removed from 6net"}}
      assert_receive {:email, %{subject: "desktop.ada joined 6net"}}
    end

    # The id is known here already: it was hers until she removed it, or it
    # was another account's. Either way it is new to her now.
    test "is new to her though its id is known, and is held to the same rule", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      bob = account!("bob@example.com")
      was_hers = device!(ada, name: "old.ada", removed_at: DateTime.add(now, -1_800))
      was_bobs = device!(bob, name: "laptop.bob")
      came = now |> DateTime.add(-60) |> DateTime.to_iso8601()

      control(personal, [
        ControlStub.node(was_hers.node_id, ada.id, "fd06::1", %{
          "name" => "again.ada",
          "registered_at" => came
        }),
        ControlStub.node(was_bobs.node_id, ada.id, "fd06::2", %{
          "name" => "taken.ada",
          "registered_at" => came
        })
      ])

      assert Events.poll(wait: 0) == :ok
      assert Enum.sort(removed()) == Enum.sort([was_hers.node_id, was_bobs.node_id])

      for name <- ~w(again.ada taken.ada) do
        subject = name <> " was removed from 6net"
        assert_receive {:email, %{subject: ^subject, to: [{_name, "ada@example.com"}]}}
      end

      for device <- [was_hers, was_bobs] do
        assert %Device{account_id: owner, removed_at: nil} = Repo.get!(Device, device.node_id)
        assert owner == ada.id
      end
    end

    test "with no hold it is hers from now, and she is told", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      ada
      |> Ecto.Changeset.change(enrolment_hold_from: nil, enrolment_hold_until: nil)
      |> Repo.update!()

      removed_at = DateTime.add(now, -1_800)
      was_hers = device!(ada, name: "old.ada", removed_at: removed_at)

      control(personal, [
        ControlStub.node(was_hers.node_id, ada.id, "fd06::1", %{
          "name" => "again.ada",
          "registered_at" => now |> DateTime.add(-60) |> DateTime.to_iso8601()
        })
      ])

      assert Events.poll(wait: 0) == :ok
      assert removed() == []
      assert_receive {:email, %{subject: "again.ada joined 6net"}}

      assert %Device{name: "again.ada", removed_at: nil, first_seen_at: seen} =
               Repo.get!(Device, was_hers.node_id)

      assert DateTime.compare(seen, removed_at) == :gt
    end

    # Our own removal marks the device while a list read a moment earlier may
    # still name it. That is the device going, not one coming.
    test "one she removed that is still listed, from before, stays removed", %{
      ada: ada,
      personal: personal,
      now: now
    } do
      removed_at = DateTime.add(now, -30)
      going = device!(ada, name: "going.ada", removed_at: removed_at)

      control(personal, [
        ControlStub.node(going.node_id, ada.id, "fd06::1", %{
          "name" => "going.ada",
          "registered_at" => now |> DateTime.add(-7_200) |> DateTime.to_iso8601()
        }),
        # And one the control API gives no time for.
        ControlStub.node(device!(ada, removed_at: removed_at).node_id, ada.id, "fd06::2")
      ])

      assert Events.poll(wait: 0) == :ok
      assert removed() == []
      refute_receive {:email, _mail}, 50
      assert Repo.get!(Device, going.node_id).removed_at == removed_at
    end
  end

  test "with no hold, a device registered at the same time stays", %{
    ada: ada,
    personal: personal,
    now: now
  } do
    ada
    |> Ecto.Changeset.change(enrolment_hold_from: nil, enrolment_hold_until: nil)
    |> Repo.update!()

    laptop = node_id_at(DateTime.add(now, -60))
    control(personal, [ControlStub.node(laptop, ada.id, "fd06::1")])

    assert Events.poll(wait: 0) == :ok
    refute {"GET", "/networks/#{personal.id}/nodes/#{laptop}"} in ControlStub.calls()
    refute Repo.exists?(from(c in Command, where: c.kind == :remove_device))
    assert_receive {:email, %{subject: "laptop.ada joined 6net"}}
  end

  test "a device whose node cannot be read waits for the next poll", %{
    ada: ada,
    personal: personal,
    now: now
  } do
    laptop = node_id_at(DateTime.add(now, -60))

    ControlStub.answer_with(fn
      %{method: "GET", path: "/events", query: query} ->
        if query =~ "&limit=1",
          do: {200, %{events: [State.get().anchor], cursor: State.get().cursor}},
          else:
            {200,
             %{
               events: [
                 %{
                   "position" => 1,
                   "network_id" => personal.id,
                   "resource" => "nodes",
                   "record_id" => UUIDv7.generate(),
                   "occurred_at" => "2026-12-17T10:00:00.000000Z"
                 }
               ],
               cursor: 1
             }}

      %{method: "GET", path: "/networks/" <> rest} ->
        if String.ends_with?(rest, "/nodes"),
          do: {200, %{nodes: [ControlStub.node(laptop, ada.id, "fd06::1")]}},
          else: :no_answer
    end)

    Events.poll(wait: 0)
    assert Repo.all(Device) == []
    assert State.get().cursor == 0
  end

  test "the hold's edges allow for the control API's clock, to the millisecond", %{
    ada: ada,
    personal: personal,
    now: now
  } do
    # The hold opened at .xxx456 here, and closes at .xxx999.
    from =
      now
      |> DateTime.add(-60)
      |> DateTime.truncate(:millisecond)
      |> DateTime.add(456, :microsecond)

    until =
      now
      |> DateTime.add(60)
      |> DateTime.truncate(:millisecond)
      |> DateTime.add(999, :microsecond)

    ada
    |> Ecto.Changeset.change(enrolment_hold_from: from, enrolment_hold_until: until)
    |> Repo.update!()

    same_ms = node_id_at(from)
    early = node_id_at(DateTime.add(from, -3))
    late = node_id_at(DateTime.add(until, 3))
    long_before = node_id_at(DateTime.add(from, -10))

    control(personal, [
      ControlStub.node(same_ms, ada.id, "fd06::1"),
      ControlStub.node(early, ada.id, "fd06::2"),
      ControlStub.node(late, ada.id, "fd06::3"),
      ControlStub.node(long_before, ada.id, "fd06::4")
    ])

    assert Events.poll(wait: 0) == :ok
    assert Enum.sort(removed()) == Enum.sort([same_ms, early, late])
  end

  test "a device that registered with a token's key before the token ended is removed", %{
    ada: ada,
    personal: personal,
    now: now
  } do
    ada =
      ada
      |> Ecto.Changeset.change(enrolment_hold_from: nil, enrolment_hold_until: nil)
      |> Repo.update!()

    # The key was asked for half a minute ago; a device joined with it twenty
    # seconds ago and has not bound the token, whose event is still on its
    # way when the token is ended.
    ControlStub.answer_with(fn _call -> :ok end)
    {_text, token} = cli_login!(ada)
    {:ok, _answer} = Enrolling.enrol(ada, token, "laptop", "the-key")
    [enrolment] = Repo.all(Enrolment)
    age(enrolment, [:started_at, :minted_at], 30)
    assert :ok = Tokens.revoke(ada, token.id)

    stolen = node_id_at(DateTime.add(now, -20))
    control(personal, [ControlStub.node(stolen, ada.id, "fd06::1")])

    assert Events.poll(wait: 0) == :ok
    assert removed() == [stolen]
  end
end
