defmodule SixnetAccounts.Cli.EnrollingTest do
  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Enrolling
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invites

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    ada = account!("ada@example.com")
    {_text, token} = cli_login!(ada)
    %{ada: ada, token: token}
  end

  defp enrol(ada, token, key \\ "attempt-1", label \\ "laptop") do
    Enrolling.enrol(Repo.reload!(ada), Repo.reload!(token), label, key)
  end

  defp enrolment_calls do
    for %{method: "POST", path: path} = call <- ControlStub.full_calls(),
        String.ends_with?(path, "/enrollments"),
        do: call
  end

  # Bob's organisation, with Ada in it, all delivered.
  defp shared_with(ada, name) do
    bob = account!()
    {:ok, org} = Orgs.create(bob, name)
    {:ok, _invite, token} = Invites.create(bob, org.id, nil)
    {:ok, :joined, _org} = Invites.accept(ada, token, unique_caller())
    assert Lanes.deliver(org.id) == :done
    {bob, Repo.reload!(org)}
  end

  test "the first device asks for the personal network, and is given the control API's material as it came",
       %{ada: ada, token: token} do
    assert {:ok, answer} = enrol(ada, token)

    personal = Repo.reload!(Orgs.personal(ada))
    assert personal.prefix

    # The network, the person and the membership, then the enrolment.
    calls = ControlStub.full_calls()

    assert Enum.map(calls, &{&1.method, &1.path}) == [
             {"PUT", "/networks/#{personal.id}"},
             {"PUT", "/people/#{ada.id}"},
             {"PUT", "/networks/#{personal.id}/members/#{ada.id}"},
             {"POST", "/networks/#{personal.id}/members/#{ada.id}/enrollments"}
           ]

    mint = List.last(calls)
    assert mint.key == "enrol:#{token.id}:1"
    # The device's sign-in lapses 180 days after it joins.
    assert mint.body == %{"label" => "laptop", "claim_expires_in" => 180 * 86_400}
    assert mint.actor.kind == "user" and mint.actor.id == ada.id

    # Version 1, the eight fields and nothing else, and the networks.
    assert %{"version" => 1, "enrollment" => enrollment, "networks" => networks} = answer
    assert map_size(answer) == 3
    assert Enum.sort(Map.keys(enrollment)) == Enum.sort(Enrolling.fields())
    refute Map.has_key?(enrollment, "replaced")

    assert networks == [
             %{
               "id" => personal.id,
               "slug" => personal.slug,
               "name" => personal.name,
               "prefix" => personal.prefix,
               "pending" => false
             }
           ]

    assert [
             %Enrolment{
               attempt: 1,
               label: "laptop",
               minted_at: %DateTime{},
               expires_at: %DateTime{}
             }
           ] =
             Repo.all(Enrolment)
  end

  test "nothing of the join material is stored", %{ada: ada, token: token} do
    {:ok, %{"enrollment" => material}} = enrol(ada, token)

    %{rows: tables} =
      Repo.query!("SELECT tablename FROM pg_tables WHERE schemaname = 'public'")

    for [table] <- tables do
      %{rows: rows} = Repo.query!(~s(SELECT t::text FROM "#{table}" AS t))
      text = Enum.map_join(rows, "\n", &hd/1)

      for secret <- [material["preauth_key"], material["nonce"]] do
        refute text =~ secret, "#{table} holds join material"
      end
    end
  end

  test "the same idempotency key is the same try, and gets the same material", %{
    ada: ada,
    token: token
  } do
    {:ok, first} = enrol(ada, token, "attempt-1")
    {:ok, again} = enrol(ada, token, "attempt-1")
    {:ok, _other} = enrol(ada, token, "attempt-2")

    assert [one, two, three] = Enum.map(enrolment_calls(), & &1.key)
    assert one == two and one == "enrol:#{token.id}:1"
    assert three == "enrol:#{token.id}:2"
    assert first["enrollment"]["preauth_key"] == again["enrollment"]["preauth_key"]
    assert Repo.aggregate(Enrolment, :count) == 2
  end

  test "a lost answer is asked again once with the same key, and then it says retry", %{
    ada: ada,
    token: token
  } do
    {:ok, lost} = Agent.start_link(fn -> 1 end)

    ControlStub.answer_with(fn
      %{method: "POST"} = _call ->
        if Agent.get_and_update(lost, &{&1, &1 - 1}) > 0, do: :no_answer, else: :ok

      _call ->
        :ok
    end)

    assert {:ok, _answer} = enrol(ada, token)
    assert [first, second] = enrolment_calls()
    assert first.key == second.key

    ControlStub.answer_with(fn
      %{method: "POST"} -> :no_answer
      _call -> :ok
    end)

    assert {:error, :retry} = enrol(ada, token, "attempt-2")
    assert [a, b] = enrolment_calls()
    assert a.key == b.key and a.key == "enrol:#{token.id}:2"
  end

  test "a removal that is not in force yet stops it, and nothing is minted", %{
    ada: ada,
    token: token
  } do
    {bob, acme} = shared_with(ada, "Acme")
    {:ok, _org} = Orgs.remove_member(bob, acme.id, ada.id)

    ControlStub.answer_with(fn
      %{method: "DELETE"} -> {503, %{error: "unavailable"}}
      _call -> :ok
    end)

    assert {:error, :not_ready} = enrol(ada, token)
    assert enrolment_calls() == []

    # Once it is in force, the enrolment goes ahead, and Acme is not listed.
    ControlStub.answer_with(fn _call -> :ok end)
    Repo.update_all(Command, set: [next_attempt_at: nil])
    assert {:ok, %{"networks" => networks}} = enrol(ada, token, "attempt-2")
    refute acme.id in Enum.map(networks, & &1["id"])
  end

  test "a closure of an organisation she was in stops it too", %{ada: ada, token: token} do
    {bob, beta} = shared_with(ada, "Beta")
    {:ok, _org} = Orgs.leave(ada, beta.id)
    assert Lanes.deliver(beta.id) == :done
    {:ok, _org} = Orgs.close(bob, beta.id)

    ControlStub.answer_with(fn
      %{method: "PUT", path: "/networks/" <> rest} = call ->
        if String.ends_with?(rest, "/closure"),
          do: {503, %{error: "unavailable"}},
          else: ControlStub.success(call)

      _call ->
        :ok
    end)

    assert {:error, :not_ready} = enrol(ada, token)
    assert enrolment_calls() == []
  end

  test "the personal network must be in force", %{ada: ada, token: token} do
    ControlStub.answer_with(fn
      %{method: "PUT", path: "/networks/" <> _id} = call ->
        if call.path =~ "/members/",
          do: ControlStub.success(call),
          else: {503, %{error: "unavailable"}}

      _call ->
        :ok
    end)

    assert {:error, :not_ready} = enrol(ada, token)
    assert enrolment_calls() == []
  end

  test "an addition elsewhere still on its way is marked pending, and the enrolment goes on", %{
    ada: ada,
    token: token
  } do
    bob = account!()
    {:ok, acme} = Orgs.create(bob, "Acme")
    assert Lanes.deliver(acme.id) == :done
    {:ok, _invite, invite} = Invites.create(bob, acme.id, nil)
    {:ok, :joined, _org} = Invites.accept(ada, invite, unique_caller())

    ControlStub.answer_with(fn
      %{method: "PUT", path: path} = call ->
        if path == "/networks/#{acme.id}/members/#{ada.id}",
          do: {503, %{error: "unavailable"}},
          else: ControlStub.success(call)

      _call ->
        :ok
    end)

    assert {:ok, %{"networks" => networks}} = enrol(ada, token)
    assert %{"pending" => true} = Enum.find(networks, &(&1["id"] == acme.id))
    assert %{"pending" => false} = Enum.find(networks, &(&1["id"] == Orgs.personal(ada).id))
  end

  test "a token that has a device is already joined", %{ada: ada, token: token} do
    token |> Ecto.Changeset.change(node_id: UUIDv7.generate()) |> Repo.update!()
    assert {:error, :already_joined} = enrol(ada, token)
  end

  test "an account whose enrolling is held cannot enrol until the hold is over", %{
    ada: ada,
    token: token
  } do
    until = DateTime.add(DateTime.utc_now(), 300)

    ada
    |> Ecto.Changeset.change(enrolment_hold_from: DateTime.utc_now(), enrolment_hold_until: until)
    |> Repo.update!()

    padded = DateTime.add(until, 2 * Devices.skew_seconds() + 1)
    assert {:error, {:held, ^padded}} = enrol(ada, token)
    assert Repo.all(Enrolment) == []
  end

  # The events consumer removes a device that registered up to the clock
  # skew after the hold, by a control API clock that may be as far behind
  # this one. A client that waits as told must clear both.
  test "the hold is said to end only once a device joining then cannot be taken for one in it",
       %{ada: ada, token: token} do
    skew = Devices.skew_seconds()
    from = DateTime.add(DateTime.utc_now(), -600)

    hold = fn until ->
      ada
      |> Ecto.Changeset.change(enrolment_hold_from: from, enrolment_hold_until: until)
      |> Repo.update!()
    end

    # Over by our clock, but a device registering now could still be removed.
    until = DateTime.add(DateTime.utc_now(), -(skew + 1))
    held = hold.(until)
    assert {:error, {:held, told}} = enrol(held, token)

    # What the client is told to wait for: a device that registers then, by a
    # control API clock up to the skew behind ours, is outside the window.
    registered = DateTime.add(told, -skew)
    refute Devices.registered_within?(registered, from, until)
    # A second sooner could be inside it.
    assert Devices.registered_within?(DateTime.add(registered, -2), from, until)

    # Past the padding, it may enrol.
    over = hold.(DateTime.add(DateTime.utc_now(), -(2 * skew + 2)))
    assert Tokens.held_until(over) == nil
  end

  test "a token or account that ended while minting drops the material", %{ada: ada, token: token} do
    ControlStub.answer_with(fn
      %{method: "POST"} = call ->
        Repo.update_all(from(t in CliToken, where: t.id == ^token.id),
          set: [revoked_at: DateTime.utc_now()]
        )

        ControlStub.success(call)

      _call ->
        :ok
    end)

    assert {:error, :token_ended} = enrol(ada, token)
  end

  test "ending the token after the material was given holds enrolling until it expires", %{
    ada: ada,
    token: token
  } do
    {:ok, %{"enrollment" => %{"expires_at" => expires_at}}} = enrol(ada, token)
    assert :ok = Tokens.revoke(ada, token.id)

    ada = Repo.reload!(ada)
    {:ok, expires_at, _offset} = DateTime.from_iso8601(expires_at)
    assert DateTime.compare(ada.enrolment_hold_until, expires_at) == :eq
    assert ada.enrolment_hold_from

    {_text, again} = cli_login!(ada)
    assert {:error, {:held, _until}} = enrol(ada, again)
  end

  test "nothing is sent while paused, and no_gateway raises an alarm", %{ada: ada, token: token} do
    capture_log(fn -> State.pause("a test") end)
    assert {:error, :not_ready} = enrol(ada, token)
    assert ControlStub.calls() == []

    Repo.update_all(State, set: [paused_at: nil, paused_reason: nil])

    ControlStub.answer_with(fn
      %{method: "POST"} -> {409, %{error: "no_gateway"}}
      _call -> :ok
    end)

    log = capture_log(fn -> assert {:error, :not_ready} = enrol(ada, token) end)
    assert log =~ "ALARM no_gateway"
  end

  test "keys, labels and limits", %{ada: ada, token: token} do
    assert {:error, :invalid_idempotency_key} = enrol(ada, token, nil)
    assert {:error, :invalid_idempotency_key} = enrol(ada, token, "has space")
    assert {:error, :invalid_label} = enrol(ada, token, "k", "")

    for _n <- 1..Enrolling.device_limit(), do: device!(ada)
    assert {:error, :too_many_devices} = enrol(ada, token)
  end

  test "an account may begin 20 enrolments in a day", %{ada: ada, token: token} do
    for n <- 1..Enrolling.daily_limit(), do: assert({:ok, _answer} = enrol(ada, token, "k#{n}"))
    assert {:error, :too_many_enrolments} = enrol(ada, token, "one-more")
    # A repeat of a try already counted is not counted again.
    assert {:ok, _answer} = enrol(ada, token, "k1")
  end
end
