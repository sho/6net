defmodule SixnetAccounts.GitHubTest do
  # Modifies application env for GitHub client configuration.
  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.GitHub
  alias SixnetAccounts.Accounts.GitHub.Client
  alias SixnetAccounts.Accounts.GitHubIdentity
  alias SixnetAccounts.Accounts.OAuthState
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.GitHubStub
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.SecretToken

  @redirect_uri "http://localhost/auth/github/callback"

  defp new_browser_hash do
    {_token, hash} = SecretToken.new()
    hash
  end

  defp fresh_session!(email) do
    {:ok, %{account: account, session_token: token}} =
      Accounts.sign_in_with_link(link!(email), unique_caller())

    {account, Accounts.session(token)}
  end

  describe "startup configuration validation" do
    setup do
      previous = Application.get_env(:sixnet_accounts, Client)

      on_exit(fn ->
        if is_nil(previous) do
          Application.delete_env(:sixnet_accounts, Client)
        else
          Application.put_env(:sixnet_accounts, Client, previous)
        end
      end)

      :ok
    end

    test "is cleanly disabled when both client id and secret are unset" do
      Application.put_env(:sixnet_accounts, Client, client_id: nil, client_secret: nil)
      assert GitHub.check!() == :ok
      refute GitHub.enabled?()

      Application.put_env(:sixnet_accounts, Client, client_id: "", client_secret: "")
      assert GitHub.check!() == :ok
      refute GitHub.enabled?()
    end

    test "fails closed when half-configured without repeating the secret" do
      Application.put_env(:sixnet_accounts, Client, client_id: "only-id", client_secret: nil)
      assert_raise ArgumentError, ~r/GITHUB_CLIENT_SECRET/, fn -> GitHub.check!() end

      Application.put_env(:sixnet_accounts, Client,
        client_id: nil,
        client_secret: "hunter2-secret-value"
      )

      error = assert_raise ArgumentError, ~r/GITHUB_CLIENT_ID/, fn -> GitHub.check!() end
      refute error.message =~ "hunter2"
    end

    test "fails closed when malformed without repeating the secret" do
      Application.put_env(:sixnet_accounts, Client,
        client_id: "bad id with spaces",
        client_secret: "hunter2-secret-value"
      )

      error = assert_raise ArgumentError, ~r/GITHUB_CLIENT_ID/, fn -> GitHub.check!() end
      refute error.message =~ "hunter2"

      Application.put_env(:sixnet_accounts, Client,
        client_id: "valid-id",
        client_secret: "bad\nsecret"
      )

      error = assert_raise ArgumentError, ~r/GITHUB_CLIENT_SECRET/, fn -> GitHub.check!() end
      refute error.message =~ "bad\nsecret"

      Application.put_env(:sixnet_accounts, Client,
        client_id: "valid-id",
        client_secret: "valid-secret",
        oauth_url: "http://insecure.example.com",
        api_url: "https://api.github.com",
        plug: nil
      )

      assert_raise ArgumentError, ~r/GitHub OAuth URL/, fn -> GitHub.check!() end
    end
  end

  describe "signing in with GitHub" do
    setup do
      GitHubStub.enable!()
      :ok
    end

    test "Rule 2: new verified primary email creates account, personal org, identity and session in one tx" do
      browser = new_browser_hash()
      {:ok, url} = GitHub.start_sign_in(browser, "account", @redirect_uri)
      params = GitHubStub.authorize_params(url)

      assert params["scope"] == "user:email"
      assert params["code_challenge_method"] == "S256"
      assert params["redirect_uri"] == @redirect_uri

      GitHubStub.stub!(
        user_id: 99_001,
        expected_challenge: params["code_challenge"],
        expected_redirect_uri: @redirect_uri,
        emails: [
          %{"email" => "other@example.com", "primary" => false, "verified" => true},
          %{"email" => "Ada.GH@Example.com", "primary" => true, "verified" => true}
        ]
      )

      assert {:ok, {:signed_in, signed_in}} =
               GitHub.handle_callback(
                 %{"state" => params["state"], "code" => "good-code"},
                 browser,
                 nil,
                 @redirect_uri,
                 unique_caller()
               )

      assert signed_in.account.email == "ada.gh@example.com"
      assert is_binary(signed_in.account.webauthn_handle)
      assert byte_size(signed_in.account.webauthn_handle) == 32
      assert signed_in.return_to == "account"
      assert %Session{method: "github"} = Accounts.session(signed_in.session_token)
      assert Orgs.personal(signed_in.account)
      assert %GitHubIdentity{github_user_id: 99_001} = GitHub.identity(signed_in.account)
      assert Repo.aggregate(OAuthState, :count) == 0
    end

    test "Rule 1: connected GitHub id signs in directly without reading GitHub emails" do
      {account, session} = fresh_session!("ada@example.com")
      browser = new_browser_hash()

      {:ok, connect_url} = GitHub.start_connect(session, browser, @redirect_uri)
      connect_state = GitHubStub.authorize_params(connect_url)["state"]
      GitHubStub.stub!(user_id: 77_001, forbid_emails: true)

      assert {:ok, {:connected, _}} =
               GitHub.handle_callback(
                 %{"state" => connect_state, "code" => "c1"},
                 browser,
                 session,
                 @redirect_uri,
                 unique_caller()
               )

      # Sign in again later: even if GitHub primary email changed, /user/emails is never read.
      sign_in_browser = new_browser_hash()
      {:ok, url} = GitHub.start_sign_in(sign_in_browser, "home", @redirect_uri)
      state = GitHubStub.authorize_params(url)["state"]
      GitHubStub.stub!(user_id: 77_001, forbid_emails: true)

      assert {:ok, {:signed_in, signed_in}} =
               GitHub.handle_callback(
                 %{"state" => state, "code" => "c2"},
                 sign_in_browser,
                 nil,
                 @redirect_uri,
                 unique_caller()
               )

      assert signed_in.account.id == account.id
      assert signed_in.account.email == "ada@example.com"
      assert %Session{method: "github"} = Accounts.session(signed_in.session_token)
    end

    test "Rule 1: connected GitHub id for a closing or closed account is refused without reading emails" do
      account = account!("ada@example.com")
      Repo.insert!(%GitHubIdentity{account_id: account.id, github_user_id: 77_002})

      for closed_state <- [:closing, :closed] do
        state!(account, closed_state)
        browser = new_browser_hash()
        {:ok, url} = GitHub.start_sign_in(browser, "home", @redirect_uri)
        state = GitHubStub.authorize_params(url)["state"]
        GitHubStub.stub!(user_id: 77_002, forbid_emails: true)

        assert GitHub.handle_callback(
                 %{"state" => state, "code" => "c"},
                 browser,
                 nil,
                 @redirect_uri,
                 unique_caller()
               ) == {:error, :account_closed}
      end

      assert Repo.aggregate(Session, :count) == 1
    end

    test "Rule 3 (anti-takeover): verified email matching an existing unlinked account NEVER auto-links" do
      existing = account!("victim@example.com")
      browser = new_browser_hash()
      {:ok, url} = GitHub.start_sign_in(browser, "home", @redirect_uri)
      state = GitHubStub.authorize_params(url)["state"]

      GitHubStub.stub!(
        user_id: 88_001,
        emails: [%{"email" => "VICTIM@Example.com", "primary" => true, "verified" => true}]
      )

      assert GitHub.handle_callback(
               %{"state" => state, "code" => "c"},
               browser,
               nil,
               @redirect_uri,
               unique_caller()
             ) == {:error, :email_already_registered}

      assert GitHub.identity(existing) == nil
      assert Repo.aggregate(GitHubIdentity, :count) == 0
      assert Repo.aggregate(Account, :count) == 1
      assert Repo.aggregate(Session, :count) == 1
    end

    test "Rule 3: disabled account holding the email is also refused" do
      disabled = account!("disabled@example.com")
      state!(disabled, :closed)

      browser = new_browser_hash()
      {:ok, url} = GitHub.start_sign_in(browser, "home", @redirect_uri)
      state = GitHubStub.authorize_params(url)["state"]

      GitHubStub.stub!(
        user_id: 88_002,
        emails: [%{"email" => "disabled@example.com", "primary" => true, "verified" => true}]
      )

      assert GitHub.handle_callback(
               %{"state" => state, "code" => "c"},
               browser,
               nil,
               @redirect_uri,
               unique_caller()
             ) == {:error, :email_already_registered}

      assert Repo.aggregate(GitHubIdentity, :count) == 0
      assert Repo.aggregate(Account, :count) == 1
    end

    test "Rule 4: unverified primary email is refused identically whether or not an account holds it" do
      account!("taken@example.com")

      for {email, gh_id} <- [{"taken@example.com", 66_001}, {"free@example.com", 66_002}] do
        browser = new_browser_hash()
        {:ok, url} = GitHub.start_sign_in(browser, "home", @redirect_uri)
        state = GitHubStub.authorize_params(url)["state"]

        GitHubStub.stub!(
          user_id: gh_id,
          emails: [
            %{"email" => email, "primary" => true, "verified" => false},
            %{"email" => "secondary@example.com", "primary" => false, "verified" => true}
          ]
        )

        assert GitHub.handle_callback(
                 %{"state" => state, "code" => "c"},
                 browser,
                 nil,
                 @redirect_uri,
                 unique_caller()
               ) == {:error, :unverified_email}
      end

      assert Repo.aggregate(GitHubIdentity, :count) == 0
      assert Repo.aggregate(Account, :count) == 1
    end

    test "deleted account whose email and GitHub identity were erased allows signing up anew" do
      old = account!("reborn@example.com")
      old |> Ecto.Changeset.change(state: :closed, email: nil, label: nil) |> Repo.update!()

      browser = new_browser_hash()
      {:ok, url} = GitHub.start_sign_in(browser, "home", @redirect_uri)
      state = GitHubStub.authorize_params(url)["state"]

      GitHubStub.stub!(
        user_id: 55_001,
        emails: [%{"email" => "reborn@example.com", "primary" => true, "verified" => true}]
      )

      assert {:ok, {:signed_in, signed_in}} =
               GitHub.handle_callback(
                 %{"state" => state, "code" => "c"},
                 browser,
                 nil,
                 @redirect_uri,
                 unique_caller()
               )

      assert signed_in.account.id != old.id
      assert signed_in.account.email == "reborn@example.com"
    end

    test "state is single-use, tied to one browser, and expires after 10 minutes" do
      browser_a = new_browser_hash()
      browser_b = new_browser_hash()
      {:ok, url} = GitHub.start_sign_in(browser_a, "home", @redirect_uri)
      state = GitHubStub.authorize_params(url)["state"]

      # Wrong browser fails and cannot hijack state.
      assert GitHub.handle_callback(
               %{"state" => state, "code" => "c"},
               browser_b,
               nil,
               @redirect_uri,
               unique_caller()
             ) == {:error, :invalid_state}

      # Expired state fails.
      [row] = Repo.all(OAuthState)
      assert DateTime.diff(row.expires_at, row.inserted_at, :second) in 599..600
      age(row, [:expires_at], 10 * 60 + 1)

      assert GitHub.handle_callback(
               %{"state" => state, "code" => "c"},
               browser_a,
               nil,
               @redirect_uri,
               unique_caller()
             ) == {:error, :invalid_state}
    end

    test "failed OAuth attempts count toward the 30/hour caller rate limit" do
      caller = unique_caller()
      browser = new_browser_hash()

      for _n <- 1..30 do
        assert GitHub.handle_callback(
                 %{"state" => "bogus", "code" => "c"},
                 browser,
                 nil,
                 @redirect_uri,
                 caller
               ) == {:error, :invalid_state}
      end

      assert {:error, {:rate_limited, seconds}} =
               GitHub.handle_callback(
                 %{"state" => "bogus", "code" => "c"},
                 browser,
                 nil,
                 @redirect_uri,
                 caller
               )

      assert seconds > 0
    end
  end

  describe "explicit connecting and disconnecting" do
    setup do
      GitHubStub.enable!()
      :ok
    end

    test "connect requires fresh sign-in (< 10 min) and emails the account" do
      {account, session} = fresh_session!("ada@example.com")
      browser = new_browser_hash()

      stale = age(session, [:authenticated_at], 10 * 60)
      assert GitHub.start_connect(stale, browser, @redirect_uri) == {:error, :reauth_required}

      {_account, fresh} = fresh_session!("ada@example.com")
      {:ok, url} = GitHub.start_connect(fresh, browser, @redirect_uri)
      state = GitHubStub.authorize_params(url)["state"]
      GitHubStub.stub!(user_id: 12_345, forbid_emails: true)

      assert {:ok, {:connected, connected}} =
               GitHub.handle_callback(
                 %{"state" => state, "code" => "c"},
                 browser,
                 fresh,
                 @redirect_uri,
                 unique_caller()
               )

      assert connected.id == account.id
      assert %GitHubIdentity{github_user_id: 12_345} = GitHub.identity(account)

      assert_receive {:email, mail}, 1_000
      assert mail.to == [{"", "ada@example.com"}]
      assert mail.subject =~ "GitHub connected"
    end

    test "connect callback is refused if session changed, was revoked, or account closed" do
      {account, session1} = fresh_session!("ada@example.com")
      {_account, session2} = fresh_session!("ada@example.com")
      browser = new_browser_hash()

      # Different session in callback.
      {:ok, url1} = GitHub.start_connect(session1, browser, @redirect_uri)
      state1 = GitHubStub.authorize_params(url1)["state"]

      assert GitHub.handle_callback(
               %{"state" => state1, "code" => "c"},
               browser,
               session2,
               @redirect_uri,
               unique_caller()
             ) == {:error, :session_mismatch}

      # Revoked session before callback finishes.
      {:ok, url2} = GitHub.start_connect(session1, browser, @redirect_uri)
      state2 = GitHubStub.authorize_params(url2)["state"]
      Accounts.sign_out(session1)
      GitHubStub.stub!(user_id: 12_346, forbid_emails: true)

      assert GitHub.handle_callback(
               %{"state" => state2, "code" => "c"},
               browser,
               session1,
               @redirect_uri,
               unique_caller()
             ) == {:error, :session_mismatch}

      # Account closing before callback finishes.
      {:ok, url3} = GitHub.start_connect(session2, browser, @redirect_uri)
      state3 = GitHubStub.authorize_params(url3)["state"]
      state!(account, :closing)
      GitHubStub.stub!(user_id: 12_347, forbid_emails: true)

      assert GitHub.handle_callback(
               %{"state" => state3, "code" => "c"},
               browser,
               session2,
               @redirect_uri,
               unique_caller()
             ) == {:error, :account_closed}

      assert Repo.aggregate(GitHubIdentity, :count) == 0
    end

    test "connect never moves a GitHub id from another account or replaces an existing connection" do
      {ada, ada_session} = fresh_session!("ada@example.com")
      {bob, bob_session} = fresh_session!("bob@example.com")
      Repo.insert!(%GitHubIdentity{account_id: ada.id, github_user_id: 33_001})

      # Bob tries to connect Ada's GitHub id.
      browser = new_browser_hash()
      {:ok, url1} = GitHub.start_connect(bob_session, browser, @redirect_uri)
      state1 = GitHubStub.authorize_params(url1)["state"]
      GitHubStub.stub!(user_id: 33_001, forbid_emails: true)

      assert GitHub.handle_callback(
               %{"state" => state1, "code" => "c"},
               browser,
               bob_session,
               @redirect_uri,
               unique_caller()
             ) == {:error, :github_already_linked}

      assert GitHub.identity(ada).github_user_id == 33_001
      assert GitHub.identity(bob) == nil

      # Ada tries to connect a second GitHub id.
      {:ok, url2} = GitHub.start_connect(ada_session, browser, @redirect_uri)
      state2 = GitHubStub.authorize_params(url2)["state"]
      GitHubStub.stub!(user_id: 33_002, forbid_emails: true)

      assert GitHub.handle_callback(
               %{"state" => state2, "code" => "c"},
               browser,
               ada_session,
               @redirect_uri,
               unique_caller()
             ) == {:error, :account_already_linked}

      assert GitHub.identity(ada).github_user_id == 33_001
    end

    test "disconnect requires fresh auth, ends GitHub sessions only, emails account, and restores Rule 3" do
      {ada, email_session} = fresh_session!("ada@example.com")
      Repo.insert!(%GitHubIdentity{account_id: ada.id, github_user_id: 44_001})

      # Start a GitHub session alongside the email session.
      browser = new_browser_hash()
      {:ok, url} = GitHub.start_sign_in(browser, "home", @redirect_uri)
      state = GitHubStub.authorize_params(url)["state"]
      GitHubStub.stub!(user_id: 44_001, forbid_emails: true)

      {:ok, {:signed_in, %{session_token: gh_token}}} =
        GitHub.handle_callback(
          %{"state" => state, "code" => "c"},
          browser,
          nil,
          @redirect_uri,
          unique_caller()
        )

      assert Accounts.session(gh_token) != nil

      # Stale session cannot disconnect.
      stale = age(email_session, [:authenticated_at], 10 * 60)
      assert GitHub.disconnect(stale) == {:error, :reauth_required}

      # Fresh email session disconnects cleanly.
      {_ada, fresh_email} = fresh_session!("ada@example.com")
      assert GitHub.disconnect(fresh_email) == {:ok, %{current_session_revoked: false}}
      assert GitHub.identity(ada) == nil
      assert Accounts.session(gh_token) == nil
      assert Accounts.live_session?(fresh_email.id, ada.id)

      assert_receive {:email, mail}, 1_000
      assert mail.to == [{"", "ada@example.com"}]
      assert mail.subject =~ "GitHub disconnected"

      # Trying to sign in with that GitHub id again now hits Rule 3.
      {:ok, url2} = GitHub.start_sign_in(browser, "home", @redirect_uri)
      state2 = GitHubStub.authorize_params(url2)["state"]

      GitHubStub.stub!(
        user_id: 44_001,
        emails: [%{"email" => "ada@example.com", "primary" => true, "verified" => true}]
      )

      assert GitHub.handle_callback(
               %{"state" => state2, "code" => "c"},
               browser,
               nil,
               @redirect_uri,
               unique_caller()
             ) == {:error, :email_already_registered}
    end
  end

  test "prune removes expired OAuth states and keeps live ones" do
    GitHubStub.enable!()
    browser = new_browser_hash()
    {:ok, _} = GitHub.start_sign_in(browser, "home", @redirect_uri)
    {:ok, _} = GitHub.start_sign_in(browser, "home", @redirect_uri)
    [first, _second] = Repo.all(from(s in OAuthState, order_by: s.inserted_at))
    age(first, [:expires_at], 11 * 60)

    Accounts.prune()
    assert Repo.aggregate(OAuthState, :count) == 1
  end
end
