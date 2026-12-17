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
  defp control_with(nodes) do
    ControlStub.answer_with(fn
      %{method: "GET", path: path} = call ->
        case String.split(path, "/", trim: true) do
          ["networks", _org, "nodes", id] ->
            case Enum.find(nodes, &(&1["node_id"] == id)) do
              nil -> {404, %{error: "not_found"}}
              node -> {200, node}
            end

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

    test "one with a device ends after 90 days unused", %{text: text, token: token} do
      assert live?(text)
      token |> Ecto.Changeset.change(node_id: UUIDv7.generate()) |> Repo.update!()
      age(token, [:inserted_at, :last_used_at], 89 * 86_400)
      assert Tokens.live?(token.id)
      age(token, [:last_used_at], 2 * 86_400)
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
      assert Repo.reload!(ada).enrolment_hold_until == nil
    end

    test "a token whose key was never minted ends without a hold", %{ada: ada, token: token} do
      assert :ok = Tokens.revoke(ada, token.id)
      assert Repo.reload!(ada).enrolment_hold_until == nil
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
      ada = Repo.reload!(ada)
      assert ada.enrolment_hold_from == started
      assert DateTime.compare(ada.enrolment_hold_until, Repo.reload!(enrolment).expires_at) == :eq
    end

    test "a hold already on is widened to the earliest key, never narrowed", %{
      ada: ada,
      token: token
    } do
      enrolled!(ada, token)
      [enrolment] = Repo.all(Enrolment)
      age(enrolment, [:started_at, :minted_at], 30)
      now = DateTime.utc_now()

      ada
      |> Ecto.Changeset.change(
        enrolment_hold_from: DateTime.add(now, -10),
        enrolment_hold_until: DateTime.add(now, 3_600)
      )
      |> Repo.update!()

      assert :ok = Tokens.revoke(ada, token.id)
      ada = Repo.reload!(ada)
      assert ada.enrolment_hold_from == Repo.reload!(enrolment).started_at
      assert DateTime.compare(ada.enrolment_hold_until, DateTime.add(now, 3_600)) == :eq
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
      assert DateTime.compare(Repo.reload!(ada).enrolment_hold_from, before) != :lt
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
      assert {:ok, at} = Devices.uuid_time(node)
      assert DateTime.compare(at, started) == :lt

      control_with([ControlStub.node(node, ada.id, "fd06::1")])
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

    test "a token that never enrolled cannot bind", %{ada: ada, token: token} do
      control_with([ControlStub.node(UUIDv7.generate(), ada.id, "fd06::1")])
      assert {:error, :not_enrolled} = Devices.bind(ada, token, UUIDv7.generate())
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
      device!(ada, node_id: node)

      assert {:ok, lane} = Devices.remove_own(ada, Repo.reload!(token))
      assert lane == personal.id
      refute live?(text)

      # Its key was minted moments ago and may still work: enrolling is held.
      assert Repo.reload!(ada).enrolment_hold_until

      ControlStub.answer_with(fn _call -> :ok end)
      assert Lanes.deliver(lane) == :done
      assert {"DELETE", "/networks/#{personal.id}/nodes/#{node}"} in ControlStub.calls()
      assert Repo.get!(Device, node).removed_at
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

      assert [%{node_id: node, removing: true}] = Devices.list(ada, last_seen: false)
      assert node == laptop.node_id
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

  test "the time a node registered is in its id, unless the control API says" do
    before = DateTime.utc_now() |> DateTime.truncate(:millisecond)
    id = UUIDv7.generate()
    assert {:ok, at} = Devices.registered_at(%{"node_id" => id})
    assert DateTime.compare(at, before) != :lt

    assert {:ok, ~U[2026-12-17 10:00:00Z]} =
             Devices.registered_at(%{"node_id" => id, "registered_at" => "2026-12-17T10:00:00Z"})

    assert :error = Devices.registered_at(%{"node_id" => Ecto.UUID.generate()})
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
