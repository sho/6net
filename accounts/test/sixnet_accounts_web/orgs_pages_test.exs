defmodule SixnetAccountsWeb.OrgsPagesTest do
  use SixnetAccountsWeb.ConnCase, async: false

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invite
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccountsWeb.ReturnTo

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    :ok
  end

  defp signed_in(email) do
    conn = sign_in(build_conn(), email)
    {conn, Repo.get_by!(Account, email: email)}
  end

  defp org_of(conn) do
    "/orgs/" <> slug = redirected_to(conn)
    Repo.get_by!(SixnetAccounts.Orgs.Org, slug: slug)
  end

  describe "organisations" do
    test "are made from home, and listed there" do
      {conn, _bob} = signed_in("bob@example.com")
      made = post(conn, "/orgs", %{"name" => "Acme"})
      org = org_of(made)
      assert Phoenix.Flash.get(made.assigns.flash, :info) == "Saved."

      page = conn |> get("/orgs/#{org.slug}") |> html_response(200)
      assert page =~ "<h1>Acme</h1>"
      assert page =~ "You are an owner"
      assert page =~ "Send an invitation"
      assert page =~ "Close Acme"

      home = conn |> get("/") |> html_response(200)
      assert home =~ ~s(href="/orgs/#{org.slug}")
    end

    test "with a name that cannot be one say so" do
      {conn, _bob} = signed_in("bob@example.com")
      refused = post(conn, "/orgs", %{"name" => "a/b"})
      assert redirected_to(refused) == "/"
      assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "1 to 64 characters"
    end

    test "are nothing to somebody who is not in them" do
      {_bob_conn, bob} = signed_in("bob@example.com")
      {:ok, org} = Orgs.create(bob, "Acme")
      {eve, _account} = signed_in("eve@example.com")

      for {method, path} <- [
            {:get, "/orgs/#{org.slug}"},
            {:get, "/orgs/nothing-here"},
            {:get, "/orgs/#{org.slug}%00"},
            {:post, "/orgs/%00/close"},
            {:post, "/orgs/#{org.slug}/close"},
            {:post, "/orgs/#{org.slug}/invites"},
            {:post, "/orgs/#{org.slug}/members/#{bob.id}/remove"}
          ] do
        page = dispatch(eve, @endpoint, method, path, %{})
        assert html_response(page, 404) =~ "There is nothing at this address.", path
      end

      assert Repo.reload!(org).closed_at == nil
    end

    test "show members their members, and owners what they can change" do
      {_bob_conn, bob} = signed_in("bob@example.com")
      {:ok, org} = Orgs.create(bob, "Acme")
      {conn, ada} = signed_in("ada@example.com")
      membership!(org, ada)

      page = conn |> get("/orgs/#{org.slug}") |> html_response(200)
      assert page =~ "You are a member"
      assert page =~ "bob · owner"
      assert page =~ "ada (you) · member"
      refute page =~ "Send an invitation"
      refute page =~ "Close Acme"
      assert page =~ "Leave Acme"

      refused = post(conn, "/orgs/#{org.slug}/close")
      assert Phoenix.Flash.get(refused.assigns.flash, :error) == "Only an owner can do that."
    end

    test "are renamed, shared out, left and closed by their forms" do
      {conn, bob} = signed_in("bob@example.com")
      {:ok, org} = Orgs.create(bob, "Acme")
      ada = account!("ada@example.com")
      membership!(org, ada)

      assert conn |> post("/orgs/#{org.slug}/name", %{"name" => "Acme Two"}) |> redirected_to() ==
               "/orgs/#{org.slug}"

      assert Repo.reload!(org).name == "Acme Two"

      post(conn, "/orgs/#{org.slug}/members/#{ada.id}/role", %{"role" => "owner"})
      assert [_, _] = Enum.filter(Orgs.members(org), &(&1.role == :owner))

      last = post(conn, "/orgs/#{org.slug}/members/#{bob.id}/role", %{"role" => "member"})
      assert Phoenix.Flash.get(last.assigns.flash, :info) == "Saved."
      assert post(conn, "/orgs/#{org.slug}/leave").status == 302
      refute Enum.any?(Orgs.members(org), &(&1.account_id == bob.id))

      {ada_conn, _ada} = signed_in("ada@example.com")
      left = post(ada_conn, "/orgs/#{org.slug}/leave")
      assert Phoenix.Flash.get(left.assigns.flash, :error) =~ "needs an owner"
      assert ada_conn |> post("/orgs/#{org.slug}/close") |> redirected_to() == "/"
      assert Repo.reload!(org).closed_at
    end
  end

  describe "an invitation" do
    setup do
      {owner, bob} = signed_in("bob@example.com")
      {:ok, org} = Orgs.create(bob, "Acme")
      %{owner: owner, bob: bob, org: org}
    end

    test "made as a link is shown once, on the page it was made from", %{owner: owner, org: org} do
      page = owner |> post("/orgs/#{org.slug}/invites", %{"email" => ""}) |> html_response(200)
      [_all, token] = Regex.run(~r{/invites#t=([\w-]+)<}, page)
      assert {:ok, _preview} = Invites.peek(token, "x")
      again = owner |> get("/orgs/#{org.slug}") |> html_response(200)
      refute again =~ token
      assert again =~ "A link · until"
    end

    test "by mail is sent, and listed for its owners", %{owner: owner, org: org} do
      sent = post(owner, "/orgs/#{org.slug}/invites", %{"email" => "ada@example.com"})
      assert Phoenix.Flash.get(sent.assigns.flash, :info) == "Invitation sent."
      assert_receive {:email, %{subject: "An invitation to Acme on 6net"}}
      assert owner |> get("/orgs/#{org.slug}") |> html_response(200) =~ "ada@example.com · until"

      [invite] = Repo.all(Invite)
      post(owner, "/orgs/#{org.slug}/invites/#{invite.id}/revoke")
      assert Repo.reload!(invite).revoked_at
    end

    test "is opened, signed in for, looked at and only then accepted", %{bob: bob, org: org} do
      {:ok, _invite, token} = Invites.create(bob, org.id, nil)
      ada = account!("ada@example.com")
      conn = build_conn()

      # Opening the link, however often, uses nothing up.
      for _scanner <- 1..3 do
        page = get(conn, "/invites")

        assert html_response(page, 200) =~
                 ~s(<form id="hold-invite" method="post" action="/invites">)

        assert get(conn, "/invites?t=#{token}").status == 200
        assert head(conn, "/invites?token=#{token}").status == 200
      end

      # Handing it to this browser, signed out, asks for a sign-in.
      held = post(conn, "/invites", %{"token" => token})
      assert redirected_to(held) == "/login?return_to=invites"
      conn = recycle(held)

      signed = post(conn, "/login/email", %{"token" => link!("ada@example.com", "invites")})
      assert redirected_to(signed) == "/invites/confirm"
      conn = recycle(signed)

      for _look <- 1..2 do
        page = conn |> get("/invites/confirm") |> html_response(200)
        assert page =~ "Join Acme?"
        assert page =~ "bob has invited you"
      end

      assert [%{accepted_at: nil}] = Repo.all(Invite)

      accepted = post(conn, "/invites/accept")
      assert redirected_to(accepted) == "/orgs/#{org.slug}"
      assert Phoenix.Flash.get(accepted.assigns.flash, :info) == "You joined Acme."
      assert Enum.any?(Orgs.members(org), &(&1.account_id == ada.id))

      # It is no longer held, and could not be used again.
      conn = recycle(accepted)
      assert conn |> get("/invites/confirm") |> html_response(404) =~ "no invitation here"
    end

    test "for another address is refused, and kept for the right one", %{bob: bob, org: org} do
      {:ok, _invite, token} = Invites.create(bob, org.id, "ada@example.com")
      {conn, _eve} = signed_in("eve@example.com")
      conn = conn |> post("/invites", %{"token" => token}) |> recycle()
      refused = post(conn, "/invites/accept")
      assert html_response(refused, 403) =~ "for another address"
      assert conn |> recycle() |> get("/invites/confirm") |> html_response(200) =~ "Join Acme?"
    end

    test "that does not work says why", %{bob: bob, org: org} do
      {:ok, invite, token} = Invites.create(bob, org.id, nil)
      Invites.revoke(bob, org.id, invite.id)
      {conn, _ada} = signed_in("ada@example.com")
      conn = conn |> post("/invites", %{"token" => token}) |> recycle()
      assert conn |> get("/invites/confirm") |> html_response(410) =~ "does not work any more"

      conn = conn |> post("/invites", %{"token" => "nonsense"}) |> recycle()
      assert conn |> get("/invites/confirm") |> html_response(404) =~ "does not work"
    end

    test "can be declined, which forgets it", %{bob: bob, org: org} do
      {:ok, _invite, token} = Invites.create(bob, org.id, nil)
      {conn, ada} = signed_in("ada@example.com")
      conn = conn |> post("/invites", %{"token" => token}) |> recycle()
      assert conn |> post("/invites/decline") |> redirected_to() == "/"
      refute Enum.any?(Orgs.members(org), &(&1.account_id == ada.id))
      assert [%{accepted_at: nil}] = Repo.all(Invite)
    end
  end

  describe "deleting an account" do
    test "needs a recent sign-in" do
      {conn, ada} = signed_in("ada@example.com")
      Repo.update_all(Session, set: [authenticated_at: DateTime.add(DateTime.utc_now(), -601)])

      page = conn |> get("/account/delete") |> html_response(200)
      assert page =~ "sign in again first"
      assert page =~ ~s(name="return_to" value="delete")
      # Without mail, by a passkey or GitHub.
      assert page =~ ~s(href="/login?return_to=delete&amp;reauth=1")

      assert conn |> post("/account/delete", %{"confirm" => "delete"}) |> redirected_to() ==
               "/account/delete"

      assert Repo.reload!(ada).state == :active
    end

    test "is confirmed, signs out everywhere, and is under way" do
      {conn, ada} = signed_in("ada@example.com")
      assert conn |> get("/account/delete") |> html_response(200) =~ "Type <code>delete</code>"

      assert conn |> post("/account/delete", %{"confirm" => "yes"}) |> html_response(422) =~
               "Type delete"

      done = post(conn, "/account/delete", %{"confirm" => "delete"})
      assert html_response(done, 200) =~ "Your account is being deleted"
      assert done.resp_cookies["__Host-6net_session"].max_age == 0
      assert Repo.reload!(ada).state in [:closing, :closed]
      assert conn |> recycle() |> get("/") |> redirected_to() == "/login?return_to=home"
    end

    test "is stopped by organisations it alone owns, which are named" do
      {conn, ada} = signed_in("ada@example.com")
      {:ok, org} = Orgs.create(ada, "Acme")
      membership!(org, account!())

      assert conn |> get("/account/delete") |> html_response(200) =~ ~s(href="/orgs/#{org.slug}")
      refused = post(conn, "/account/delete", %{"confirm" => "delete"})
      assert html_response(refused, 409) =~ "only owner"
      assert Repo.reload!(ada).state == :active
    end
  end

  test "the pages an invitation and a deletion return to are fixed" do
    assert ReturnTo.path(ReturnTo.name("invites")) == "/invites/confirm"
    assert ReturnTo.path(ReturnTo.name("delete")) == "/account/delete"
    assert ReturnTo.path(ReturnTo.name("https://evil.example")) == "/"
    assert redirected_to(get(build_conn(), "/invites/confirm")) == "/login?return_to=invites"
    assert redirected_to(get(build_conn(), "/account/delete")) == "/login?return_to=delete"
  end
end
