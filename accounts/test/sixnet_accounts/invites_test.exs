defmodule SixnetAccounts.InvitesTest do
  use SixnetAccounts.DataCase, async: true

  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invite
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.SecretToken

  setup do
    bob = account!()
    {:ok, org} = Orgs.create(bob, "Acme")
    %{bob: bob, org: org}
  end

  defp invite_mail! do
    assert_receive {:email, %{subject: "An invitation" <> _rest} = mail}, 1_000
    [_all, token] = Regex.run(~r{/invites#t=([\w-]+)\s}, mail.text_body)
    {mail, token}
  end

  defp adds(org, account) do
    Repo.aggregate(
      from(c in Command,
        where: c.lane == ^org.id and c.kind == :add_member and c.account_id == ^account.id
      ),
      :count
    )
  end

  defp members(org),
    do: Repo.aggregate(from(m in Orgs.live(), where: m.org_id == ^org.id), :count)

  describe "an invitation by mail" do
    test "goes to the canonical address, with its token in the fragment, kept as a hash", %{
      bob: bob,
      org: org
    } do
      assert {:ok, invite, token} = Invites.create(bob, org.id, " Ada@Example.com ")
      assert invite.email == "ada@example.com"
      {mail, sent} = invite_mail!()
      assert sent == token
      assert mail.to == [{"", "ada@example.com"}]
      assert mail.subject == "An invitation to Acme on 6net"
      assert mail.text_body =~ "#{bob.label} has invited you to Acme"
      refute mail.text_body =~ "?"

      assert [%Invite{token_hash: hash}] = Repo.all(Invite)
      assert {:ok, hash} == SecretToken.hash_of(token)
      refute inspect(Repo.all(Invite)) =~ token
    end

    test "is accepted only by the account with that address", %{bob: bob, org: org} do
      {:ok, _invite, token} = Invites.create(bob, org.id, "ada@example.com")
      eve = account!()
      assert Invites.accept(eve, token, unique_caller()) == {:error, :wrong_account}
      ada = account!("ada@example.com")
      assert {:ok, :joined, %{id: id}} = Invites.accept(ada, token, unique_caller())
      assert id == org.id
      assert adds(org, ada) == 1
      assert [%{accepted_by: accepted_by}] = Repo.all(Invite)
      assert accepted_by == ada.id
    end

    test "is refused for an address that is a member already, or not an address", %{
      bob: bob,
      org: org
    } do
      assert Invites.create(bob, org.id, bob.email) == {:error, :already_member}
      assert Invites.create(bob, org.id, "nonsense") == {:error, :invalid_email}
      refute_received {:email, _mail}
    end

    test "is limited to twenty mails a day for each account", %{bob: bob, org: org} do
      for n <- 1..20 do
        assert {:ok, _invite, token} = Invites.create(bob, org.id, "p#{n}@example.com")
        # Make room among the open ones.
        Repo.update_all(Invite, set: [revoked_at: DateTime.utc_now()])
        assert token
      end

      assert {:error, {:rate_limited, seconds}} = Invites.create(bob, org.id, "p21@example.com")
      assert seconds > 80_000
      # A link is no mail.
      assert {:ok, _invite, _token} = Invites.create(bob, org.id, nil)
    end
  end

  describe "a link" do
    test "is accepted once, by anybody signed in", %{bob: bob, org: org} do
      {:ok, _invite, token} = Invites.create(bob, org.id, nil)
      refute_received {:email, _mail}
      ada = account!()
      eve = account!()
      assert {:ok, :joined, _org} = Invites.accept(ada, token, unique_caller())
      assert Invites.accept(eve, token, unique_caller()) == {:error, :invite_used}
      assert members(org) == 2
    end

    test "accepted by a member says so, and is not used up", %{bob: bob, org: org} do
      {:ok, _invite, token} = Invites.create(bob, org.id, nil)
      assert {:ok, :already_member, _org} = Invites.accept(bob, token, unique_caller())
      assert [%{accepted_at: nil}] = Repo.all(Invite)
      ada = account!()
      assert {:ok, :joined, _org} = Invites.accept(ada, token, unique_caller())
      assert {:ok, :already_member, _org} = Invites.accept(ada, token, unique_caller())
      assert adds(org, ada) == 1
    end

    test "that was revoked, has expired, or whose organisation closed does nothing", %{
      bob: bob,
      org: org
    } do
      {:ok, revoked, revoked_token} = Invites.create(bob, org.id, nil)
      assert {:ok, _org} = Invites.revoke(bob, org.id, revoked.id)
      assert Invites.revoke(bob, org.id, revoked.id) == {:error, :not_found}

      {:ok, expired, expired_token} = Invites.create(bob, org.id, nil)
      age(expired, [:expires_at], 8 * 86_400)

      ada = account!()
      assert Invites.accept(ada, revoked_token, unique_caller()) == {:error, :invite_used}
      assert Invites.accept(ada, expired_token, unique_caller()) == {:error, :invite_expired}
      assert Invites.peek(expired_token, unique_caller()) == {:error, :invite_expired}
      assert adds(org, ada) == 0
    end

    test "is looked at without being used up", %{bob: bob, org: org} do
      {:ok, _invite, token} = Invites.create(bob, org.id, nil)

      for _scanner <- 1..3 do
        assert {:ok, %{org: %{id: id}, invited_by: by, for_address: false}} =
                 Invites.peek(token, unique_caller())

        assert id == org.id and by == bob.label
      end

      assert [%{accepted_at: nil}] = Repo.all(Invite)
    end

    test "that is not ours counts against the caller", %{bob: bob, org: org} do
      {:ok, _invite, token} = Invites.create(bob, org.id, nil)

      for _guess <- 1..30 do
        assert Invites.peek(SecretToken.new() |> elem(0), "guesser") == {:error, :invalid_invite}
      end

      assert {:error, {:rate_limited, _seconds}} = Invites.accept(bob, "nonsense", "guesser")

      assert {:error, {:rate_limited, _seconds}} = Invites.accept(account!(), token, "guesser")
      assert {:ok, :joined, _org} = Invites.accept(account!(), token, "somebody else")
    end

    test "is asked about without being used, and answers as accepting it would",
         %{bob: bob, org: org} do
      ada = account!("ada@example.com")
      eve = account!()
      ask = fn account, token -> Invites.open_to(account, token, unique_caller()) end

      {:ok, _invite, token} = Invites.create(bob, org.id, "ada@example.com")
      assert {:ok, :open, %{id: id}} = ask.(ada, token)
      assert id == org.id
      assert ask.(eve, token) == {:error, :wrong_account}
      assert {:ok, :already_member, _org} = ask.(bob, token)
      assert ask.(ada, "nonsense") == {:error, :invalid_invite}
      assert ask.(%{ada | state: :closing}, token) == {:error, :account_closed}
      assert [%{accepted_at: nil}] = Repo.all(Invite)
      assert adds(org, ada) == 0

      {:ok, invite, link} = Invites.create(bob, org.id, nil)
      assert {:ok, :open, _org} = ask.(eve, link)
      age(invite, [:expires_at], 8 * 86_400)
      assert ask.(eve, link) == {:error, :invite_expired}
      Invites.revoke(bob, org.id, invite.id)

      {:ok, _joined, _org} = Invites.accept(ada, token, unique_caller())
      assert {:ok, :already_member, _org} = ask.(ada, token)
      assert ask.(%{eve | email: "ada@example.com"}, token) == {:error, :invite_used}

      {:ok, _invite, link} = Invites.create(bob, org.id, nil)
      for _n <- 1..(Orgs.member_limit() - 2), do: membership!(org, account!())
      assert ask.(eve, link) == {:error, :org_full}
      {:ok, _org} = Orgs.close(bob, org.id)
      assert ask.(eve, link) == {:error, :org_closed}
    end

    test "needs an active account", %{bob: bob, org: org} do
      {:ok, _invite, token} = Invites.create(bob, org.id, nil)
      ada = account!()
      state!(ada, :closing)
      assert Invites.accept(ada, token, unique_caller()) == {:error, :account_closed}
    end
  end

  describe "an organisation" do
    test "has at most twenty open invitations", %{bob: bob, org: org} do
      for _n <- 1..20, do: assert({:ok, _invite, _token} = Invites.create(bob, org.id, nil))
      assert Invites.create(bob, org.id, nil) == {:error, :too_many_invites}
      assert length(Invites.list_open(org)) == 20
    end

    test "has at most fifty members", %{bob: bob, org: org} do
      {:ok, _invite, token} = Invites.create(bob, org.id, nil)
      for _n <- 1..48, do: membership!(org, account!())
      assert members(org) == 49
      {:ok, _invite, last} = Invites.create(bob, org.id, nil)
      assert {:ok, :joined, _org} = Invites.accept(account!(), last, unique_caller())
      assert Invites.create(bob, org.id, nil) == {:error, :org_full}
      assert Invites.accept(account!(), token, unique_caller()) == {:error, :org_full}
    end

    test "is invited to by owners only", %{bob: bob, org: org} do
      ada = account!()
      membership!(org, ada)
      assert Invites.create(ada, org.id, nil) == {:error, :not_owner}
      assert Invites.create(account!(), org.id, nil) == {:error, :not_found}
      {:ok, invite, _token} = Invites.create(bob, org.id, nil)
      assert Invites.revoke(ada, org.id, invite.id) == {:error, :not_owner}
    end
  end

  test "ended invitations are deleted after thirty days", %{bob: bob, org: org} do
    {:ok, old, _token} = Invites.create(bob, org.id, nil)
    {:ok, _open, _token} = Invites.create(bob, org.id, nil)
    age(old, [:expires_at], 38 * 86_400)
    assert Invites.prune() == :ok
    assert Repo.aggregate(Invite, :count) == 1
    assert Repo.aggregate(Membership, :count) == 2
  end
end
