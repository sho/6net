defmodule SixnetAccounts.Cli.BoundTokenCrossingsTest do
  @moduledoc """
  More pairs that end a token of another account's, each on separate
  connections: a binding against a login, the reader against a logout and
  against a login in both orders, and everything at once. They came from the
  review of the change that `SixnetAccounts.Cli.BoundTokenRacesTest` is for.
  """

  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Enrolling
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control.Events
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs.Device

  @moduletag :unboxed
  @moduletag timeout: 180_000

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    %{ada: account!("ada@example.com"), bob: account!("bob@example.com")}
  end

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

    Repo.reload!(token)
  end

  defp caught(fun) do
    fun.()
  rescue
    error in Postgrex.Error -> {:stopped, error.postgres[:code]}
  end

  defp approved!(account, node) do
    started = start_login!(%{"node_id" => node})
    {:ok, claimed} = DeviceAuth.claim(account, started.user_code)
    {:ok, _approved} = DeviceAuth.decide(session!(account), claimed.id, :approve)
    started
  end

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

  defp wait_for(count),
    do: Enum.any?(1..200, fn _try -> waiting_here() == count or (Process.sleep(25) && false) end)

  defp hold_rows(schema, ids) do
    test = self()

    holder =
      Task.async(fn ->
        Repo.transact(fn ->
          Repo.all(from(r in schema, where: r.id in ^ids, lock: "FOR UPDATE"))
          send(test, :held)
          receive do: (:go -> {:ok, :released})
        end)
      end)

    assert_receive :held, 5_000
    holder
  end

  # Whose each node is, by the control API: a map of node to account.
  defp owned!(owners) do
    ControlStub.answer_with(fn
      %{method: "GET", path: "/networks/" <> rest} = call ->
        case String.split(rest, "/") do
          [_network, "nodes", node] ->
            case owners[node] do
              nil ->
                {404, %{error: "not_found"}}

              owner ->
                {200,
                 ControlStub.node(node, owner, "fd06::1", %{
                   "registered_at" => DateTime.to_iso8601(DateTime.utc_now())
                 })}
            end

          _other ->
            ControlStub.success(call)
        end

      _call ->
        :ok
    end)
  end

  # Ada binds her token to a node Bob's token is on. Bob signs in from a
  # device of his that Ada's token is on. Each ends the other's token, and
  # each of those has a key out.
  test "a binding and a login that each end a token of the other's account both finish", %{
    ada: ada,
    bob: bob
  } do
    for round <- 1..8 do
      hers = UUIDv7.generate()
      his = device!(bob)
      on_hers = bound_with_key!(bob, hers)
      on_his = bound_with_key!(ada, his.node_id)

      {_text, token} = cli_login!(ada)
      ControlStub.answer_with(fn _call -> :ok end)
      {:ok, _answer} = Enrolling.enrol(ada, token, "laptop", "key-#{round}")
      token = Repo.reload!(token)
      login = approved!(bob, his.node_id)
      owned!(%{hers => ada.id, his.node_id => bob.id})

      holder = hold_rows(CliToken, [on_hers.id, on_his.id])

      # Odd rounds start the binding first, even ones the login.
      start = fn
        :bind -> Task.async(fn -> caught(fn -> Devices.bind(ada, token, hers) end) end)
        :login -> Task.async(fn -> caught(fn -> poll(login) end) end)
      end

      order = if rem(round, 2) == 1, do: [:bind, :login], else: [:login, :bind]

      tasks =
        for {kind, n} <- Enum.with_index(order, 1) do
          task = start.(kind)
          assert wait_for(n)
          {kind, task}
        end

      send(holder.pid, :go)
      assert Task.await(holder, 10_000) == {:ok, :released}
      results = Map.new(tasks, fn {kind, task} -> {kind, Task.await(task, 30_000)} end)

      assert results.bind == {:ok, :bound}
      assert {:ok, %{access_token: _text}} = results.login
      refute Tokens.live?(on_hers.id)
      refute Tokens.live?(on_his.id)
      unhold!(ada)
      unhold!(bob)
      Repo.delete_all(Enrolment)
      Repo.delete_all(CliToken)
      Repo.delete_all(SixnetAccounts.Orgs.DeviceAddress)
      Repo.delete_all(Device)
    end
  end

  defp reader_world!(personal, node, listed) do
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
  end

  # The reader writes Bob's laptop as Ada's and ends his token on it, while
  # he logs out with that token: `DELETE /cli/v1/device`, which takes his
  # account, the token, his organisation and then the device's row. The
  # reader writes the device's row and then takes the token.
  for first <- [:reader, :logout] do
    test "the reader ending a token while its device is logged out, the #{first} first: both finish",
         %{ada: ada, bob: bob} do
      personal = request_network!(ada)
      assert Lanes.deliver(personal.id) == :done
      bobs = request_network!(bob)
      assert Lanes.deliver(bobs.id) == :done
      node = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -3_600))
      device!(bob, node_id: node, enrollment_id: Ecto.UUID.generate())
      his = bound_with_key!(bob, node)

      listed =
        ControlStub.node(node, ada.id, "fd06::ada", %{"enrollment_id" => UUIDv7.generate()})

      reader_world!(personal, node, listed)
      holder = hold_rows(CliToken, [his.id])

      start = fn
        :reader -> Task.async(fn -> caught(fn -> Events.poll(wait: 0) end) end)
        :logout -> Task.async(fn -> caught(fn -> Devices.remove_own(bob, his) end) end)
      end

      order = if unquote(first) == :reader, do: [:reader, :logout], else: [:logout, :reader]

      tasks =
        for {kind, n} <- Enum.with_index(order, 1) do
          task = start.(kind)
          assert wait_for(n)
          {kind, task}
        end

      send(holder.pid, :go)
      assert Task.await(holder, 10_000) == {:ok, :released}
      results = Map.new(tasks, fn {kind, task} -> {kind, Task.await(task, 30_000)} end)

      assert results.reader == :ok
      assert match?({:ok, _lane}, results.logout) or results.logout == {:error, :token_ended}
      refute Tokens.live?(his.id)
      assert %Device{account_id: owner} = Repo.get!(Device, node)
      assert owner == ada.id
      assert holds(ada) == []
    end
  end

  # The node is Ada's by a new claim, which the reader writes, ending the
  # token Bob left on it. She signs in from it at the same time, which ends
  # that token too and then writes the device's row; the reader writes the
  # row and then takes the token.
  for first <- [:reader, :login] do
    test "the reader and a login that both end the last owner's token, the #{first} first: both finish",
         %{ada: ada, bob: bob} do
      personal = request_network!(ada)
      assert Lanes.deliver(personal.id) == :done
      node = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -3_600))
      device!(ada, node_id: node, enrollment_id: Ecto.UUID.generate())
      his = bound_with_key!(bob, node)
      login = approved!(ada, node)

      listed =
        ControlStub.node(node, ada.id, "fd06::ada", %{"enrollment_id" => UUIDv7.generate()})

      reader_world!(personal, node, listed)
      holder = hold_rows(CliToken, [his.id])

      start = fn
        :reader -> Task.async(fn -> caught(fn -> Events.poll(wait: 0) end) end)
        :login -> Task.async(fn -> caught(fn -> poll(login) end) end)
      end

      order = if unquote(first) == :reader, do: [:reader, :login], else: [:login, :reader]

      tasks =
        for {kind, n} <- Enum.with_index(order, 1) do
          task = start.(kind)
          assert wait_for(n)
          {kind, task}
        end

      send(holder.pid, :go)
      assert Task.await(holder, 10_000) == {:ok, :released}
      results = Map.new(tasks, fn {kind, task} -> {kind, Task.await(task, 30_000)} end)

      assert results.reader == :ok
      assert {:ok, %{access_token: text}} = results.login
      assert {:ok, %CliToken{node_id: ^node}, _account} = Tokens.authenticate("Bearer " <> text)
      refute Tokens.live?(his.id)
      assert [_one] = holds(bob)
      assert holds(ada) == []
    end
  end

  # Everything at once, many times, with nothing held: any error PostgreSQL
  # stops a transaction with fails the round.
  test "bindings, logins, removals, logouts and the reader together, forty rounds", %{
    ada: ada,
    bob: bob
  } do
    personal = request_network!(ada)
    assert Lanes.deliver(personal.id) == :done
    bobs = request_network!(bob)
    assert Lanes.deliver(bobs.id) == :done

    for round <- 1..40 do
      ControlStub.answer_with(fn _call -> :ok end)
      # Hers by the control API and by a new claim, his by the row.
      node = ControlStub.node_id_at(DateTime.add(DateTime.utc_now(), -3_600))
      device!(bob, node_id: node, enrollment_id: Ecto.UUID.generate())
      on_node = bound_with_key!(bob, node)
      # His, with a token of hers on it.
      his = device!(bob)
      on_his = bound_with_key!(ada, his.node_id)

      {_text, token} = cli_login!(ada)
      {:ok, _answer} = Enrolling.enrol(ada, token, "laptop", "all-#{round}")
      token = Repo.reload!(token)
      login = approved!(bob, his.node_id)

      listed =
        ControlStub.node(node, ada.id, "fd06::ada", %{
          "enrollment_id" => UUIDv7.generate(),
          "registered_at" => DateTime.to_iso8601(DateTime.utc_now())
        })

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
            [_network, "nodes"] ->
              {200, %{nodes: [listed]}}

            [_network, "nodes", ^node] ->
              {200, listed}

            [_network, "nodes", other] ->
              {200, ControlStub.node(other, bob.id, "fd06::b0b")}

            _other ->
              ControlStub.success(call)
          end

        call ->
          ControlStub.success(call)
      end)

      jobs = [
        fn -> Devices.bind(ada, token, node) end,
        fn -> poll(login) end,
        fn -> Events.poll(wait: 0) end,
        fn -> Devices.remove_own(bob, on_node) end,
        fn -> Devices.remove(bob, his.node_id) end,
        fn -> Tokens.revoke(ada, on_his.id) end,
        fn -> Repo.transact(fn -> {Tokens.revoke_all(bob.id), :done} end) end
      ]

      results = at_once(length(jobs), fn n -> caught(Enum.at(jobs, n - 1)) end)

      stopped = for {:stopped, code} <- results, do: code
      assert stopped == [], "round #{round}: #{inspect(results)}"

      unhold!(ada)
      unhold!(bob)
      Repo.delete_all(Enrolment)
      Repo.delete_all(CliToken)
      Repo.delete_all(SixnetAccounts.Orgs.DeviceAddress)
      Repo.delete_all(Device)
      Repo.delete_all(SixnetAccounts.Control.Command)
    end
  end
end
