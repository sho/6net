defmodule SixnetAccounts.AccountsTest do
  use SixnetAccounts.DataCase, async: true

  import ExUnit.CaptureLog

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.EmailToken
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.RateLimit

  describe "a sign-in link" do
    test "makes an account the first time, and signs in to it after that" do
      ControlStub.expect_silence()

      {:ok, first} = Accounts.sign_in_with_link(link!("Ada.L@Example.com"), "x")
      {:ok, second} = Accounts.sign_in_with_link(link!("ada.l@example.com"), "x")

      assert first.account.email == "ada.l@example.com"
      assert first.account.label == "ada.l"
      assert first.account.id == second.account.id
      assert first.session_token != second.session_token
      assert Repo.aggregate(Account, :count) == 1
    end

    test "makes the personal organisation with the account, and asks the control API for nothing" do
      ControlStub.expect_silence()
      account = account!("ada@example.com")
      org = Orgs.personal(account)

      assert %{name: "Ada", personal: true, network_requested_at: nil, prefix: nil} = org
      assert org.slug =~ ~r/\Aada-[a-z0-9]{5}\z/
      assert [%{role: :owner, account_id: owner, org_id: in_org}] = Repo.all(Membership)
      assert {owner, in_org} == {account.id, org.id}
      assert Orgs.network_status(org) == :none
      assert Repo.aggregate(Command, :count) == 0
      assert Repo.aggregate("network_days", :count) == 0
    end

    test "gives an address that holds marks or is long a name that is allowed" do
      for local <- ["a/b", String.duplicate("z", 64), "ünal", "!#$%&'*+/=?^_`{|}~.-"] do
        org = Orgs.personal(account!(local <> "@example.com"))
        refute org.name =~ ~r/[\/:\n\r]/
        assert String.length(org.name) <= 64
      end
    end

    test "works once" do
      token = link!(unique_email())
      assert {:ok, _signed_in} = Accounts.sign_in_with_link(token, "x")
      assert Accounts.sign_in_with_link(token, "x") == {:error, :invalid_link}
      assert Repo.aggregate(Session, :count) == 1
    end

    test "works for 15 minutes" do
      token = link!(unique_email())
      assert [row] = Repo.all(EmailToken)
      assert DateTime.diff(row.expires_at, row.inserted_at, :second) in 899..900

      age(row, [:expires_at], 15 * 60)
      assert Accounts.sign_in_with_link(token, "x") == {:error, :invalid_link}
      assert Repo.aggregate(Account, :count) == 0
    end

    test "stops working when another is asked for" do
      old = link!("ada@example.com")
      new = link!("ADA@example.com")
      assert Accounts.sign_in_with_link(old, "x") == {:error, :invalid_link}
      assert {:ok, _signed_in} = Accounts.sign_in_with_link(new, "x")
    end

    test "is stored only as a hash" do
      token = link!(unique_email())
      [row] = Repo.all(EmailToken)
      {:ok, bytes} = Base.url_decode64(token, padding: false)

      assert byte_size(bytes) == 32
      assert row.token_hash == :crypto.hash(:sha256, bytes)
      %{rows: [[text]]} = Repo.query!("SELECT t::text FROM email_tokens t")
      refute text =~ token
      refute inspect(row) =~ inspect(row.token_hash)
    end

    test "of a closed account signs nobody in, and makes no other account" do
      account = account!("ada@example.com")

      for state <- [:closing, :closed] do
        state!(account, state)
        token = link!("ada@example.com")
        assert Accounts.sign_in_with_link(token, "x") == {:error, :account_closed}
        assert Accounts.sign_in_with_link(token, "x") == {:error, :invalid_link}
      end

      assert Repo.aggregate(Account, :count) == 1
      assert Repo.aggregate(Session, :count) == 1
    end

    test "that could not be sent is logged without the address or the link" do
      Swoosh.Adapters.Test.fail_next_delivery({:permanent_failure, "ada@example.com refused"})

      log =
        capture_log(fn ->
          assert Accounts.request_link("ada@example.com", "home", "x") == :ok

          for pid <- Task.Supervisor.children(SixnetAccounts.TaskSupervisor) do
            ref = Process.monitor(pid)
            assert_receive {:DOWN, ^ref, _, _, _}, 1_000
          end
        end)

      assert log =~ "a sign-in mail was not sent"
      refute log =~ "ada@example.com"
      refute log =~ "#t="
    end

    test "nonsense in its place is refused" do
      for token <- [nil, "", "x", %{}, String.duplicate("a", 10_000)] do
        assert Accounts.sign_in_with_link(token, unique_caller()) == {:error, :invalid_link}
      end
    end
  end

  describe "limits" do
    test "an address is sent five mails an hour, whoever asks" do
      for _n <- 1..5,
          do: assert(Accounts.request_link("ada@example.com", "home", unique_caller()) == :ok)

      assert {:error, {:rate_limited, seconds}} =
               Accounts.request_link("Ada@example.com", "home", unique_caller())

      assert seconds in 3_500..3_600
      assert Accounts.request_link("bob@example.com", "home", unique_caller()) == :ok

      Repo.update_all("rate_hits", set: [at: DateTime.add(DateTime.utc_now(), -3_601)])
      assert Accounts.request_link("ada@example.com", "home", unique_caller()) == :ok
    end

    test "the hour slides: there is room again when the oldest is an hour old" do
      for _n <- 1..5, do: RateLimit.hit(:sign_in_mail_to_address, "a")
      [oldest | _rest] = Repo.all(from(h in "rate_hits", select: h.id, order_by: h.id))
      at = DateTime.add(DateTime.utc_now(), -3_590)
      Repo.update_all(from(h in "rate_hits", where: h.id == ^oldest), set: [at: at])

      assert {:error, {:rate_limited, seconds}} = RateLimit.hit(:sign_in_mail_to_address, "a")
      assert seconds in 8..10
      # What was refused did not count.
      assert Repo.aggregate("rate_hits", :count) == 5
    end

    test "a caller may ask for twenty mails an hour" do
      for _n <- 1..20,
          do: assert(Accounts.request_link(unique_email(), "home", "one caller") == :ok)

      assert {:error, {:rate_limited, _s}} =
               Accounts.request_link(unique_email(), "home", "one caller")

      assert Accounts.request_link(unique_email(), "home", "another") == :ok
    end

    test "a caller may fail thirty times an hour, and then a good link is refused and kept" do
      for _n <- 1..30,
          do: assert(Accounts.sign_in_with_link("nonsense", "guesser") == {:error, :invalid_link})

      token = link!(unique_email())
      assert {:error, {:rate_limited, _seconds}} = Accounts.sign_in_with_link(token, "guesser")
      assert {:ok, _signed_in} = Accounts.sign_in_with_link(token, "somebody else")
    end

    test "are pruned once no limit looks back to them" do
      RateLimit.hit(:sign_in_mail_to_address, "a")
      Repo.update_all("rate_hits", set: [at: DateTime.add(DateTime.utc_now(), -3_700)])
      RateLimit.hit(:sign_in_mail_to_address, "a")
      assert RateLimit.prune() == 1
      assert Repo.aggregate("rate_hits", :count) == 1
    end
  end

  describe "a session" do
    setup do
      {:ok, signed_in} = Accounts.sign_in_with_link(link!(unique_email()), "x")
      %{token: signed_in.session_token, account: signed_in.account}
    end

    test "is found by its token and by nothing else", %{token: token, account: account} do
      assert %Session{method: "email"} = session = Accounts.session(token)
      assert session.account.id == account.id

      for other <- [nil, "", "x", Base.url_encode64(session.token_hash, padding: false)] do
        assert Accounts.session(other) == nil
      end
    end

    test "ends after 14 days unused", %{token: token} do
      session = Accounts.session(token)
      age(session, [:last_used_at], 14 * 86_400 - 60)
      assert %Session{} = Accounts.session(token)
      # That use counted.
      assert DateTime.diff(DateTime.utc_now(), Repo.reload!(session).last_used_at) < 5

      age(session, [:last_used_at], 14 * 86_400)
      assert Accounts.session(token) == nil
    end

    test "ends after 60 days however much it is used", %{token: token} do
      session = Accounts.session(token)
      assert DateTime.diff(session.expires_at, session.authenticated_at, :day) == 60
      age(session, [:expires_at], 60 * 86_400)
      assert Accounts.session(token) == nil
    end

    test "ends when it is signed out, and no other does", %{token: token, account: account} do
      {:ok, other} = Accounts.sign_in_with_link(link!(account.email), "x")
      Accounts.sign_out(Accounts.session(token))
      assert Accounts.session(token) == nil
      assert Accounts.session(other.session_token)
    end

    test "ends with every other when signed out everywhere", %{token: token, account: account} do
      {:ok, other} = Accounts.sign_in_with_link(link!(account.email), "x")
      {:ok, bob} = Accounts.sign_in_with_link(link!(unique_email()), "x")
      assert length(Accounts.sessions(account)) == 2

      Accounts.sign_out_everywhere(account)
      assert Accounts.session(token) == nil
      assert Accounts.session(other.session_token) == nil
      assert Accounts.sessions(account) == []
      assert Accounts.session(bob.session_token)
    end

    test "is worth nothing once the account is closing", %{token: token, account: account} do
      state!(account, :closing)
      assert Accounts.session(token) == nil
    end
  end

  test "old links and sessions are pruned, and live ones are not" do
    {:ok, signed_in} = Accounts.sign_in_with_link(link!(unique_email()), "x")
    link!(unique_email())
    [used, _open] = Repo.all(from(t in EmailToken, order_by: t.inserted_at))
    age(used, [:expires_at], 31 * 86_400)
    Accounts.prune()
    assert Repo.aggregate(EmailToken, :count) == 1
    assert Accounts.session(signed_in.session_token)

    Accounts.sign_out_everywhere(signed_in.account)
    age(Repo.one!(Session), [:revoked_at], 31 * 86_400)
    Accounts.prune()
    assert Repo.aggregate(Session, :count) == 0
  end
end
