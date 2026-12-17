defmodule SixnetAccounts.PasskeysTest do
  # Modifies application env in startup config tests.
  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Passkey
  alias SixnetAccounts.Accounts.Passkeys
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Accounts.WebauthnChallenge
  alias SixnetAccounts.SecretToken
  alias SixnetAccounts.WebAuthnAuthenticator

  defp new_browser_hash do
    {_token, hash} = SecretToken.new()
    hash
  end

  defp fresh_session!(email) do
    {:ok, %{account: account, session_token: token}} =
      Accounts.sign_in_with_link(link!(email), unique_caller())

    {account, Accounts.session(token)}
  end

  defp register_passkey!(session, opts \\ []) do
    browser = Keyword.get(opts, :browser, new_browser_hash())
    alg = Keyword.get(opts, :alg, :es256)
    name = Keyword.get(opts, :name, "Laptop")
    sign_count = Keyword.get(opts, :sign_count, 0)

    {:ok, options} = Passkeys.start_registration(session, browser)
    auth = WebAuthnAuthenticator.new(alg: alg)

    {auth, params} =
      WebAuthnAuthenticator.register(auth, options, name: name, sign_count: sign_count)

    {:ok, passkey} = Passkeys.finish_registration(session, browser, params, unique_caller())
    assert_receive {:email, _mail}, 1_000
    {auth, passkey}
  end

  describe "startup RP ID and origin validation" do
    setup do
      previous = Application.get_env(:sixnet_accounts, Passkeys)

      on_exit(fn ->
        if is_nil(previous) do
          Application.delete_env(:sixnet_accounts, Passkeys)
        else
          Application.put_env(:sixnet_accounts, Passkeys, previous)
        end
      end)

      :ok
    end

    test "accepts production and staging exact host RP IDs" do
      Application.put_env(:sixnet_accounts, Passkeys,
        origin: "https://account.6net.io",
        rp_id: "account.6net.io"
      )

      assert Passkeys.check!() == :ok

      Application.put_env(:sixnet_accounts, Passkeys,
        origin: "https://account.staging.6net.io",
        rp_id: "account.staging.6net.io"
      )

      assert Passkeys.check!() == :ok
    end

    test "forbids 6net.io as RP ID and forbids wider parent domains" do
      Application.put_env(:sixnet_accounts, Passkeys,
        origin: "https://account.6net.io",
        rp_id: "6net.io"
      )

      assert_raise ArgumentError, ~r/6net\.io/, fn -> Passkeys.check!() end

      Application.put_env(:sixnet_accounts, Passkeys,
        origin: "https://6net.io",
        rp_id: "6net.io"
      )

      assert_raise ArgumentError, ~r/6net\.io/, fn -> Passkeys.check!() end

      Application.put_env(:sixnet_accounts, Passkeys,
        origin: "https://account.example.com",
        rp_id: "example.com"
      )

      assert_raise ArgumentError, ~r/must match the origin host/, fn -> Passkeys.check!() end

      Application.put_env(:sixnet_accounts, Passkeys,
        origin: "https://account.6net.io/extra",
        rp_id: "account.6net.io"
      )

      assert_raise ArgumentError, ~r/malformed/, fn -> Passkeys.check!() end
    end
  end

  describe "registering a passkey" do
    test "supports ES256, EdDSA and RS256, requires discoverable UV, emails account" do
      {account, session} = fresh_session!("ada@example.com")

      for {alg, label} <- [{:es256, "ES256 Key"}, {:eddsa, "EdDSA Key"}, {:rs256, "RS256 Key"}] do
        browser = new_browser_hash()
        {:ok, options} = Passkeys.start_registration(session, browser)

        assert options["rp"]["id"] == "localhost"
        assert options["attestation"] == "none"
        assert options["authenticatorSelection"]["residentKey"] == "required"
        assert options["authenticatorSelection"]["requireResidentKey"] == true
        assert options["authenticatorSelection"]["userVerification"] == "required"
        assert Enum.map(options["pubKeyCredParams"], & &1["alg"]) == [-7, -8, -257]

        auth = WebAuthnAuthenticator.new(alg: alg)
        {auth, reg_params} = WebAuthnAuthenticator.register(auth, options, name: label)

        assert {:ok, passkey} =
                 Passkeys.finish_registration(session, browser, reg_params, unique_caller())

        assert passkey.name == label
        assert passkey.account_id == account.id

        assert_receive {:email, mail}, 1_000
        assert mail.to == [{"", "ada@example.com"}]
        assert mail.subject =~ "Passkey added"
        assert mail.text_body =~ label

        # Verify each registered key signs in cleanly.
        sign_in_browser = new_browser_hash()

        {:ok, auth_opts} =
          Passkeys.start_authentication(sign_in_browser, "account", unique_caller())

        assert_params = WebAuthnAuthenticator.authenticate(auth, auth_opts)

        assert {:ok, signed_in} =
                 Passkeys.finish_authentication(sign_in_browser, assert_params, unique_caller())

        assert signed_in.account.id == account.id
        assert signed_in.return_to == "account"
        assert %Session{method: "passkey"} = Accounts.session(signed_in.session_token)
      end

      assert length(Passkeys.list(account)) == 3
    end

    test "requires a fresh sign-in within the last 10 minutes on start and finish" do
      {_account, session} = fresh_session!("ada@example.com")
      browser = new_browser_hash()

      {:ok, options} = Passkeys.start_registration(session, browser)
      auth = WebAuthnAuthenticator.new()
      {_auth, params} = WebAuthnAuthenticator.register(auth, options)

      stale = age(session, [:authenticated_at], 10 * 60)
      assert Passkeys.start_registration(stale, browser) == {:error, :reauth_required}

      assert Passkeys.finish_registration(stale, browser, params, unique_caller()) ==
               {:error, :reauth_required}
    end

    test "refuses unsupported COSE algorithm, cross-origin, wrong origin, wrong RP ID, missing UP/UV, wrong type" do
      {_account, session} = fresh_session!("ada@example.com")

      cases = [
        {:es384, []},
        {:es256, [cross_origin: true]},
        {:es256, [origin: "https://evil.example"]},
        {:es256, [rp_id: "6net.io"]},
        {:es256, [rp_id: "evil.example"]},
        {:es256, [up: false]},
        {:es256, [uv: false]},
        {:es256, [type: "webauthn.get"]}
      ]

      for {alg, overrides} <- cases do
        browser = new_browser_hash()
        {:ok, options} = Passkeys.start_registration(session, browser)
        auth = WebAuthnAuthenticator.new(alg: alg)
        {_auth, params} = WebAuthnAuthenticator.register(auth, options, overrides)

        assert Passkeys.finish_registration(session, browser, params, unique_caller()) ==
                 {:error, :invalid_registration}
      end

      assert Repo.aggregate(Passkey, :count) == 0
    end

    test "refuses expired challenge, wrong browser, and replayed challenge" do
      {_account, session} = fresh_session!("ada@example.com")
      browser_a = new_browser_hash()
      browser_b = new_browser_hash()

      # Wrong browser.
      {:ok, opts1} = Passkeys.start_registration(session, browser_a)
      {_auth, params1} = WebAuthnAuthenticator.register(WebAuthnAuthenticator.new(), opts1)

      assert Passkeys.finish_registration(session, browser_b, params1, unique_caller()) ==
               {:error, :invalid_challenge}

      # Expired (> 5 minutes).
      [row] = Repo.all(WebauthnChallenge)
      assert DateTime.diff(row.expires_at, row.inserted_at, :second) in 299..300
      age(row, [:expires_at], 5 * 60 + 1)

      assert Passkeys.finish_registration(session, browser_a, params1, unique_caller()) ==
               {:error, :invalid_challenge}

      # Single-use: replay fails.
      {:ok, opts2} = Passkeys.start_registration(session, browser_a)
      {_auth, params2} = WebAuthnAuthenticator.register(WebAuthnAuthenticator.new(), opts2)

      assert {:ok, _} = Passkeys.finish_registration(session, browser_a, params2, unique_caller())

      assert Passkeys.finish_registration(session, browser_a, params2, unique_caller()) ==
               {:error, :invalid_challenge}
    end

    test "refuses a credential id already held by any account" do
      {_ada, ada_session} = fresh_session!("ada@example.com")
      {_bob, bob_session} = fresh_session!("bob@example.com")
      shared_cred_id = :crypto.strong_rand_bytes(32)

      browser_a = new_browser_hash()
      {:ok, opts_a} = Passkeys.start_registration(ada_session, browser_a)
      auth = WebAuthnAuthenticator.new(credential_id: shared_cred_id)
      {_auth, params_a} = WebAuthnAuthenticator.register(auth, opts_a)

      assert {:ok, _} =
               Passkeys.finish_registration(ada_session, browser_a, params_a, unique_caller())

      browser_b = new_browser_hash()
      {:ok, opts_b} = Passkeys.start_registration(bob_session, browser_b)
      {_auth, params_b} = WebAuthnAuthenticator.register(auth, opts_b)

      assert Passkeys.finish_registration(bob_session, browser_b, params_b, unique_caller()) ==
               {:error, :credential_already_registered}
    end

    test "enforces the 10-passkey limit and validates names" do
      {_ada, session} = fresh_session!("ada@example.com")

      for bad_name <- ["", "   ", String.duplicate("a", 65), "bad\nname"] do
        assert Passkeys.finish_registration(
                 session,
                 new_browser_hash(),
                 %{"name" => bad_name},
                 unique_caller()
               ) ==
                 {:error, :invalid_name}
      end

      for n <- 1..10 do
        register_passkey!(session, name: "Key #{n}")
      end

      assert Passkeys.start_registration(session, new_browser_hash()) == {:error, :passkey_limit}
    end
  end

  describe "signing in with a passkey" do
    test "refuses invalid signature, mismatched userHandle, wrong origin/RP ID/type, crossOrigin, missing UP/UV" do
      {_ada, ada_session} = fresh_session!("ada@example.com")
      {bob, _bob_session} = fresh_session!("bob@example.com")
      {auth, _passkey} = register_passkey!(ada_session)

      bad_cases = [
        [bad_signature: true],
        [user_handle: bob.webauthn_handle],
        [user_handle: ""],
        [origin: "https://evil.example"],
        [cross_origin: true],
        [rp_id: "6net.io"],
        [rp_id: "evil.example"],
        [type: "webauthn.create"],
        [up: false],
        [uv: false]
      ]

      for overrides <- bad_cases do
        browser = new_browser_hash()
        {:ok, opts} = Passkeys.start_authentication(browser, "home", unique_caller())
        params = WebAuthnAuthenticator.authenticate(auth, opts, overrides)

        assert Passkeys.finish_authentication(browser, params, unique_caller()) ==
                 {:error, :invalid_passkey}
      end
    end

    test "refuses sign-in for a closed account" do
      {ada, ada_session} = fresh_session!("ada@example.com")
      {auth, _passkey} = register_passkey!(ada_session)
      state!(ada, :closed)

      browser = new_browser_hash()
      {:ok, opts} = Passkeys.start_authentication(browser, "home", unique_caller())
      params = WebAuthnAuthenticator.authenticate(auth, opts)

      assert Passkeys.finish_authentication(browser, params, unique_caller()) ==
               {:error, :account_closed}
    end
  end

  describe "sign-count rules and clone detection" do
    test "accepts 0 -> 0 for synced passkeys and strictly rising counts" do
      {_ada, session} = fresh_session!("ada@example.com")
      {auth, passkey} = register_passkey!(session, sign_count: 0)

      # Zero both times accepted repeatedly.
      for _n <- 1..2 do
        browser = new_browser_hash()
        {:ok, opts} = Passkeys.start_authentication(browser, "home", unique_caller())
        params = WebAuthnAuthenticator.authenticate(auth, opts, sign_count: 0)
        assert {:ok, _} = Passkeys.finish_authentication(browser, params, unique_caller())
      end

      assert Repo.reload!(passkey).sign_count == 0

      # Rising counts accepted and stored.
      for count <- [1, 5] do
        browser = new_browser_hash()
        {:ok, opts} = Passkeys.start_authentication(browser, "home", unique_caller())
        params = WebAuthnAuthenticator.authenticate(auth, opts, sign_count: count)
        assert {:ok, _} = Passkeys.finish_authentication(browser, params, unique_caller())
        assert Repo.reload!(passkey).sign_count == count
      end
    end

    test "refuses non-rising count, emails account, allows honest retry, and suspends on 3rd refusal in 24h" do
      {_ada, session} = fresh_session!("ada@example.com")
      {auth, passkey} = register_passkey!(session, name: "YubiKey", sign_count: 5)

      # Invalid signature with low count must NOT trigger counter failure or suspend!
      for _n <- 1..4 do
        browser = new_browser_hash()
        {:ok, opts} = Passkeys.start_authentication(browser, "home", unique_caller())

        params =
          WebAuthnAuthenticator.authenticate(auth, opts, sign_count: 1, bad_signature: true)

        assert Passkeys.finish_authentication(browser, params, unique_caller()) ==
                 {:error, :invalid_passkey}
      end

      assert Repo.reload!(passkey).counter_failures == 0
      assert Repo.reload!(passkey).suspended_at == nil

      # 1st regression (5 -> 5): refused and emailed, key still works on honest retry (5 -> 6).
      browser = new_browser_hash()
      {:ok, opts1} = Passkeys.start_authentication(browser, "home", unique_caller())
      params1 = WebAuthnAuthenticator.authenticate(auth, opts1, sign_count: 5)

      assert Passkeys.finish_authentication(browser, params1, unique_caller()) ==
               {:error, :sign_count_mismatch}

      assert_receive {:email, mail1}, 1_000
      assert mail1.subject =~ "Passkey sign-in refused"
      assert Repo.reload!(passkey).counter_failures == 1
      assert Repo.reload!(passkey).suspended_at == nil

      # Honest retry with higher count (6) succeeds!
      {:ok, opts_retry} = Passkeys.start_authentication(browser, "home", unique_caller())
      params_retry = WebAuthnAuthenticator.authenticate(auth, opts_retry, sign_count: 6)
      assert {:ok, _} = Passkeys.finish_authentication(browser, params_retry, unique_caller())
      assert Repo.reload!(passkey).sign_count == 6

      # 2nd regression (6 -> 0): refused and emailed, still not suspended.
      {:ok, opts2} = Passkeys.start_authentication(browser, "home", unique_caller())
      params2 = WebAuthnAuthenticator.authenticate(auth, opts2, sign_count: 0)

      assert Passkeys.finish_authentication(browser, params2, unique_caller()) ==
               {:error, :sign_count_mismatch}

      assert_receive {:email, mail2}, 1_000
      assert mail2.subject =~ "Passkey sign-in refused"
      assert Repo.reload!(passkey).counter_failures == 2
      assert Repo.reload!(passkey).suspended_at == nil

      # 3rd regression in 24h (6 -> 4): suspends the passkey and emails account!
      {:ok, opts3} = Passkeys.start_authentication(browser, "home", unique_caller())
      params3 = WebAuthnAuthenticator.authenticate(auth, opts3, sign_count: 4)

      assert Passkeys.finish_authentication(browser, params3, unique_caller()) ==
               {:error, :passkey_suspended}

      assert_receive {:email, mail3}, 1_000
      assert mail3.subject =~ "Passkey suspended"
      reloaded = Repo.reload!(passkey)
      assert reloaded.counter_failures == 3
      assert reloaded.suspended_at != nil

      # Subsequent sign-in even with a much higher count (100) is refused while suspended.
      {:ok, opts4} = Passkeys.start_authentication(browser, "home", unique_caller())
      params4 = WebAuthnAuthenticator.authenticate(auth, opts4, sign_count: 100)

      assert Passkeys.finish_authentication(browser, params4, unique_caller()) ==
               {:error, :passkey_suspended}
    end

    test "counter failures older than 24 hours age out of the suspension window" do
      {_ada, session} = fresh_session!("ada@example.com")
      {auth, passkey} = register_passkey!(session, sign_count: 10)
      old_at = DateTime.add(DateTime.utc_now(), -25, :hour)

      passkey
      |> Ecto.Changeset.change(counter_failures: 2, counter_failure_ats: [old_at, old_at])
      |> Repo.update!()

      browser = new_browser_hash()
      {:ok, opts} = Passkeys.start_authentication(browser, "home", unique_caller())
      params = WebAuthnAuthenticator.authenticate(auth, opts, sign_count: 9)

      assert Passkeys.finish_authentication(browser, params, unique_caller()) ==
               {:error, :sign_count_mismatch}

      reloaded = Repo.reload!(passkey)
      assert reloaded.counter_failures == 1
      assert reloaded.suspended_at == nil
    end
  end

  describe "removing a passkey and pruning" do
    test "requires fresh auth, deletes only own passkey, and emails account" do
      {ada, ada_session} = fresh_session!("ada@example.com")
      {_bob, bob_session} = fresh_session!("bob@example.com")
      {_auth, passkey} = register_passkey!(ada_session, name: "Office Key")

      # Bob cannot remove Ada's passkey.
      assert Passkeys.remove(bob_session, passkey.id) == {:error, :not_found}
      assert Passkeys.remove(ada_session, "not-a-uuid") == {:error, :not_found}

      # Stale session cannot remove.
      stale = age(ada_session, [:authenticated_at], 10 * 60)
      assert Passkeys.remove(stale, passkey.id) == {:error, :reauth_required}

      # Fresh session removes and emails.
      {_ada, fresh} = fresh_session!("ada@example.com")
      assert Passkeys.remove(fresh, passkey.id) == :ok
      assert Passkeys.list(ada) == []

      assert_receive {:email, mail}, 1_000
      assert mail.to == [{"", "ada@example.com"}]
      assert mail.subject =~ "Passkey removed"
      assert mail.text_body =~ "Office Key"
    end

    test "prune deletes expired WebAuthn challenges and keeps unexpired ones" do
      browser = new_browser_hash()
      {:ok, _} = Passkeys.start_authentication(browser, "home", unique_caller())
      {:ok, _} = Passkeys.start_authentication(browser, "home", unique_caller())

      [first, _second] = Repo.all(from(c in WebauthnChallenge, order_by: c.inserted_at))
      age(first, [:expires_at], 6 * 60)

      Accounts.prune()
      assert Repo.aggregate(WebauthnChallenge, :count) == 1
    end

    test "rate-limits failed passkey sign-in attempts at 30/hour" do
      caller = unique_caller()
      browser = new_browser_hash()

      for _n <- 1..30 do
        assert Passkeys.finish_authentication(browser, %{}, caller) == {:error, :invalid_passkey}
      end

      assert {:error, {:rate_limited, seconds}} =
               Passkeys.finish_authentication(browser, %{}, caller)

      assert seconds > 0
    end
  end
end
