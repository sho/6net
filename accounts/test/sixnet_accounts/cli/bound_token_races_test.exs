defmodule SixnetAccounts.Cli.BoundTokenRacesTest do
  @moduledoc """
  A CLI token bound to a node that is another account's now, when two things
  that end such tokens really happen at once, on separate connections.
  """

  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Cli.DeviceAuthorization
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Enrolling
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control.Events
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs.Device

  @moduletag :unboxed

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    %{ada: account!("ada@example.com"), bob: account!("bob@example.com")}
  end

  # A token of the account's, bound to the node, with a key out: ending it
  # holds its account's enrolling, which takes that account's row.
  defp bound_with_key!(account, node_id) do
    {_text, token} = cli_login!(account)
    now = DateTime.utc_now()

    Repo.update_all(from(t in CliToken, where: t.id == ^token.id),
      set: [node_id: node_id, last_used_at: now]
    )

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

    token
  end

  # What the task answered, or the PostgreSQL error it was stopped with.
  defp caught(fun) do
    fun.()
  rescue
    error in Postgrex.Error -> {:stopped, error.postgres[:code]}
  end

  # Each has a device the other's token is still bound to, and removes it.
  # Removing a device used to end every token bound to it, and ending one
  # that has a key out takes its account's row: the other remover's own, so
  # each waited for the other. It ends the remover's own tokens now, and
  # takes no row of anybody else's.
  test "two people who each remove a device the other's token is bound to both finish", %{
    ada: ada,
    bob: bob
  } do
    hers = device!(ada, enrollment_id: Ecto.UUID.generate())
    his = device!(bob, enrollment_id: Ecto.UUID.generate())
    on_hers = bound_with_key!(bob, hers.node_id)
    on_his = bound_with_key!(ada, his.node_id)
    test = self()

    # Both tokens' rows are held here until each remover has taken what it
    # takes before them, so that neither is done before the other begins.
    holder =
      Task.async(fn ->
        Repo.transact(fn ->
          Repo.all(
            from(t in CliToken, where: t.id in ^[on_hers.id, on_his.id], lock: "FOR UPDATE")
          )

          send(test, :tokens_held)
          receive do: (:go -> {:ok, :released})
        end)
      end)

    assert_receive :tokens_held, 5_000

    removals = [
      Task.async(fn -> caught(fn -> Devices.remove(ada, hers.node_id) end) end),
      Task.async(fn -> caught(fn -> Devices.remove(bob, his.node_id) end) end)
    ]

    # Each comes to the tokens bound to its device. It wants only its own
    # now, of which there is none, so it is done without waiting for the
    # rows held here. When it wanted them all, both waited here.
    done = fn -> Enum.all?(removals, &(not Process.alive?(&1.pid))) end

    assert Enum.any?(1..200, fn _try ->
             done.() or waiting_here() == 2 or (Process.sleep(25) && false)
           end)

    send(holder.pid, :go)
    assert Task.await(holder, 10_000) == {:ok, :released}
    assert [{:ok, _her_lane}, {:ok, _his_lane}] = Task.await_many(removals, 30_000)

    # Neither ended the other's token, or held the other's enrolling.
    assert Tokens.live?(on_hers.id)
    assert Tokens.live?(on_his.id)
    assert holds(ada) == []
    assert holds(bob) == []
  end

  # The same two people, each signing in from a device of their own that
  # the other's token is still bound to. A login from a device ends the
  # tokens bound to it.
  test "two people who each sign in from a device the other's token is bound to both finish", %{
    ada: ada,
    bob: bob
  } do
    hers = device!(ada)
    his = device!(bob)
    on_hers = bound_with_key!(bob, hers.node_id)
    on_his = bound_with_key!(ada, his.node_id)
    logins = [approved!(ada, hers.node_id), approved!(bob, his.node_id)]
    test = self()

    # A login ends another account's token only when the control API says
    # the device is the account's own.
    ControlStub.answer_with(fn
      %{method: "GET", path: "/networks/" <> rest} = call ->
        case String.split(rest, "/") do
          [_network, "nodes", node] ->
            owner = if node == hers.node_id, do: ada.id, else: bob.id
            {200, ControlStub.node(node, owner, "fd06::1")}

          _other ->
            ControlStub.success(call)
        end

      _call ->
        :ok
    end)

    holder =
      Task.async(fn ->
        Repo.transact(fn ->
          Repo.all(
            from(t in CliToken, where: t.id in ^[on_hers.id, on_his.id], lock: "FOR UPDATE")
          )

          send(test, :tokens_held)
          receive do: (:go -> {:ok, :released})
        end)
      end)

    assert_receive :tokens_held, 5_000
    polls = for login <- logins, do: Task.async(fn -> caught(fn -> poll(login) end) end)

    assert Enum.any?(1..200, fn _try -> waiting_here() == 2 or (Process.sleep(25) && false) end)
    send(holder.pid, :go)
    assert Task.await(holder, 10_000) == {:ok, :released}

    assert [{:ok, %{access_token: _hers}}, {:ok, %{access_token: _his}}] =
             Task.await_many(polls, 30_000)

    refute Tokens.live?(on_hers.id)
    refute Tokens.live?(on_his.id)
    assert [_hold] = holds(ada)
    assert [_hold] = holds(bob)
  end

  # Each has a node the control API says is theirs, that the other's token
  # is still bound to, and binds a token of their own to it.
  test "two people who each bind a node the other's token is bound to both bind", %{
    ada: ada,
    bob: bob
  } do
    for n <- 1..10 do
      {hers, his} = {UUIDv7.generate(), UUIDv7.generate()}
      on_hers = bound_with_key!(bob, hers)
      on_his = bound_with_key!(ada, his)

      binding =
        for {account, node} <- [{ada, hers}, {bob, his}] do
          {_text, token} = cli_login!(account)
          {:ok, _answer} = Enrolling.enrol(account, token, "laptop", "key-#{n}-#{node}")
          {account, Repo.reload!(token), node}
        end

      ControlStub.answer_with(fn
        %{method: "GET", path: "/networks/" <> rest} ->
          [_network, "nodes", node] = String.split(rest, "/")
          owner = if node == hers, do: ada.id, else: bob.id

          {200,
           ControlStub.node(node, owner, "fd06::1", %{
             "registered_at" => DateTime.to_iso8601(DateTime.utc_now())
           })}

        _call ->
          :ok
      end)

      results =
        at_once(2, fn n ->
          {account, token, node} = Enum.at(binding, n - 1)
          caught(fn -> Devices.bind(account, token, node) end)
        end)

      assert results == [{:ok, :bound}, {:ok, :bound}]
      refute Tokens.live?(on_hers.id)
      refute Tokens.live?(on_his.id)
      ControlStub.answer_with(fn _call -> :ok end)
      # Each is held now, by the key the token that ended had out, and
      # could not enrol in the next round.
      unhold!(ada)
      unhold!(bob)
    end
  end

  # The reader writes Bob's laptop as Ada's and ends the token he left on
  # it, which has a key out, while he ends that token himself. His ending
  # takes his account's row and then the token's. A reader that took the
  # token's row first would hold it and wait for his account's.
  test "the reader ending a token while its own account ends it: both finish", %{
    ada: ada,
    bob: bob
  } do
    personal = request_network!(ada)
    assert Lanes.deliver(personal.id) == :done
    node = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -3_600))
    device!(bob, node_id: node, enrollment_id: Ecto.UUID.generate())
    his = bound_with_key!(bob, node)
    listed = ControlStub.node(node, ada.id, "fd06::ada", %{"enrollment_id" => UUIDv7.generate()})

    ControlStub.answer_with(fn
      %{method: "GET", path: "/events", query: query} ->
        state = State.get()

        if query =~ "&limit=1" do
          {200, %{events: [state.anchor], cursor: state.cursor}}
        else
          event = %{
            "position" => state.cursor + 1,
            "network_id" => personal.id,
            "resource" => "nodes",
            "record_id" => UUIDv7.generate(),
            "occurred_at" => "2027-01-01T00:00:00.000000Z"
          }

          {200, %{events: [event], cursor: state.cursor + 1}}
        end

      %{method: "GET", path: "/networks/" <> rest} = call ->
        case String.split(rest, "/") do
          [_network, "nodes"] -> {200, %{nodes: [listed]}}
          [_network, "nodes", ^node] -> {200, listed}
          _other -> ControlStub.success(call)
        end

      call ->
        ControlStub.success(call)
    end)

    test = self()

    holder =
      Task.async(fn ->
        Repo.transact(fn ->
          Repo.one!(from(t in CliToken, where: t.id == ^his.id, lock: "FOR UPDATE"))
          send(test, :token_held)
          receive do: (:go -> {:ok, :released})
        end)
      end)

    assert_receive :token_held, 5_000

    # The reader first, so that it is the first to wait.
    reader = Task.async(fn -> caught(fn -> Events.poll(wait: 0) end) end)
    assert Enum.any?(1..200, fn _try -> waiting_here() == 1 or (Process.sleep(25) && false) end)
    ending = Task.async(fn -> caught(fn -> Tokens.revoke(bob, his.id) end) end)
    assert Enum.any?(1..200, fn _try -> waiting_here() == 2 or (Process.sleep(25) && false) end)

    send(holder.pid, :go)
    assert Task.await(holder, 10_000) == {:ok, :released}
    assert Task.await(reader, 30_000) == :ok
    # The reader had ended it by the time his own ending came to it.
    assert Task.await(ending, 30_000) == {:error, :not_found}

    refute Tokens.live?(his.id)
    assert [_hold] = holds(bob)
    assert %Device{account_id: owner, removed_at: nil} = Repo.get!(Device, node)
    assert owner == ada.id
  end

  # Her login looks at who has a token bound to the device, and finds
  # nobody. Before its transaction can begin, a token of his is bound to it.
  # The login cannot take his account's row now, after her own, so it ends
  # nothing and gives no token, and is still there for the CLI's next poll.
  test "a login that a token of another account's is bound under is picked up by the next poll",
       %{
         ada: ada,
         bob: bob
       } do
    hers = device!(ada)
    {_text, his} = cli_login!(bob)
    login = approved!(ada, hers.node_id)
    test = self()

    # Her account's row is held here, which is the first thing the login's
    # transaction takes.
    holder =
      Task.async(fn ->
        Repo.transact(fn ->
          Repo.one!(from(a in Account, where: a.id == ^ada.id, lock: "FOR UPDATE"))
          send(test, :account_held)
          receive do: (:go -> {:ok, :released})
        end)
      end)

    assert_receive :account_held, 5_000
    polling = Task.async(fn -> caught(fn -> poll(login) end) end)
    assert Enum.any?(1..200, fn _try -> waiting_here() == 1 or (Process.sleep(25) && false) end)

    Repo.update_all(from(t in CliToken, where: t.id == ^his.id),
      set: [node_id: hers.node_id, last_used_at: DateTime.utc_now()]
    )

    send(holder.pid, :go)
    assert Task.await(holder, 10_000) == {:ok, :released}
    assert Task.await(polling, 30_000) == {:error, :authorization_pending}

    assert Tokens.live?(his.id)
    assert Tokens.list(ada) == []

    assert [%DeviceAuthorization{} = waiting] =
             Repo.all(from(d in DeviceAuthorization, where: d.state == :approved))

    assert waiting.account_id == ada.id

    # The next poll, when the CLI may poll again. It finds his token there,
    # and asks the control API whose the device is.
    ControlStub.answer_with(fn
      %{method: "GET", path: "/networks/" <> rest} = call ->
        case String.split(rest, "/") do
          [_network, "nodes", node] -> {200, ControlStub.node(node, ada.id, "fd06::1")}
          _other -> ControlStub.success(call)
        end

      _call ->
        :ok
    end)

    age(waiting, [:last_polled_at], 60)
    assert {:ok, %{access_token: text}} = poll(login)
    assert {:ok, %CliToken{node_id: node}, _account} = Tokens.authenticate("Bearer " <> text)
    assert node == hers.node_id
    refute Tokens.live?(his.id)
  end

  defp approved!(account, node) do
    started = start_login!(%{"node_id" => node})
    {:ok, claimed} = DeviceAuth.claim(account, started.user_code)
    {:ok, _approved} = DeviceAuth.decide(session!(account), claimed.id, :approve)
    started
  end

  # How many locks in this database are being waited for. Other databases on
  # the server have waits of their own, which are nothing to do with us.
  defp waiting_here do
    %{rows: [[count]]} =
      Repo.query!("""
      SELECT count(*)
      FROM pg_locks AS lock
      JOIN pg_stat_activity AS activity ON activity.pid = lock.pid
      WHERE NOT lock.granted AND activity.datname = current_database()
      """)

    count
  end
end
