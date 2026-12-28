defmodule SixnetAccounts.RacesTest do
  @moduledoc "What happens when two things really happen at once, on separate connections."

  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.EmailToken
  alias SixnetAccounts.Accounts.GitHub
  alias SixnetAccounts.Accounts.GitHubIdentity
  alias SixnetAccounts.Accounts.Passkey
  alias SixnetAccounts.Accounts.Passkeys
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.GitHubStub
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.RateLimit
  alias SixnetAccounts.SecretToken
  alias SixnetAccounts.WebAuthnAuthenticator

  @moduletag :unboxed

  test "a link clicked several times at once gives one session and one account" do
    token = link!("ada@example.com")
    results = at_once(8, fn _n -> Accounts.sign_in_with_link(token, unique_caller()) end)

    assert Enum.count(results, &match?({:ok, _signed_in}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :invalid_link})) == 7
    assert Repo.aggregate(Session, :count) == 1
    assert Repo.aggregate(Account, :count) == 1
    assert Repo.aggregate(Org, :count) == 1
  end

  test "several links asked for at once leave one that works" do
    results =
      at_once(5, fn _n -> Accounts.request_link("ada@example.com", "home", unique_caller()) end)

    assert results == List.duplicate(:ok, 5)

    open = from(t in EmailToken, where: is_nil(t.used_at) and is_nil(t.cancelled_at))
    assert Repo.aggregate(EmailToken, :count) == 5
    assert Repo.aggregate(open, :count) == 1
  end

  test "a limit's last place is taken once" do
    results = at_once(12, fn _n -> RateLimit.hit(:sign_in_mail_to_address, "ada@example.com") end)
    assert Enum.count(results, &(&1 == :ok)) == 5
  end

  test "a network asked for twice at once is asked for once" do
    account = account!()
    orgs = at_once(6, fn _n -> request_network!(account) end)
    assert orgs |> Enum.map(& &1.id) |> Enum.uniq() |> length() == 1

    assert [%{kind: :put_network, seq: 1}, %{kind: :add_member, seq: 2}] =
             Repo.all(from(c in Command, order_by: c.seq))

    assert Repo.all(from(d in "network_days", select: d.used)) == [1]
  end

  test "the day's last network is given to one account" do
    budget = Application.fetch_env!(:sixnet_accounts, Orgs.NetworkBudget)

    Application.put_env(
      :sixnet_accounts,
      Orgs.NetworkBudget,
      Keyword.put(budget, :new_networks_per_day, 3)
    )

    on_exit(fn -> Application.put_env(:sixnet_accounts, Orgs.NetworkBudget, budget) end)

    accounts = for _n <- 1..6, do: account!()

    results =
      at_once(6, fn n ->
        Repo.transact(fn -> Orgs.request_network(Enum.at(accounts, n - 1)) end)
      end)

    assert Enum.count(results, &match?({:ok, _org}, &1)) == 3
    assert Enum.count(results, &(&1 == {:error, :no_networks_left_today})) == 3
    assert Repo.aggregate(Command, :count) == 6
  end

  test "commands written at once are numbered one after another" do
    {account, org} = networked!()
    at_once(10, fn _n -> remove!(org, account) end)
    assert Repo.all(from(c in Command, order_by: c.seq, select: c.seq)) == Enum.to_list(1..12)
  end

  test "several workers on one lane send each call once, in order" do
    {account, org} = networked!()
    for _n <- 1..3, do: remove!(org, account)
    for _n <- 1..3, do: add!(org, account)

    ControlStub.answer_with(fn _call ->
      Process.sleep(5)
      :ok
    end)

    results = at_once(5, fn _n -> Lanes.deliver(org.id) end)
    assert Enum.count(results, &(&1 == :done)) >= 1
    assert Enum.all?(results, &(&1 in [:done, :busy]))

    keys = for call <- ControlStub.full_calls(), do: call.key
    assert keys == Enum.uniq(keys)

    ids = for "cmd:" <> rest <- keys, do: hd(String.split(rest, ":"))
    in_order = Repo.all(from(c in Command, order_by: c.seq, select: c.id))
    assert Enum.dedup(ids) == in_order
    assert Repo.all(from(c in Command, distinct: true, select: c.state)) == [:delivered]
  end

  test "a GitHub OAuth state used several times at once succeeds once" do
    GitHubStub.enable!()
    {_t, browser} = SecretToken.new()
    redirect_uri = "http://localhost/auth/github/callback"
    {:ok, url} = GitHub.start_sign_in(browser, "home", redirect_uri)
    state = GitHubStub.authorize_params(url)["state"]

    GitHubStub.stub!(
      user_id: 700_001,
      emails: [%{"email" => "race.gh@example.com", "primary" => true, "verified" => true}]
    )

    results =
      at_once(8, fn _n ->
        GitHub.handle_callback(
          %{"state" => state, "code" => "race-code"},
          browser,
          nil,
          redirect_uri,
          unique_caller()
        )
      end)

    assert Enum.count(results, &match?({:ok, {:signed_in, _}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :invalid_state})) == 7
    assert Repo.aggregate(Session, :count) == 1
    assert Repo.aggregate(GitHubIdentity, :count) == 1
  end

  test "one GitHub account connected from two 6net accounts at once succeeds for one" do
    GitHubStub.enable!()
    redirect_uri = "http://localhost/auth/github/callback"

    {:ok, %{session_token: t1}} =
      Accounts.sign_in_with_link(link!("a1@example.com"), unique_caller())

    {:ok, %{session_token: t2}} =
      Accounts.sign_in_with_link(link!("a2@example.com"), unique_caller())

    s1 = Accounts.session(t1)
    s2 = Accounts.session(t2)

    {_t, b1} = SecretToken.new()
    {_t, b2} = SecretToken.new()
    {:ok, url1} = GitHub.start_connect(s1, b1, redirect_uri)
    {:ok, url2} = GitHub.start_connect(s2, b2, redirect_uri)
    st1 = GitHubStub.authorize_params(url1)["state"]
    st2 = GitHubStub.authorize_params(url2)["state"]

    GitHubStub.stub!(user_id: 700_002, forbid_emails: true)

    calls = [{st1, b1, s1}, {st2, b2, s2}]

    results =
      at_once(2, fn n ->
        {state, browser, session} = Enum.at(calls, n - 1)

        GitHub.handle_callback(
          %{"state" => state, "code" => "c"},
          browser,
          session,
          redirect_uri,
          unique_caller()
        )
      end)

    assert Enum.count(results, &match?({:ok, {:connected, _}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :github_already_linked})) == 1
    assert Repo.aggregate(GitHubIdentity, :count) == 1
  end

  test "a WebAuthn authentication challenge replayed concurrently succeeds strictly once" do
    {:ok, %{session_token: t}} =
      Accounts.sign_in_with_link(link!("pk.race@example.com"), unique_caller())

    session = Accounts.session(t)
    {_tok, browser} = SecretToken.new()

    {:ok, reg_opts} = Passkeys.start_registration(session, browser)
    {auth, reg_params} = WebAuthnAuthenticator.register(WebAuthnAuthenticator.new(), reg_opts)
    {:ok, _passkey} = Passkeys.finish_registration(session, browser, reg_params, unique_caller())

    {:ok, auth_opts} = Passkeys.start_authentication(browser, "home", unique_caller())
    params = WebAuthnAuthenticator.authenticate(auth, auth_opts, sign_count: 1)

    results =
      at_once(8, fn _n ->
        Passkeys.finish_authentication(browser, params, unique_caller())
      end)

    assert Enum.count(results, &match?({:ok, _signed_in}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :invalid_passkey})) == 7
    assert Repo.aggregate(Session, :count) == 2
  end

  test "a WebAuthn registration challenge replayed concurrently succeeds strictly once" do
    {:ok, %{session_token: t}} =
      Accounts.sign_in_with_link(link!("pk.regrace@example.com"), unique_caller())

    session = Accounts.session(t)
    {_tok, browser} = SecretToken.new()

    {:ok, reg_opts} = Passkeys.start_registration(session, browser)
    {_auth, reg_params} = WebAuthnAuthenticator.register(WebAuthnAuthenticator.new(), reg_opts)

    results =
      at_once(8, fn _n ->
        Passkeys.finish_registration(session, browser, reg_params, unique_caller())
      end)

    assert Enum.count(results, &match?({:ok, _passkey}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :invalid_challenge})) == 7
    assert Repo.aggregate(Passkey, :count) == 1
  end

  test "concurrent passkey registrations at the 10-key limit admit strictly one winner" do
    {:ok, %{session_token: t}} =
      Accounts.sign_in_with_link(link!("pk.limit@example.com"), unique_caller())

    session = Accounts.session(t)
    {_tok, browser} = SecretToken.new()

    for n <- 1..9 do
      {:ok, opts} = Passkeys.start_registration(session, browser)

      {_auth, params} =
        WebAuthnAuthenticator.register(WebAuthnAuthenticator.new(), opts, name: "Key #{n}")

      {:ok, _} = Passkeys.finish_registration(session, browser, params, unique_caller())
    end

    prepared =
      for n <- 1..4 do
        {:ok, opts} = Passkeys.start_registration(session, browser)

        {_auth, params} =
          WebAuthnAuthenticator.register(WebAuthnAuthenticator.new(), opts, name: "Extra #{n}")

        params
      end

    results =
      at_once(4, fn n ->
        Passkeys.finish_registration(session, browser, Enum.at(prepared, n - 1), unique_caller())
      end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :passkey_limit})) == 3
    assert Repo.aggregate(Passkey, :count) == 10
  end

  test "concurrent passkey assertions with the same rising sign count admit strictly one winner" do
    {:ok, %{session_token: t}} =
      Accounts.sign_in_with_link(link!("pk.count@example.com"), unique_caller())

    session = Accounts.session(t)
    {_tok, browser} = SecretToken.new()

    {:ok, reg_opts} = Passkeys.start_registration(session, browser)

    {auth, reg_params} =
      WebAuthnAuthenticator.register(WebAuthnAuthenticator.new(), reg_opts, sign_count: 1)

    {:ok, passkey} = Passkeys.finish_registration(session, browser, reg_params, unique_caller())

    prepared =
      for _n <- 1..6 do
        {:ok, opts} = Passkeys.start_authentication(browser, "home", unique_caller())
        WebAuthnAuthenticator.authenticate(auth, opts, sign_count: 2)
      end

    results =
      at_once(6, fn n ->
        Passkeys.finish_authentication(browser, Enum.at(prepared, n - 1), unique_caller())
      end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1

    assert Enum.count(
             results,
             &(&1 in [{:error, :sign_count_mismatch}, {:error, :passkey_suspended}])
           ) ==
             5

    assert Repo.reload!(passkey).sign_count == 2
  end

  # A lane's worker takes the organisation and then the device's row. The
  # events reader has to take them in that order too, or each waits for the
  # other. Here the worker's half is played by hand: it holds the personal
  # organisation, waits until the reader is waiting, and then writes the
  # device's row. A reader that had written the row first would be holding it.
  test "the events reader takes a device's organisation before its row, as a lane's worker does" do
    ControlStub.answer_with(fn _call -> :ok end)
    ada = account!("ada@example.com")
    personal = request_network!(ada)
    assert Lanes.deliver(personal.id) == :done
    now = DateTime.utc_now()

    # The node is hers by an earlier enrolment, and is listed by a later one,
    # made in her hold: a new claim, to be written and removed.
    laptop = ControlStub.node_id_at(DateTime.add(now, -20))
    device!(ada, node_id: laptop, enrollment_id: UUIDv7.generate(), registered_at: now)

    hold!(ada, DateTime.add(now, -120), DateTime.add(now, 480), assessed_at: now)

    listed = ControlStub.node(laptop, ada.id, "fd06::1")

    ControlStub.answer_with(fn
      %{method: "GET", path: "/events", query: query} ->
        cursor = SixnetAccounts.Control.State.get().cursor

        if query =~ "&limit=1" do
          {200, %{events: [SixnetAccounts.Control.State.get().anchor], cursor: cursor}}
        else
          event = %{
            "position" => cursor + 1,
            "network_id" => personal.id,
            "resource" => "nodes",
            "record_id" => UUIDv7.generate(),
            "occurred_at" => "2027-01-01T00:00:00.000000Z"
          }

          {200, %{events: [event], cursor: cursor + 1}}
        end

      %{method: "GET", path: "/networks/" <> rest} = call ->
        case String.split(rest, "/") do
          [_network, "nodes"] -> {200, %{nodes: [listed]}}
          [_network, "nodes", ^laptop] -> {200, listed}
          _other -> ControlStub.success(call)
        end

      call ->
        ControlStub.success(call)
    end)

    test = self()

    worker =
      Task.async(fn ->
        Repo.transact(fn ->
          Orgs.lock(personal.id)
          send(test, :organisation_held)
          receive do: (:go -> :ok)
          Repo.query!("SET LOCAL lock_timeout = '3s'")

          {rows, _none} =
            Repo.update_all(from(d in SixnetAccounts.Orgs.Device, where: d.node_id == ^laptop),
              set: [updated_at: DateTime.utc_now()]
            )

          {:ok, rows}
        end)
      end)

    assert_receive :organisation_held, 5_000
    reader = Task.async(fn -> SixnetAccounts.Control.Events.poll(wait: 0) end)

    # Until the reader is waiting for a lock: the organisation's.
    assert Enum.any?(1..200, fn _try -> waiting_here?() or (Process.sleep(25) && false) end)

    send(worker.pid, :go)
    assert Task.await(worker, 10_000) == {:ok, 1}
    assert Task.await(reader, 10_000) == :ok

    assert [%{kind: :remove_device}] =
             Repo.all(from(c in Command, where: c.kind == :remove_device))
  end

  # The same, where a hold is set against the devices its account already
  # has: the claim is written, and removed, before any page is read.
  test "a hold set against an account's devices takes the organisation before a device's row" do
    ControlStub.answer_with(fn _call -> :ok end)
    ada = account!("ada@example.com")
    personal = request_network!(ada)
    assert Lanes.deliver(personal.id) == :done
    now = DateTime.utc_now()

    # The node is hers by an earlier enrolment, and is listed by a later one,
    # made in a hold her devices have not been set against.
    laptop = ControlStub.node_id_at(DateTime.add(now, -20))
    device!(ada, node_id: laptop, enrollment_id: UUIDv7.generate(), registered_at: now)
    hold!(ada, DateTime.add(now, -120), DateTime.add(now, 480))
    listed = ControlStub.node(laptop, ada.id, "fd06::1")

    # The feed is silent: what is written is written for the hold.
    ControlStub.answer_with(fn
      %{method: "GET", path: "/events", query: query} ->
        state = SixnetAccounts.Control.State.get()
        events = if query =~ "&limit=1", do: [state.anchor], else: []
        {200, %{events: events, cursor: state.cursor}}

      %{method: "GET", path: "/networks/" <> rest} = call ->
        case String.split(rest, "/") do
          [_network, "nodes"] -> {200, %{nodes: [listed]}}
          [_network, "nodes", ^laptop] -> {200, listed}
          _other -> ControlStub.success(call)
        end

      call ->
        ControlStub.success(call)
    end)

    test = self()

    worker =
      Task.async(fn ->
        Repo.transact(fn ->
          Orgs.lock(personal.id)
          send(test, :organisation_held)
          receive do: (:go -> :ok)
          Repo.query!("SET LOCAL lock_timeout = '3s'")

          {rows, _none} =
            Repo.update_all(from(d in SixnetAccounts.Orgs.Device, where: d.node_id == ^laptop),
              set: [updated_at: DateTime.utc_now()]
            )

          {:ok, rows}
        end)
      end)

    assert_receive :organisation_held, 5_000
    reader = Task.async(fn -> SixnetAccounts.Control.Events.poll(wait: 0) end)

    assert Enum.any?(1..200, fn _try -> waiting_here?() or (Process.sleep(25) && false) end)

    send(worker.pid, :go)
    assert Task.await(worker, 10_000) == {:ok, 1}
    assert Task.await(reader, 10_000) == :ok

    assert [%{kind: :remove_device}] =
             Repo.all(from(c in Command, where: c.kind == :remove_device))
  end

  # `6net logout` writes a removal too, and reads the device's row under a
  # lock to see whose it is. The worker's half is played by hand as above: a
  # logout that had locked the row first would be holding it.
  test "a logout takes the device's organisation before its row, as a lane's worker does" do
    ControlStub.answer_with(fn _call -> :ok end)
    ada = account!("ada@example.com")
    personal = request_network!(ada)
    assert Lanes.deliver(personal.id) == :done

    laptop = UUIDv7.generate()
    {_text, token} = cli_login!(ada)
    token |> Ecto.Changeset.change(node_id: laptop) |> Repo.update!()
    device!(ada, node_id: laptop, enrollment_id: UUIDv7.generate())

    test = self()

    worker =
      Task.async(fn ->
        Repo.transact(fn ->
          Orgs.lock(personal.id)
          send(test, :organisation_held)
          receive do: (:go -> :ok)
          Repo.query!("SET LOCAL lock_timeout = '3s'")

          {rows, _none} =
            Repo.update_all(from(d in SixnetAccounts.Orgs.Device, where: d.node_id == ^laptop),
              set: [updated_at: DateTime.utc_now()]
            )

          {:ok, rows}
        end)
      end)

    assert_receive :organisation_held, 5_000

    logout =
      Task.async(fn -> SixnetAccounts.Cli.Devices.remove_own(ada, Repo.reload!(token)) end)

    # Until the logout is waiting for a lock: the organisation's.
    assert Enum.any?(1..200, fn _try -> waiting_here?() or (Process.sleep(25) && false) end)

    send(worker.pid, :go)
    assert Task.await(worker, 10_000) == {:ok, 1}
    assert Task.await(logout, 10_000) == {:ok, personal.id}

    assert [%{kind: :remove_device}] =
             Repo.all(from(c in Command, where: c.kind == :remove_device))
  end

  # Whether anything in this database is waiting for a lock. Other databases
  # on the server have waits of their own, which are nothing to do with us.
  defp waiting_here? do
    %{rows: [[count]]} =
      Repo.query!("""
      SELECT count(*)
      FROM pg_locks AS lock
      JOIN pg_stat_activity AS activity ON activity.pid = lock.pid
      WHERE NOT lock.granted AND activity.datname = current_database()
      """)

    count > 0
  end
end
