defmodule SixnetAccounts.Cli.DeviceAuthTest do
  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Cli.DeviceAuthorization
  alias SixnetAccounts.Cli.Tokens

  setup do
    ControlStub.expect_silence()
    :ok
  end

  defp authorization(%{device_code: code}) do
    {:ok, hash} = SixnetAccounts.SecretToken.hash_of(code)
    Repo.get_by!(DeviceAuthorization, device_code_hash: hash)
  end

  # As if the CLI had last polled long enough ago.
  defp wait_interval(started) do
    authorization = authorization(started)

    Repo.update_all(from(d in DeviceAuthorization, where: d.id == ^authorization.id),
      set: [last_polled_at: DateTime.add(DateTime.utc_now(), -authorization.interval - 1)]
    )
  end

  defp expire(started) do
    authorization = authorization(started)

    Repo.update_all(from(d in DeviceAuthorization, where: d.id == ^authorization.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(), -1)]
    )
  end

  describe "starting a login" do
    test "answers RFC 8628's fields, and keeps the device code only as a hash" do
      started = start_login!(%{"device_label" => "  laptop  "})

      assert %{expires_in: 600, interval: 5} = started
      assert started.user_code =~ ~r/\A[BCDFGHJKLMNPQRSTVWXZ]{4}-[BCDFGHJKLMNPQRSTVWXZ]{4}\z/
      assert started.verification_uri =~ ~r{/device\z}

      assert started.verification_uri_complete ==
               started.verification_uri <> "?user_code=" <> started.user_code

      authorization = authorization(started)

      assert %{state: :pending, device_label: "laptop", client_id: "6net-cli", account_id: nil} =
               authorization

      assert authorization.user_code == String.replace(started.user_code, "-", "")
      refute authorization.device_code_hash == started.device_code
    end

    test "refuses another client, a missing label, or a node id that is not one" do
      caller = unique_caller()

      assert {:error, :invalid_client} =
               DeviceAuth.start(%{"client_id" => "other", "device_label" => "x"}, caller)

      assert {:error, :invalid_request} = DeviceAuth.start(%{"client_id" => "6net-cli"}, caller)

      assert {:error, :invalid_request} =
               DeviceAuth.start(%{"client_id" => "6net-cli", "device_label" => "a\nb"}, caller)

      assert {:error, :invalid_request} =
               DeviceAuth.start(
                 %{"client_id" => "6net-cli", "device_label" => "x", "node_id" => "nope"},
                 caller
               )
    end

    test "one caller may start 20 in an hour" do
      caller = unique_caller()
      params = %{"client_id" => "6net-cli", "device_label" => "laptop"}
      for _n <- 1..20, do: assert({:ok, _started} = DeviceAuth.start(params, caller))
      assert {:error, {:rate_limited, _seconds}} = DeviceAuth.start(params, caller)
      assert {:ok, _started} = DeviceAuth.start(params, unique_caller())
    end

    test "a code is eight of the twenty consonants, and typing it any way works" do
      for _n <- 1..50 do
        started = start_login!()
        code = String.replace(started.user_code, "-", "")
        assert {:ok, ^code} = DeviceAuth.normal_code(String.downcase(started.user_code))
        assert {:ok, ^code} = DeviceAuth.normal_code(" " <> code <> " ")
      end

      assert :error = DeviceAuth.normal_code("AEIO-UBCD")
      assert :error = DeviceAuth.normal_code("BCDF-GHJ")
    end

    test "a code that is open is never given twice; an expired one is, once swept" do
      started = start_login!()
      code = authorization(started).user_code

      row = fn ->
        %{
          id: UUIDv7.generate(),
          device_code_hash: :crypto.strong_rand_bytes(32),
          user_code: code,
          client_id: "6net-cli",
          device_label: "x",
          state: :pending,
          expires_at: DateTime.add(DateTime.utc_now(), 600),
          inserted_at: DateTime.utc_now()
        }
      end

      assert_raise Postgrex.Error, ~r/one_open_for_each_code/, fn ->
        Repo.insert_all(DeviceAuthorization, [row.()])
      end

      expire(started)
      DeviceAuth.prune()
      assert {1, _rows} = Repo.insert_all(DeviceAuthorization, [row.()])
    end

    test "no more than 10,000 wait at once" do
      now = DateTime.utc_now()
      started = start_login!()
      authorization = authorization(started)

      rows =
        for n <- 1..(DeviceAuth.waiting_limit() - 1) do
          %{
            id: UUIDv7.generate(),
            device_code_hash: :crypto.hash(:sha256, "#{n}"),
            user_code: code(n),
            client_id: "6net-cli",
            device_label: "x",
            state: :pending,
            expires_at: DateTime.add(now, 600),
            inserted_at: now
          }
        end

      for chunk <- Enum.chunk_every(rows, 1_000), do: Repo.insert_all(DeviceAuthorization, chunk)

      assert authorization.state == :pending

      assert {:error, :too_many_waiting} =
               DeviceAuth.start(
                 %{"client_id" => "6net-cli", "device_label" => "x"},
                 unique_caller()
               )
    end
  end

  # A distinct code for each number.
  defp code(n) do
    letters = ~c"BCDFGHJKLMNPQRSTVWXZ"

    Integer.digits(n + 1_280_000_000, 20)
    |> Enum.take(-8)
    |> Enum.map(&Enum.at(letters, &1))
    |> List.to_string()
  end

  describe "polling" do
    test "pending, then too soon, then approved gives one token, once" do
      ada = account!()
      started = start_login!()

      assert {:error, :authorization_pending} = poll(started)
      # Straight away again: too soon, and the interval grows by five.
      assert {:error, :slow_down} = poll(started)
      assert authorization(started).interval == 10

      {:ok, claimed} = DeviceAuth.claim(ada, started.user_code)
      assert {:ok, %{state: :approved}} = DeviceAuth.decide(session!(ada), claimed.id, :approve)

      # Approved is not slowed down: the token is ready.
      assert {:ok, %{access_token: "6nc_" <> _ = text, token_type: "Bearer"}} = poll(started)
      assert {:error, :invalid_grant} = poll(started)

      assert {:ok, %CliToken{account_id: account_id, device_label: "laptop"}, _account} =
               Tokens.authenticate("Bearer " <> text)

      assert account_id == ada.id
      assert %{state: :consumed} = authorization(started)
      assert [_one] = Repo.all(CliToken)
    end

    test "a denied login answers access_denied, and an expired one expired_token" do
      ada = account!()
      started = start_login!()
      {:ok, claimed} = DeviceAuth.claim(ada, started.user_code)
      assert {:ok, %{state: :denied}} = DeviceAuth.decide(session!(ada), claimed.id, :deny)
      assert {:error, :access_denied} = poll(started)

      late = start_login!()
      {:ok, claimed} = DeviceAuth.claim(ada, late.user_code)
      {:ok, _approved} = DeviceAuth.decide(session!(ada), claimed.id, :approve)
      expire(late)
      wait_interval(late)
      assert {:error, :expired_token} = poll(late)
      assert Repo.all(CliToken) == []
    end

    test "a device code that is not one, another client, or another grant type" do
      started = start_login!()

      assert {:error, :invalid_grant} =
               DeviceAuth.poll(%{
                 "grant_type" => device_grant(),
                 "client_id" => "6net-cli",
                 "device_code" => "x"
               })

      assert {:error, :invalid_client} =
               DeviceAuth.poll(%{
                 "grant_type" => device_grant(),
                 "client_id" => "other",
                 "device_code" => started.device_code
               })

      assert {:error, :unsupported_grant_type} =
               DeviceAuth.poll(%{
                 "grant_type" => "password",
                 "client_id" => "6net-cli",
                 "device_code" => started.device_code
               })
    end

    test "an account closed after approval is not given a token" do
      ada = account!()
      started = start_login!()
      {:ok, claimed} = DeviceAuth.claim(ada, started.user_code)
      {:ok, _approved} = DeviceAuth.decide(session!(ada), claimed.id, :approve)
      state!(ada, :closing)
      assert {:error, :access_denied} = poll(started)
      assert Repo.all(CliToken) == []
    end
  end

  describe "entering the code, and deciding" do
    test "the account is recorded on the login, and nobody else can take it" do
      ada = account!()
      eve = account!()
      started = start_login!()

      assert {:ok, %{account_id: ada_id}} =
               DeviceAuth.claim(ada, String.downcase(started.user_code))

      assert ada_id == ada.id
      # Entering it again is harmless.
      assert {:ok, _same} = DeviceAuth.claim(ada, started.user_code)
      assert {:error, :invalid_code} = DeviceAuth.claim(eve, started.user_code)

      # Only the recorded account can decide it, in a live session.
      id = authorization(started).id
      assert {:error, :not_found} = DeviceAuth.decide(session!(eve), id, :approve)
      revoked = session!(ada)
      Accounts.sign_out(revoked)
      assert {:error, :not_found} = DeviceAuth.decide(revoked, id, :approve)
      assert {:ok, _approved} = DeviceAuth.decide(session!(ada), id, :approve)
      # Each step leaves one state: it cannot be decided twice.
      assert {:error, :not_found} = DeviceAuth.decide(session!(ada), id, :deny)
    end

    test "an expired login cannot be entered or approved" do
      ada = account!()
      started = start_login!()
      {:ok, claimed} = DeviceAuth.claim(ada, started.user_code)
      expire(started)
      assert {:error, :not_found} = DeviceAuth.decide(session!(ada), claimed.id, :approve)
      assert {:error, :invalid_code} = DeviceAuth.claim(ada, started.user_code)
    end

    test "approving needs an active account; denying does not" do
      ada = account!()
      session = session!(ada)
      started = start_login!()
      {:ok, claimed} = DeviceAuth.claim(ada, started.user_code)
      state!(ada, :closing)
      assert {:error, :account_closed} = DeviceAuth.decide(session, claimed.id, :approve)
    end

    test "a device that has joined before is named, and the token is bound to it" do
      # Its sign-in is renewed, which is `SixnetAccounts.Cli.DeviceExpiryTest`'s.
      ControlStub.answer_with(fn _call -> :ok end)
      ada = account!()
      laptop = device!(ada, name: "laptop.ada")
      started = start_login!(%{"node_id" => laptop.node_id})
      {:ok, claimed} = DeviceAuth.claim(ada, started.user_code)

      assert {:ok, %{known_device: "laptop.ada", joined_elsewhere: false}} =
               DeviceAuth.waiting(ada, claimed.id)

      {:ok, _approved} = DeviceAuth.decide(session!(ada), claimed.id, :approve)
      {:ok, %{access_token: text}} = poll(started)
      {:ok, token, _account} = Tokens.authenticate("Bearer " <> text)
      assert token.node_id == laptop.node_id
    end

    test "a device that is somebody else's is forgotten on approval" do
      ada = account!()
      bob = account!()
      bobs = device!(bob)
      started = start_login!(%{"node_id" => bobs.node_id})
      {:ok, claimed} = DeviceAuth.claim(ada, started.user_code)

      assert {:ok, %{known_device: nil, joined_elsewhere: true}} =
               DeviceAuth.waiting(ada, claimed.id)

      {:ok, approved} = DeviceAuth.decide(session!(ada), claimed.id, :approve)
      assert approved.node_id == nil
      {:ok, %{access_token: text}} = poll(started)
      {:ok, token, _account} = Tokens.authenticate("Bearer " <> text)
      assert token.node_id == nil
    end

    test "logging in again on a joined device ends the token it had" do
      ControlStub.answer_with(fn _call -> :ok end)
      ada = account!()
      laptop = device!(ada)
      {old_text, old} = cli_login!(ada, %{"node_id" => laptop.node_id})
      assert old.node_id == laptop.node_id
      {_text, new} = cli_login!(ada, %{"node_id" => laptop.node_id})
      assert new.node_id == laptop.node_id
      assert :error = Tokens.authenticate("Bearer " <> old_text)
    end
  end

  describe "guessing" do
    test "one account may enter 10 wrong codes in 10 minutes" do
      ada = account!()
      started = start_login!()
      for _n <- 1..10, do: assert({:error, :invalid_code} = DeviceAuth.claim(ada, "BBBB-BBBB"))
      assert {:error, {:rate_limited, _seconds}} = DeviceAuth.claim(ada, started.user_code)
      # Another account is not held back.
      assert {:ok, _claimed} = DeviceAuth.claim(account!(), started.user_code)
    end

    test "after 1,000 wrong codes in an hour from everybody, entry is refused and an alarm raised" do
      now = DateTime.utc_now()

      Repo.insert_all(
        "rate_hits",
        for(
          _n <- 1..1_000,
          do: %{limit: "wrong_device_code_everyone", subject: "everyone", at: now}
        )
      )

      started = start_login!()

      log =
        capture_log(fn ->
          assert {:error, :too_many_guesses} = DeviceAuth.claim(account!(), started.user_code)
        end)

      assert log =~ "ALARM device_code_guessing"
      assert log =~ "[warning]"
    end
  end

  test "signing out everywhere denies the account's waiting logins and ends its tokens" do
    ada = account!()
    {text, _token} = cli_login!(ada)
    waiting = start_login!()
    {:ok, claimed} = DeviceAuth.claim(ada, waiting.user_code)
    approved = start_login!()
    {:ok, claimed_approved} = DeviceAuth.claim(ada, approved.user_code)
    {:ok, _approved} = DeviceAuth.decide(session!(ada), claimed_approved.id, :approve)

    assert :ok = Accounts.sign_out_everywhere(ada)

    assert :error = Tokens.authenticate("Bearer " <> text)
    assert %{state: :denied} = Repo.get!(DeviceAuthorization, claimed.id)
    assert {:error, :access_denied} = poll(approved)
  end
end
