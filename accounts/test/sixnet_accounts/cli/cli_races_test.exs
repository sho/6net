defmodule SixnetAccounts.Cli.RacesTest do
  @moduledoc "CLI logins and devices when two things really happen at once, on separate connections."

  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Cli.DeviceAuthorization
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Enrolling
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Cli.Tokens

  @moduletag :unboxed

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    %{ada: account!("ada@example.com")}
  end

  defp approved!(ada) do
    started = start_login!()
    {:ok, claimed} = DeviceAuth.claim(ada, started.user_code)
    {:ok, _approved} = DeviceAuth.decide(session!(ada), claimed.id, :approve)
    started
  end

  test "an approved login polled for several times at once gives one token", %{ada: ada} do
    started = approved!(ada)
    results = at_once(8, fn _n -> poll(started) end)

    assert Enum.count(results, &match?({:ok, %{access_token: "6nc_" <> _}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :invalid_grant})) == 7
    assert Repo.aggregate(CliToken, :count) == 1
    assert [%{state: :consumed}] = Repo.all(DeviceAuthorization)
  end

  test "a waiting login polled for at once is slowed down, each time by five seconds" do
    started = start_login!()
    results = at_once(6, fn _n -> poll(started) end)

    assert Enum.count(results, &(&1 == {:error, :authorization_pending})) == 1
    assert Enum.count(results, &(&1 == {:error, :slow_down})) == 5
    assert [%{interval: 30}] = Repo.all(DeviceAuthorization)
  end

  test "approving and denying at once: one of them happens", %{ada: ada} do
    started = start_login!()
    {:ok, claimed} = DeviceAuth.claim(ada, started.user_code)
    session = session!(ada)

    results =
      at_once(6, fn n ->
        {n, DeviceAuth.decide(session, claimed.id, if(rem(n, 2) == 0, do: :approve, else: :deny))}
      end)

    assert [{n, {:ok, decided}}] = Enum.filter(results, &match?({_n, {:ok, _}}, &1))
    assert decided.state == if(rem(n, 2) == 0, do: :approved, else: :denied)
    assert Repo.get!(DeviceAuthorization, claimed.id).state == decided.state
  end

  test "one code claimed by several accounts at once is one account's" do
    started = start_login!()
    accounts = for _n <- 1..5, do: account!()

    results =
      at_once(5, fn n -> DeviceAuth.claim(Enum.at(accounts, n - 1), started.user_code) end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :invalid_code})) == 4
  end

  test "a login picked up while its account closes leaves no token that works", %{ada: ada} do
    started = approved!(ada)

    [polled, _closed] =
      at_once(2, fn
        1 -> poll(started)
        2 -> Closing.close(ada.id, :deleted)
      end)

    case polled do
      {:ok, %{access_token: text}} -> assert Tokens.authenticate("Bearer " <> text) == :error
      {:error, :access_denied} -> :ok
    end

    assert Repo.all(from(t in Tokens.live(), select: t.id)) == []
  end

  test "one device bound by two tokens at once is bound to one", %{ada: ada} do
    tokens =
      for n <- 1..2 do
        {_text, token} = cli_login!(ada)
        {:ok, _answer} = Enrolling.enrol(ada, token, "laptop", "key-#{n}")
        Repo.reload!(token)
      end

    node = UUIDv7.generate()

    ControlStub.answer_with(fn
      %{method: "GET", path: "/networks/" <> _rest} ->
        {200, ControlStub.node(node, ada.id, "fd06::1")}

      _call ->
        :ok
    end)

    results = at_once(2, fn n -> Devices.bind(ada, Enum.at(tokens, n - 1), node) end)

    assert Enum.sort(results) == Enum.sort([{:ok, :bound}, {:error, :bound_elsewhere}])
    assert Repo.aggregate(from(t in CliToken, where: t.node_id == ^node), :count) == 1
  end

  test "one key sent several times at once is one enrolment, asked for with one key", %{ada: ada} do
    {_text, token} = cli_login!(ada)
    results = at_once(4, fn _n -> Enrolling.enrol(ada, token, "laptop", "the-key") end)

    # The control API answers one idempotency key with one enrolment.
    keys = for {:ok, %{"enrollment" => %{"preauth_key" => key}}} <- results, uniq: true, do: key
    assert length(keys) == 1
    assert [%Enrolment{attempt: 1}] = Repo.all(Enrolment)
  end

  describe "a key minted while its token ends" do
    # The control API is asked for the key; at that moment, and a little
    # after, the token is ended on another connection. Whichever commits
    # first, a key that may still work is never out with no hold.
    defp mint_while_ending(ending) do
      for n <- 1..20 do
        account = account!()
        {_text, token} = cli_login!(account)

        ender =
          Task.async(fn ->
            receive do: (:minting -> :ok)
            Process.sleep(:rand.uniform(4) - 1)
            ending.(account, token)
          end)

        ControlStub.answer_with(fn
          %{method: "POST", path: path} = call ->
            if String.ends_with?(path, "/enrollments") do
              send(ender.pid, :minting)
              Process.sleep(:rand.uniform(3) - 1)
            end

            ControlStub.success(call)

          call ->
            ControlStub.success(call)
        end)

        enrolled = Enrolling.enrol(account, token, "laptop", "key-#{n}")
        Task.await(ender, 30_000)
        account = Repo.reload!(account)

        case enrolled do
          {:ok, %{"enrollment" => %{"preauth_key" => _key}}} -> :ok
          {:error, :token_ended} -> :ok
        end

        # The key was minted, so whichever came first, enrolling is held
        # until it expires: material handed out is never without a hold.
        assert account.enrolment_hold_until,
               "#{elem(enrolled, 0)} with no hold, in try #{n}"

        assert DateTime.compare(account.enrolment_hold_until, DateTime.utc_now()) == :gt

        assert [%Enrolment{minted_at: %DateTime{}}] =
                 Repo.all(from(e in Enrolment, where: e.cli_token_id == ^token.id))

        elem(enrolled, 0)
      end
    end

    test "by ending the token" do
      outcomes = mint_while_ending(fn account, token -> Tokens.revoke(account, token.id) end)
      assert Enum.all?(outcomes, &(&1 in [:ok, :error]))
    end

    test "by signing out everywhere" do
      outcomes =
        mint_while_ending(fn account, _token -> Accounts.sign_out_everywhere(account) end)

      assert Enum.all?(outcomes, &(&1 in [:ok, :error]))
    end
  end

  test "two logins from one device picked up at once leave it one token", %{ada: ada} do
    node = UUIDv7.generate()
    device!(ada, node_id: node)

    for _n <- 1..10 do
      logins =
        for _m <- 1..2 do
          started = start_login!(%{"node_id" => node})
          {:ok, claimed} = DeviceAuth.claim(ada, started.user_code)
          {:ok, %{node_id: ^node}} = DeviceAuth.decide(session!(ada), claimed.id, :approve)
          started
        end

      results = at_once(2, fn n -> poll(Enum.at(logins, n - 1)) end)

      assert Enum.all?(results, &match?({:ok, %{access_token: "6nc_" <> _}}, &1))

      assert [%CliToken{}] =
               Repo.all(from(t in CliToken, where: t.node_id == ^node and is_nil(t.revoked_at)))
    end

    assert %Account{enrolment_hold_until: nil} = Repo.reload!(ada)
  end

  test "one binding sent twice at once binds once and answers both", %{ada: ada} do
    for n <- 1..10 do
      {_text, token} = cli_login!(ada)
      {:ok, _answer} = Enrolling.enrol(ada, token, "laptop", "key-#{n}")
      token = Repo.reload!(token)
      node = UUIDv7.generate()

      ControlStub.answer_with(fn
        %{method: "GET", path: "/networks/" <> _rest} ->
          {200, ControlStub.node(node, ada.id, "fd06::1")}

        _call ->
          :ok
      end)

      results = at_once(2, fn _n -> Devices.bind(ada, token, node) end)

      assert Enum.sort(results) == [{:ok, :already_bound}, {:ok, :bound}]
      assert Repo.reload!(token).node_id == node
      ControlStub.answer_with(fn _call -> :ok end)
    end
  end
end
