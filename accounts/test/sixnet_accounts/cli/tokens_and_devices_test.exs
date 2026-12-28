defmodule SixnetAccounts.Cli.TokensAndDevicesTest do
  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Cli.DeviceAuthorization
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Enrolling
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    ada = account!("ada@example.com")
    {text, token} = cli_login!(ada)
    %{ada: ada, text: text, token: token}
  end

  defp live?(text), do: match?({:ok, _token, _account}, Tokens.authenticate("Bearer " <> text))

  defp enrolled!(ada, token) do
    {:ok, _answer} =
      Enrolling.enrol(
        Repo.reload!(ada),
        Repo.reload!(token),
        "laptop",
        "k-#{System.unique_integer()}"
      )

    Repo.reload!(Orgs.personal(ada))
  end

  # The control API lists `nodes` in the personal network, and finds each.
  # `claimed` are the nodes it answers for by themselves (`GET /nodes/N`),
  # as `ControlStub.claimed/3` makes them, or whatever else is to be said for
  # one: `{node_id, answer}`.
  defp control_with(nodes, claimed \\ []) do
    ControlStub.answer_with(fn
      %{method: "GET", path: path} = call ->
        case String.split(path, "/", trim: true) do
          ["networks", _org, "nodes", id] ->
            case Enum.find(nodes, &(&1["node_id"] == id)) do
              nil -> {404, %{error: "not_found"}}
              node -> {200, node}
            end

          ["nodes", id] ->
            Enum.find_value(claimed, {404, %{error: "not_found"}}, fn
              %{"id" => ^id} = node -> {200, node}
              {^id, answer} -> answer
              _another -> nil
            end)

          ["networks", _org, "nodes"] ->
            {200, %{nodes: nodes}}

          _other ->
            ControlStub.success(call)
        end

      _call ->
        :ok
    end)
  end

  describe "how long a token lasts" do
    test "one never used ends ten minutes after its issue", %{text: text, token: token} do
      token = token |> Ecto.Changeset.change(last_used_at: nil) |> Repo.update!()
      age(token, [:inserted_at], 9 * 60)
      assert Tokens.live?(token.id)
      age(token, [:inserted_at], 2 * 60)
      refute live?(text)
    end

    test "one used but bound to no device ends an hour after its issue", %{
      text: text,
      token: token
    } do
      assert live?(text)
      age(token, [:inserted_at, :last_used_at], 61 * 60)
      refute live?(text)
    end

    test "one bound to a node its account has no device for ends after 90 days unused", %{
      text: text,
      token: token
    } do
      assert live?(text)
      token |> Ecto.Changeset.change(node_id: UUIDv7.generate()) |> Repo.update!()
      age(token, [:inserted_at, :last_used_at], 89 * 86_400)
      assert Tokens.live?(token.id)
      age(token, [:last_used_at], 2 * 86_400)
      refute live?(text)
    end

    test "one bound to a device its account has does not end by going unused", %{ada: ada} do
      laptop = device!(ada)
      {text, token} = cli_login!(ada, %{"node_id" => laptop.node_id})
      age(token, [:inserted_at, :last_used_at], 400 * 86_400)
      assert Tokens.live?(token.id)
      assert live?(text)

      # It is the device that keeps it: removed, the token has gone unused.
      age(token, [:last_used_at], 400 * 86_400)

      Repo.update_all(from(d in Device, where: d.node_id == ^laptop.node_id),
        set: [removed_at: DateTime.utc_now()]
      )

      refute Tokens.live?(token.id)
      refute live?(text)
    end

    test "one bound to a device whose sign-in lapsed 90 days ago ends as an unused one does", %{
      ada: ada
    } do
      laptop = device!(ada)
      {text, token} = cli_login!(ada, %{"node_id" => laptop.node_id})
      age(token, [:inserted_at, :last_used_at], 400 * 86_400)

      lapsed = fn seconds_ago ->
        Repo.update_all(from(d in Device, where: d.node_id == ^laptop.node_id),
          set: [sign_in_expires_at: DateTime.add(DateTime.utc_now(), -seconds_ago)]
        )
      end

      # A minute short of 90 days lapsed it is a token still, though refused.
      lapsed.(90 * 86_400 - 60)
      assert Tokens.live?(token.id)
      assert {:lapsed, _token, _account} = Tokens.authenticate("Bearer " <> text)

      # A minute past, it has ended.
      lapsed.(90 * 86_400 + 60)
      refute Tokens.live?(token.id)
      assert Tokens.authenticate("Bearer " <> text) == :error

      # One used within 90 days is not ended by that: it is not unused.
      age(token, [:last_used_at], -390 * 86_400)
      assert Tokens.live?(token.id)
    end

    test "one bound to no device ends an hour after its issue, whatever devices its account has",
         %{ada: ada, text: text, token: token} do
      device!(ada)
      assert live?(text)
      age(token, [:inserted_at, :last_used_at], 61 * 60)
      refute live?(text)
    end

    test "a token of an account that is not active does not work", %{ada: ada, text: text} do
      state!(ada, :closing)
      refute live?(text)
    end

    test "only the 6nc_ form is a token", %{text: text} do
      "6nc_" <> raw = text
      assert :error = Tokens.authenticate("Bearer " <> raw)
      assert :error = Tokens.authenticate(text)
      assert :error = Tokens.authenticate("Bearer 6nc_" <> String.duplicate("A", 43))
    end
  end

  describe "ending them" do
    test "deleting the account ends its tokens and denies its waiting logins, with no hold", %{
      ada: ada,
      text: text,
      token: token
    } do
      enrolled!(ada, token)
      waiting = start_login!()
      {:ok, claimed} = DeviceAuth.claim(ada, waiting.user_code)

      assert {:ok, _lanes} = Closing.close(ada.id, :deleted)

      refute live?(text)
      assert Repo.reload!(token).revoked_at
      assert %{state: :denied} = Repo.get!(DeviceAuthorization, claimed.id)
      assert holds(ada) == []
    end

    test "a token whose key was never minted ends without a hold", %{ada: ada, token: token} do
      assert :ok = Tokens.revoke(ada, token.id)
      assert holds(ada) == []
      assert {:error, :not_found} = Tokens.revoke(ada, token.id)
    end

    test "a token bound to no device holds from when its key was asked for", %{
      ada: ada,
      token: token
    } do
      enrolled!(ada, token)
      [enrolment] = Repo.all(Enrolment)
      # Its key was asked for half a minute ago, and still works.
      age(enrolment, [:started_at, :minted_at], 30)
      started = Repo.reload!(enrolment).started_at

      assert :ok = Tokens.revoke(ada, token.id)
      assert [%{held_from: ^started, held_until: until}] = holds(ada)
      assert DateTime.compare(until, Repo.reload!(enrolment).expires_at) == :eq
    end

    test "a hold already on stays as it is, and the new one is a window beside it", %{
      ada: ada,
      token: token
    } do
      enrolled!(ada, token)
      [enrolment] = Repo.all(Enrolment)
      age(enrolment, [:started_at, :minted_at], 30)
      now = DateTime.utc_now()

      {from, until} = {DateTime.add(now, -10), DateTime.add(now, 3_600)}
      hold!(ada, from, until)

      assert :ok = Tokens.revoke(ada, token.id)
      enrolment = Repo.reload!(enrolment)

      # The earliest first: the one that reaches back to when the key was
      # asked for, and then the one that was on, unchanged.
      assert [
               %{held_from: started, held_until: expires},
               %{held_from: ^from, held_until: ^until}
             ] = holds(ada)

      assert started == enrolment.started_at
      assert DateTime.compare(expires, enrolment.expires_at) == :eq

      # She may enrol when the last of them is over.
      assert DateTime.compare(
               Tokens.held_until(ada),
               DateTime.add(until, Tokens.settle_seconds())
             ) == :eq
    end

    test "a token bound to its device holds from when it ends", %{ada: ada, token: token} do
      enrolled!(ada, token)
      [enrolment] = Repo.all(Enrolment)
      node = UUIDv7.generate()
      control_with([ControlStub.node(node, ada.id, "fd06::1")])
      assert {:ok, :bound} = Devices.bind(ada, Repo.reload!(token), node)
      age(enrolment, [:started_at, :minted_at], 30)
      before = DateTime.utc_now()

      assert :ok = Tokens.revoke(ada, token.id)
      assert [%{held_from: from}] = holds(ada)
      assert DateTime.compare(from, before) != :lt
    end

    test "nobody ends another account's token", %{token: token} do
      assert {:error, :not_found} = Tokens.revoke(account!(), token.id)
      assert Repo.reload!(token).revoked_at == nil
    end
  end

  describe "binding a token to its device" do
    test "the device it enrolled, registered after the enrolment began", %{ada: ada, token: token} do
      personal = enrolled!(ada, token)
      node = UUIDv7.generate()
      control_with([ControlStub.node(node, ada.id, "fd06::1")])

      assert {:ok, :bound} = Devices.bind(ada, Repo.reload!(token), node)
      assert Repo.reload!(token).node_id == node
      assert {"GET", "/networks/#{personal.id}/nodes/#{node}"} in ControlStub.calls()

      # Again is fine; another device is not.
      assert {:ok, :already_bound} = Devices.bind(ada, Repo.reload!(token), node)
      assert {:error, :already_joined} = Devices.bind(ada, Repo.reload!(token), UUIDv7.generate())
    end

    test "not before it enrolled, not somebody else's, and not one the control API has not got",
         %{
           ada: ada,
           token: token
         } do
      # Beyond the five seconds allowed for the two clocks.
      early = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -6))
      enrolled!(ada, token)
      bobs = UUIDv7.generate()
      missing = UUIDv7.generate()

      control_with([
        ControlStub.node(early, ada.id, "fd06::1"),
        ControlStub.node(bobs, UUIDv7.generate(), "fd06::2")
      ])

      assert {:error, :too_early} = Devices.bind(ada, token, early)
      assert {:error, :not_found} = Devices.bind(ada, token, bobs)
      assert {:error, :not_found} = Devices.bind(ada, token, missing)
      assert {:error, :invalid_node} = Devices.bind(ada, token, "laptop")
      assert Repo.reload!(token).node_id == nil
    end

    test "a node registered in the millisecond its enrolment began, by the control API's clock",
         %{ada: ada, token: token} do
      enrolled!(ada, token)
      [enrolment] = Repo.all(Enrolment)

      # Begun at .818456 here; the control API's id says .818 for the same
      # moment.
      started =
        DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.add(456, :microsecond)

      Repo.update_all(from(e in Enrolment, where: e.id == ^enrolment.id),
        set: [started_at: started]
      )

      node = ControlStub.node_id_at(started)
      listed = ControlStub.node(node, ada.id, "fd06::1")
      assert {:ok, at} = Devices.registered_at(listed)
      assert DateTime.compare(at, started) == :lt

      control_with([listed])
      assert {:ok, :bound} = Devices.bind(ada, Repo.reload!(token), node)
    end

    test "a node the control API's clock puts a few seconds early still binds", %{
      ada: ada,
      token: token
    } do
      enrolled!(ada, token)
      node = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -3))
      control_with([ControlStub.node(node, ada.id, "fd06::1")])
      assert {:ok, :bound} = Devices.bind(ada, Repo.reload!(token), node)
    end

    # The time in a node's id is when it first joined anything, which says
    # nothing of when this account came to have it.
    test "a node the control API gives no time for is not bound", %{ada: ada, token: token} do
      enrolled!(ada, token)

      for said <- [%{"registered_at" => nil}, %{"registered_at" => "yesterday"}] do
        node = UUIDv7.generate()
        control_with([ControlStub.node(node, ada.id, "fd06::1", said)])
        assert {:error, :unknown} = Devices.bind(ada, Repo.reload!(token), node)
      end

      # Nor one whose answer leaves the field out, as an older control API's does.
      node = UUIDv7.generate()
      listed = node |> ControlStub.node(ada.id, "fd06::1") |> Map.delete("registered_at")
      control_with([listed])
      assert {:error, :unknown} = Devices.bind(ada, Repo.reload!(token), node)
      assert Repo.reload!(token).node_id == nil
    end

    # A machine that was on 6net already is the account's when its attach is
    # accepted, and in the personal network only when the job that gives it
    # an address there has run.
    test "a node the account has, that its network does not list yet, is to be asked for again",
         %{ada: ada, token: token} do
      personal = enrolled!(ada, token)
      node = UUIDv7.generate()
      control_with([], [ControlStub.claimed(node, ada.id)])
      _enrolling = ControlStub.calls()

      assert {:error, :not_listed_yet} = Devices.bind(ada, Repo.reload!(token), node)
      assert Repo.reload!(token).node_id == nil

      # The network first, and the node by itself only when it is not there.
      assert ControlStub.calls() == [
               {"GET", "/networks/#{personal.id}/nodes/#{node}"},
               {"GET", "/nodes/#{node}"}
             ]

      # Whatever networks the control API says it is in by then: the next ask
      # reads the personal one again.
      control_with([], [ControlStub.claimed(node, ada.id, %{"network_ids" => [personal.id]})])
      assert {:error, :not_listed_yet} = Devices.bind(ada, Repo.reload!(token), node)

      control_with([ControlStub.node(node, ada.id, "fd06::1")], [
        ControlStub.claimed(node, ada.id)
      ])

      _asked = ControlStub.calls()
      assert {:ok, :bound} = Devices.bind(ada, Repo.reload!(token), node)
      assert Repo.reload!(token).node_id == node
      assert ControlStub.calls() == [{"GET", "/networks/#{personal.id}/nodes/#{node}"}]
    end

    test "nothing is waited for but the account's own claim, live and in force", %{
      ada: ada,
      token: token
    } do
      personal = enrolled!(ada, token)
      bob = account!("bob@example.com")

      refusals = %{
        "another account's" => %{"owner" => %{"kind" => "user", "id" => bob.id, "name" => "bob"}},
        "a machine's, of the same id" => %{"owner" => %{"kind" => "machine", "id" => ada.id}},
        "nobody's" => %{"owner" => %{"kind" => "user", "id" => nil}},
        "one the account let go of" => %{"status" => "revoked"},
        "one that is not live" => %{"status" => "pending"},
        "one whose claim lapsed" => %{"claim_lapsed" => true},
        "one whose networks are closed" => %{"control_closed" => true},
        "one in the network already, and another account's" => %{
          "owner" => %{"kind" => "user", "id" => bob.id},
          "network_ids" => [personal.id]
        }
      }

      for {which, fields} <- refusals do
        node = UUIDv7.generate()
        control_with([], [ControlStub.claimed(node, ada.id, fields)])
        _before = ControlStub.calls()

        assert {:error, :not_found} == Devices.bind(ada, Repo.reload!(token), node), which

        # Asked exactly what a node nobody has is asked.
        assert ControlStub.calls() == [
                 {"GET", "/networks/#{personal.id}/nodes/#{node}"},
                 {"GET", "/nodes/#{node}"}
               ]
      end

      # An answer that leaves out what is gone by, as an older control API's
      # might, is not the one that waits.
      for field <- ~w(status owner claim_lapsed control_closed) do
        node = UUIDv7.generate()
        control_with([], [node |> ControlStub.claimed(ada.id) |> Map.delete(field)])
        assert {:error, :not_found} == Devices.bind(ada, Repo.reload!(token), node), field
      end

      # Bob's own token is told to ask again for the node that ada's is refused.
      node = UUIDv7.generate()
      control_with([], [ControlStub.claimed(node, bob.id)])
      {_text, bobs} = cli_login!(bob)
      enrolled!(bob, bobs)
      control_with([], [ControlStub.claimed(node, bob.id)])
      assert {:error, :not_found} = Devices.bind(ada, Repo.reload!(token), node)
      assert {:error, :not_listed_yet} = Devices.bind(bob, Repo.reload!(bobs), node)
      assert Repo.reload!(token).node_id == nil
    end

    test "a node the control API does not answer for by itself is not a refusal", %{
      ada: ada,
      token: token
    } do
      enrolled!(ada, token)

      answers = [
        :no_answer,
        {500, %{error: "internal"}},
        {:text, 502, "<html>bad gateway</html>"},
        {404, %{error: "no_such_route"}},
        # About another node than the one asked for.
        {200, ControlStub.claimed(UUIDv7.generate(), ada.id)},
        {200, %{}}
      ]

      for answer <- answers do
        node = UUIDv7.generate()
        control_with([], [{node, answer}])
        assert {:error, :unknown} == Devices.bind(ada, Repo.reload!(token), node), inspect(answer)
      end

      assert Repo.reload!(token).node_id == nil
    end

    test "a token that never enrolled cannot bind", %{ada: ada, token: token} do
      control_with([ControlStub.node(UUIDv7.generate(), ada.id, "fd06::1")])
      assert {:error, :not_enrolled} = Devices.bind(ada, token, UUIDv7.generate())

      # Nor is it told to ask again for a node the account has: nothing is
      # asked of the control API for a token that was given no key.
      node = UUIDv7.generate()
      control_with([], [ControlStub.claimed(node, ada.id)])
      _before = ControlStub.calls()
      assert {:error, :not_enrolled} = Devices.bind(ada, token, node)
      assert ControlStub.calls() == []
    end

    test "a device bound to another live token stays with it", %{ada: ada, token: token} do
      enrolled!(ada, token)
      {_text, other} = cli_login!(ada)
      enrolled!(ada, other)
      node = UUIDv7.generate()
      control_with([ControlStub.node(node, ada.id, "fd06::1")])

      assert {:ok, :bound} = Devices.bind(ada, Repo.reload!(other), node)
      assert {:error, :bound_elsewhere} = Devices.bind(ada, Repo.reload!(token), node)
    end

    test "the control API not answering is not a refusal", %{ada: ada, token: token} do
      enrolled!(ada, token)

      ControlStub.answer_with(fn
        %{method: "GET"} -> :no_answer
        _call -> :ok
      end)

      assert {:error, :unknown} = Devices.bind(ada, token, UUIDv7.generate())
    end
  end

  describe "removing a device" do
    test "from the device: it is revoked in every network and the token ends", %{
      ada: ada,
      text: text,
      token: token
    } do
      personal = enrolled!(ada, token)
      node = UUIDv7.generate()
      control_with([ControlStub.node(node, ada.id, "fd06::1")])
      {:ok, :bound} = Devices.bind(ada, Repo.reload!(token), node)
      claim = ControlStub.claim_of(node)
      device!(ada, node_id: node, enrollment_id: claim)

      assert {:ok, lane} = Devices.remove_own(ada, Repo.reload!(token))
      assert lane == personal.id
      refute live?(text)

      # Its key was minted moments ago and may still work: enrolling is held.
      assert [_hold] = holds(ada)

      ControlStub.answer_with(fn _call -> :ok end)
      ControlStub.full_calls()
      assert Lanes.deliver(lane) == :done
      # By the enrolment that made the claim, and by nothing that names the node.
      assert ControlStub.calls() == [{"DELETE", "/enrollments/#{claim}"}]
      assert Repo.get!(Device, node).removed_at
    end

    # A machine is one node whoever has it. The token still names the node it
    # was bound to, and the node is somebody else's now.
    test "from a device that has since become another account's: theirs is left alone", %{
      ada: ada,
      text: text,
      token: token
    } do
      personal = enrolled!(ada, token)
      bob = account!("bob@example.com")
      node = UUIDv7.generate()
      token |> Ecto.Changeset.change(node_id: node) |> Repo.update!()
      device!(bob, node_id: node, name: "laptop.bob")

      assert {:ok, lane} = Devices.remove_own(ada, Repo.reload!(token))
      assert lane == personal.id
      refute live?(text)

      # The removal is of what Ada had, and names nothing of Bob's.
      assert [%Command{account_id: owner, body: body}] =
               Repo.all(from(c in Command, where: c.kind == :remove_device))

      assert owner == ada.id
      assert body == %{"node_id" => node}

      # Ada's personal network has no such node, so nothing is taken away.
      control_with([])
      ControlStub.full_calls()
      assert Lanes.deliver(lane) == :done
      assert ControlStub.calls() == [{"GET", "/networks/#{personal.id}/nodes/#{node}"}]

      assert %Device{account_id: still, removed_at: nil} = Repo.get!(Device, node)
      assert still == bob.id
    end

    test "from the web: only one's own, and the token bound to it ends", %{
      ada: ada,
      text: text,
      token: token
    } do
      personal = enrolled!(ada, token)
      laptop = device!(ada)
      token |> Ecto.Changeset.change(node_id: laptop.node_id) |> Repo.update!()

      assert {:error, :not_found} = Devices.remove(account!(), laptop.node_id)
      assert {:error, :not_found} = Devices.remove(ada, "nope")
      assert {:ok, lane} = Devices.remove(ada, laptop.node_id)
      assert lane == personal.id
      refute live?(text)

      # Asking twice writes one removal.
      assert {:ok, _lane} = Devices.remove(ada, laptop.node_id)

      assert [%Command{kind: :remove_device}] =
               Repo.all(from(c in Command, where: c.kind == :remove_device))

      assert [%{node_id: node, removing: true}] = Devices.list(ada, live: false)
      assert node == laptop.node_id
    end

    # A removal of an earlier claim on the same node is not a removal of the
    # claim the account has now, whatever the node's id.
    test "an unfinished removal of an earlier claim does not show the device as going", %{
      ada: ada,
      token: token
    } do
      personal = enrolled!(ada, token)
      earlier = Ecto.UUID.generate()
      now = Ecto.UUID.generate()
      laptop = device!(ada, enrollment_id: now)

      command!(fn ->
        Commands.remove_device(personal, %{laptop | enrollment_id: earlier}, nil)
      end)

      refute Commands.removing_device?(personal, laptop)
      assert [%{removing: false}] = Devices.list(ada, live: false)

      # One that names this claim, or names none, is.
      command!(fn -> Commands.remove_device(personal, laptop, nil) end)
      assert [%{removing: true}] = Devices.list(ada, live: false)

      Repo.delete_all(from(c in Command, where: c.kind == :remove_device))
      command!(fn -> Commands.remove_device(personal, %{laptop | enrollment_id: nil}, nil) end)
      assert Commands.removing_device?(personal, laptop)
      assert [%{removing: true}] = Devices.list(ada, live: false)
    end

    test "a token with no device is only ended", %{ada: ada, text: text, token: token} do
      assert {:ok, nil} = Devices.remove_own(ada, token)
      refute live?(text)
      refute Repo.exists?(from(c in Command, where: c.kind == :remove_device))
    end
  end

  test "the device list has an address for each organisation, and when the control API last saw each",
       %{ada: ada, token: token} do
    personal = enrolled!(ada, token)
    laptop = device!(ada, name: "laptop.ada")
    phone = device!(ada, name: "phone.ada")
    now = DateTime.utc_now()

    Repo.insert_all(DeviceAddress, [
      %{
        node_id: laptop.node_id,
        org_id: personal.id,
        address: "fd06::1",
        inserted_at: now,
        updated_at: now
      }
    ])

    seen = "2026-12-17T10:00:00Z"

    control_with([
      ControlStub.node(laptop.node_id, ada.id, "fd06::1", %{
        "presence" => %{"last_seen_at" => seen}
      }),
      ControlStub.node(phone.node_id, ada.id, "fd06::2")
    ])

    assert [first, second] = Devices.list(ada)
    assert %{name: "laptop.ada", last_seen_at: ^seen, removing: false} = first
    assert [%{org_id: org_id, address: "fd06::1"}] = first.addresses
    assert org_id == personal.id
    assert %{name: "phone.ada", last_seen_at: nil, addresses: []} = second

    # Not answering leaves it out.
    ControlStub.answer_with(fn _call -> :no_answer end)
    assert [%{last_seen_at: nil}, %{last_seen_at: nil}] = Devices.list(ada)
  end

  # An address is a fact about an organisation. A row left from when the node
  # was in one the account is not in, or no longer in, is not the account's to
  # read.
  test "the device list has no address in an organisation the account is not a member of", %{
    ada: ada,
    token: token
  } do
    personal = enrolled!(ada, token)
    laptop = device!(ada, name: "laptop.ada")
    bob = account!("bob@example.com")
    bobs = Orgs.personal(bob)
    now = DateTime.utc_now()

    left =
      Repo.insert!(%SixnetAccounts.Orgs.Org{
        name: "Acme",
        slug: "acme-#{System.unique_integer([:positive])}",
        network_requested_at: now,
        prefix: "fd06:6e7:0:9::/80"
      })

    membership!(left, ada, ended_at: now)

    Repo.insert_all(
      DeviceAddress,
      for {org, address} <- [{personal, "fd06::1"}, {bobs, "fd06::b0b"}, {left, "fd06::1ef7"}] do
        %{
          node_id: laptop.node_id,
          org_id: org.id,
          address: address,
          inserted_at: now,
          updated_at: now
        }
      end
    )

    assert [%{addresses: [%{org_id: org_id, address: "fd06::1"}]}] =
             Devices.list(ada, live: false)

    assert org_id == personal.id
  end

  test "when an account came to have a node is what the control API says, and nothing else" do
    id = UUIDv7.generate()

    assert {:ok, ~U[2026-12-17 10:00:00.000000Z]} =
             Devices.registered_at(%{"node_id" => id, "registered_at" => "2026-12-17T10:00:00Z"})

    # Never the time in the id, which is when the node first joined anything.
    for said <- [%{}, %{"registered_at" => nil}, %{"registered_at" => "soon"}] do
      assert :error = Devices.registered_at(Map.put(said, "node_id", id))
    end

    claim = Ecto.UUID.generate()

    assert %{enrollment_id: ^claim, registered_at: ~U[2026-12-17 10:00:00.123000Z]} =
             Devices.claim(%{
               "enrollment_id" => claim,
               "registered_at" => "2026-12-17T10:00:00.123Z"
             })

    assert %{enrollment_id: nil, registered_at: nil} =
             Devices.claim(%{"node_id" => id, "enrollment_id" => "not one"})
  end

  test "a node's time and ours are compared to the millisecond, five seconds either way" do
    started = ~U[2026-12-17 10:00:00.818456Z]
    same_ms = ~U[2026-12-17 10:00:00.818Z]

    assert Devices.registered_since?(same_ms, started)
    assert Devices.registered_since?(~U[2026-12-17 09:59:55.818Z], started)
    refute Devices.registered_since?(~U[2026-12-17 09:59:55.817Z], started)

    until = ~U[2026-12-17 10:10:00.000999Z]
    assert Devices.registered_within?(same_ms, started, until)
    assert Devices.registered_within?(~U[2026-12-17 09:59:57.000Z], started, until)
    assert Devices.registered_within?(~U[2026-12-17 10:10:05.000Z], started, until)
    refute Devices.registered_within?(~U[2026-12-17 10:10:05.001Z], started, until)
    refute Devices.registered_within?(~U[2026-12-17 09:59:55.000Z], started, until)
  end
end
