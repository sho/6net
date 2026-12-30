defmodule SixnetAccountsWeb.PolicyWebTest do
  use SixnetAccountsWeb.ConnCase, async: false

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccounts.Orgs.Org

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    :ok
  end

  defp signed_in(email) do
    conn = sign_in(build_conn(), email)
    {conn, Repo.get_by!(Account, email: email)}
  end

  defp create_ready_org(owner_conn, name) do
    made = post(owner_conn, "/orgs", %{"name" => name})
    "/orgs/" <> slug = redirected_to(made)
    org = Repo.get_by!(Org, slug: slug)
    Control.deliver([org.id])
    Repo.get!(Org, org.id)
  end

  defp add_member(owner, member, org) do
    {:ok, _inv, token} = Invites.create(owner, org.id, member.email)
    {:ok, :joined, _org} = Invites.accept(member, token, "127.0.0.1")
    Control.deliver([org.id])
  end

  defp cli_conn(account) do
    {raw, _token} = cli_login!(account)
    build_conn() |> put_req_header("authorization", "Bearer " <> raw)
  end

  describe "web policy editor" do
    test "owner can view, validate, save, and clear; member can view but not save" do
      {owner_conn, owner} = signed_in("owner@example.com")
      {member_conn, member} = signed_in("member@example.com")

      org = create_ready_org(owner_conn, "Acme")
      add_member(owner, member, org)

      # Ensure add_member sent handle: email to control
      calls = ControlStub.full_calls()

      assert Enum.any?(calls, fn c ->
               c.method == "PUT" and String.starts_with?(c.path, "/people/") and
                 c.body["handle"] == "owner@example.com"
             end)

      # Owner sees edit form
      owner_page = owner_conn |> get("/orgs/#{org.slug}/policy") |> html_response(200)
      assert owner_page =~ "Access policy"
      assert owner_page =~ "<textarea"
      assert owner_page =~ "owner@example.com"

      # Member sees read-only view
      member_page = member_conn |> get("/orgs/#{org.slug}/policy") |> html_response(200)
      assert member_page =~ "Only an owner can edit this policy"
      refute member_page =~ "<textarea"

      # Member cannot save
      denied =
        post(member_conn, "/orgs/#{org.slug}/policy", %{"policy" => "{}", "etag" => "empty"})

      assert redirected_to(denied) == "/orgs/#{org.slug}/policy"
      assert Phoenix.Flash.get(denied.assigns.flash, :error) =~ "Only an organisation owner"

      # Owner validates and saves
      val =
        post(owner_conn, "/orgs/#{org.slug}/policy/validate", %{
          "policy" => "{}",
          "etag" => "empty"
        })

      assert html_response(val, 200) =~ "<textarea"
      assert Phoenix.Flash.get(val.assigns.flash, :info) =~ "Valid policy"

      saved =
        post(owner_conn, "/orgs/#{org.slug}/policy", %{
          "policy" => "{\"acls\":[]}",
          "etag" => "empty"
        })

      assert redirected_to(saved) == "/orgs/#{org.slug}/policy"
      assert Phoenix.Flash.get(saved.assigns.flash, :info) =~ "Policy saved"

      # Diagnostics on 422 preserve draft
      ControlStub.answer_with(fn
        %{method: "PUT", path: "/networks/" <> _} ->
          {422,
           %{
             "error" => "invalid_policy",
             "diagnostics" => [
               %{"path" => "$.ssh", "message" => "unsupported field", "code" => "invalid"}
             ]
           }}

        _other ->
          :ok
      end)

      bad =
        post(owner_conn, "/orgs/#{org.slug}/policy", %{
          "policy" => ~s({"ssh":[]}),
          "etag" => "empty"
        })

      body = html_response(bad, 422)
      assert body =~ "unsupported field"
      assert body =~ "ssh"
    end
  end

  describe "/cli/v1/orgs/:slug/policy" do
    test "member reads and validates; owner puts and deletes; member gets 403 on put" do
      {owner_conn, owner} = signed_in("cli-owner@example.com")
      {_member_conn, member} = signed_in("cli-member@example.com")

      org = create_ready_org(owner_conn, "Beta")
      add_member(owner, member, org)

      owner_cli = cli_conn(owner)
      member_cli = cli_conn(member)

      # Member can GET and validate
      got = member_cli |> get("/cli/v1/orgs/#{org.slug}/policy") |> json_response(200)
      assert got["etag"] == "empty"
      assert got["org"]["slug"] == org.slug

      val =
        member_cli
        |> post("/cli/v1/orgs/#{org.slug}/policy/validate", %{"policy" => "{}"})
        |> json_response(200)

      assert val["valid"] == true

      # Member gets 403 on PUT and DELETE
      assert %{"error" => "forbidden"} =
               member_cli
               |> put("/cli/v1/orgs/#{org.slug}/policy", %{"policy" => "{}"})
               |> json_response(403)

      assert %{"error" => "forbidden"} =
               member_cli
               |> delete("/cli/v1/orgs/#{org.slug}/policy")
               |> json_response(403)

      # Owner PUTs with If-Match and DELETEs
      saved =
        owner_cli
        |> put_req_header("if-match", "empty")
        |> put("/cli/v1/orgs/#{org.slug}/policy", %{"policy" => ~s({"acls":[]})})
        |> json_response(200)

      assert saved["revision"] == 1
      assert saved["policy"] == ~s({"acls":[]})

      cleared =
        owner_cli
        |> put_req_header("if-match", saved["etag"])
        |> delete("/cli/v1/orgs/#{org.slug}/policy")
        |> json_response(200)

      assert cleared["policy"] == nil
      assert cleared["etag"] == "empty"
    end

    test "what is wrong with a policy is answered as control says it, its code too" do
      {owner_conn, owner} = signed_in("cli-codes@example.com")
      org = create_ready_org(owner_conn, "Gamma")
      owner_cli = cli_conn(owner)

      diagnostics = [
        %{"path" => "$", "message" => "too many openings", "code" => "too_large"},
        %{"path" => "$.tests", "message" => "took too long", "code" => "tests_out_of_time"},
        %{"path" => "$.tests[0]", "message" => "x may not", "code" => "test_failed"},
        %{"path" => "$.ssh", "message" => "unsupported field", "code" => "invalid"}
      ]

      ControlStub.answer_with(fn
        %{method: method, path: "/networks/" <> _} when method in ["PUT", "POST"] ->
          {422, %{"error" => "invalid_policy", "diagnostics" => diagnostics}}

        _other ->
          :ok
      end)

      refused = %{"error" => "invalid_policy", "diagnostics" => diagnostics}
      path = "/cli/v1/orgs/#{org.slug}/policy"
      body = %{"policy" => "{}"}

      assert owner_cli |> post(path <> "/validate", body) |> json_response(422) == refused
      assert owner_cli |> put(path, body) |> json_response(422) == refused
    end
  end

  # Control answers so while it is still working on a save with the same key,
  # and for five minutes after it died in one. It is no fault of the policy's.
  test "a save control is still working on is one to send again, on the page and on the API" do
    {owner_conn, owner} = signed_in("in-use@example.com")
    org = create_ready_org(owner_conn, "Delta")

    ControlStub.answer_with(fn
      %{method: "PUT", path: "/networks/" <> _} ->
        {409, %{"error" => "idempotency_key_in_use"}}

      _other ->
        :ok
    end)

    path = "/orgs/#{org.slug}/policy"
    told = post(owner_conn, path, %{"policy" => "{}", "etag" => "empty"})
    assert redirected_to(told) == path
    assert Phoenix.Flash.get(told.assigns.flash, :error) =~ "Please try again."

    answer = owner |> cli_conn() |> put("/cli/v1" <> path, %{"policy" => "{}"})
    assert json_response(answer, 503) == %{"error" => "retry"}
    assert get_resp_header(answer, "retry-after") == ["2"]
  end

  describe "web policy warnings and cross-org links" do
    test "displays validation warnings and lets owner offer, accept, and revoke links" do
      {owner_conn, owner} = signed_in("links-owner@example.com")
      {member_conn, member} = signed_in("links-member@example.com")

      org = create_ready_org(owner_conn, "Delta")
      add_member(owner, member, org)

      ControlStub.answer_with(fn
        %{method: "POST", path: "/networks/" <> rest} ->
          if String.ends_with?(rest, "/policy/validate") do
            {200,
             %{
               "valid" => true,
               "tests_passed" => 0,
               "compiled_rules" => 1,
               "warnings" => [
                 %{
                   "path" => "$.groups.group:empty",
                   "code" => "empty_group",
                   "message" => "group:empty has no members"
                 }
               ]
             }}
          else
            :ok
          end

        _other ->
          :ok
      end)

      val =
        post(owner_conn, "/orgs/#{org.slug}/policy/validate", %{
          "policy" => ~s({"groups":{"group:empty":[]}}),
          "etag" => "empty"
        })

      body = html_response(val, 200)
      assert body =~ "empty_group"
      assert body =~ "group:empty has no members"

      # Member cannot offer, accept, or revoke links
      for {path, params} <- [
            {"/orgs/#{org.slug}/links/offer", %{"consumer_slug" => "partner"}},
            {"/orgs/#{org.slug}/links/accept", %{"token" => "6nl_test"}},
            {"/orgs/#{org.slug}/links/#{UUIDv7.generate()}/revoke", %{}}
          ] do
        denied = post(member_conn, path, params)
        assert redirected_to(denied) == "/orgs/#{org.slug}/policy"
        assert Phoenix.Flash.get(denied.assigns.flash, :error) =~ "Only an organisation owner"
      end

      # Owner can offer link and sees the one-time token rendered on the page
      offered =
        post(owner_conn, "/orgs/#{org.slug}/links/offer", %{"consumer_slug" => "partner"})

      offered_html = html_response(offered, 200)
      assert offered_html =~ "6nl_stub_token"

      # Owner can accept and revoke links
      accepted =
        post(owner_conn, "/orgs/#{org.slug}/links/accept", %{"token" => "6nl_stub_token"})

      assert redirected_to(accepted) == "/orgs/#{org.slug}/policy"
      assert Phoenix.Flash.get(accepted.assigns.flash, :info) =~ "accepted"

      revoked = post(owner_conn, "/orgs/#{org.slug}/links/#{UUIDv7.generate()}/revoke", %{})
      assert redirected_to(revoked) == "/orgs/#{org.slug}/policy"
      assert Phoenix.Flash.get(revoked.assigns.flash, :info) =~ "revoked"
    end

    test "shows device tags and lets owner set or clear them in the browser" do
      {owner_conn, owner} = signed_in("tags-web-owner@example.com")
      {member_conn, member} = signed_in("tags-web-member@example.com")

      org = create_ready_org(owner_conn, "Epsilon")
      add_member(owner, member, org)

      node_id = UUIDv7.generate()
      now = DateTime.utc_now()

      Repo.insert!(%Device{
        node_id: node_id,
        account_id: owner.id,
        name: "db-primary",
        first_seen_at: now
      })

      Repo.insert!(%DeviceAddress{
        node_id: node_id,
        org_id: org.id,
        address: "fd06:6e7:0:3::10"
      })

      ControlStub.answer_with(fn
        %{method: "GET", path: "/networks/" <> rest} ->
          if String.ends_with?(rest, "/nodes") do
            {200,
             %{
               "nodes" => [
                 ControlStub.node(node_id, owner.id, "fd06:6e7:0:3::10", %{
                   "name" => "db-primary",
                   "tags" => ["tag:db"]
                 })
               ]
             }}
          else
            :ok
          end

        _other ->
          :ok
      end)

      # Owner sees device, its existing tag, and the Save tags form
      owner_html = owner_conn |> get("/orgs/#{org.slug}/policy") |> html_response(200)
      assert owner_html =~ "db-primary"
      assert owner_html =~ "tag:db"
      assert owner_html =~ "/orgs/#{org.slug}/nodes/#{node_id}/tags"
      assert owner_html =~ "Save tags"

      # Member sees the tag read-only, without the edit form
      member_html = member_conn |> get("/orgs/#{org.slug}/policy") |> html_response(200)
      assert member_html =~ "tag:db"
      refute member_html =~ "/orgs/#{org.slug}/nodes/#{node_id}/tags"

      # Member cannot POST tags
      denied =
        post(member_conn, "/orgs/#{org.slug}/nodes/#{node_id}/tags", %{"tags" => "tag:db"})

      assert redirected_to(denied) == "/orgs/#{org.slug}/policy"
      assert Phoenix.Flash.get(denied.assigns.flash, :error) =~ "Only an organisation owner"

      # Owner updates tags (comma/space separated, deduplicated)
      _ = ControlStub.full_calls()

      updated =
        post(owner_conn, "/orgs/#{org.slug}/nodes/#{node_id}/tags", %{
          "tags" => "tag:db, tag:prod tag:db"
        })

      assert redirected_to(updated) == "/orgs/#{org.slug}/policy"
      assert Phoenix.Flash.get(updated.assigns.flash, :info) =~ "tag:db, tag:prod"

      assert Enum.any?(ControlStub.full_calls(), fn c ->
               c.method == "PUT" and String.ends_with?(c.path, "/nodes/#{node_id}/tags") and
                 c.body == %{"tags" => ["tag:db", "tag:prod"]}
             end)

      # Owner clears tags with empty input
      cleared = post(owner_conn, "/orgs/#{org.slug}/nodes/#{node_id}/tags", %{"tags" => "  "})
      assert redirected_to(cleared) == "/orgs/#{org.slug}/policy"
      assert Phoenix.Flash.get(cleared.assigns.flash, :info) =~ "cleared"

      # Missing or non-string tags param is refused without calling control (never clears silently)
      _ = ControlStub.full_calls()

      for malformed <- [%{}, %{"tags" => ["tag:db"]}, %{"tags" => %{"a" => "b"}}] do
        rejected = post(owner_conn, "/orgs/#{org.slug}/nodes/#{node_id}/tags", malformed)
        assert redirected_to(rejected) == "/orgs/#{org.slug}/policy"
        assert Phoenix.Flash.get(rejected.assigns.flash, :error) =~ "Invalid tag format"
      end

      assert ControlStub.full_calls() == []

      # Friendly flash on tag_not_allowed and invalid_tag
      ControlStub.answer_with(fn
        %{method: "PUT", body: %{"tags" => ["tag:secret"]}} ->
          {403, %{"error" => "tag_not_allowed"}}

        %{method: "PUT", body: %{"tags" => ["bad"]}} ->
          {422, %{"error" => "invalid_tag"}}

        _other ->
          :ok
      end)

      not_allowed =
        post(owner_conn, "/orgs/#{org.slug}/nodes/#{node_id}/tags", %{"tags" => "tag:secret"})

      assert redirected_to(not_allowed) == "/orgs/#{org.slug}/policy"
      assert Phoenix.Flash.get(not_allowed.assigns.flash, :error) =~ "tagOwners"

      invalid =
        post(owner_conn, "/orgs/#{org.slug}/nodes/#{node_id}/tags", %{"tags" => "bad"})

      assert redirected_to(invalid) == "/orgs/#{org.slug}/policy"
      assert Phoenix.Flash.get(invalid.assigns.flash, :error) =~ "Invalid tag format"
    end
  end

  describe "/cli/v1/orgs/:slug/nodes/:node_id/tags and /links" do
    test "owner manages tags and links; member can list links but gets 403 on writes" do
      {owner_conn, owner} = signed_in("cli2-owner@example.com")
      {_member_conn, member} = signed_in("cli2-member@example.com")

      org = create_ready_org(owner_conn, "Gamma")
      add_member(owner, member, org)

      owner_cli = cli_conn(owner)
      member_cli = cli_conn(member)
      node_id = UUIDv7.generate()

      # Member cannot set tags
      assert %{"error" => "forbidden"} =
               member_cli
               |> put("/cli/v1/orgs/#{org.slug}/nodes/#{node_id}/tags", %{
                 "tags" => ["tag:db"]
               })
               |> json_response(403)

      # Owner sets tags
      tagged =
        owner_cli
        |> put("/cli/v1/orgs/#{org.slug}/nodes/#{node_id}/tags", %{"tags" => ["tag:db"]})
        |> json_response(200)

      assert tagged["node_id"] == node_id
      assert tagged["tags"] == ["tag:db"]
      assert tagged["org"]["slug"] == org.slug

      # Member can list links, but gets 403 on offer/accept/revoke
      listed = member_cli |> get("/cli/v1/orgs/#{org.slug}/links") |> json_response(200)
      assert listed["outgoing"] == []
      assert listed["incoming"] == []

      assert %{"error" => "forbidden"} =
               member_cli
               |> post("/cli/v1/orgs/#{org.slug}/links", %{"consumer_slug" => "partner"})
               |> json_response(403)

      assert %{"error" => "forbidden"} =
               member_cli
               |> post("/cli/v1/orgs/#{org.slug}/links/accept", %{"token" => "6nl_tok"})
               |> json_response(403)

      assert %{"error" => "forbidden"} =
               member_cli
               |> delete("/cli/v1/orgs/#{org.slug}/links/#{UUIDv7.generate()}")
               |> json_response(403)

      # Owner can offer, accept, and revoke links
      offered =
        owner_cli
        |> post("/cli/v1/orgs/#{org.slug}/links", %{"consumer_slug" => "partner"})
        |> json_response(201)

      assert offered["token"] == "6nl_stub_token"
      assert offered["link"]["status"] == "pending"

      accepted =
        owner_cli
        |> post("/cli/v1/orgs/#{org.slug}/links/accept", %{"token" => "6nl_stub_token"})
        |> json_response(200)

      assert accepted["status"] == "active"

      revoked =
        owner_cli
        |> delete("/cli/v1/orgs/#{org.slug}/links/#{accepted["id"]}")
        |> json_response(200)

      assert revoked["status"] == "revoked"

      # Control error mappings: tag_not_allowed -> 403, self_link -> 422, already_linked -> 409
      ControlStub.answer_with(fn
        %{method: "PUT", path: "/networks/" <> _} ->
          {403, %{"error" => "tag_not_allowed"}}

        %{method: "POST", body: %{"consumer_slug" => "self"}} ->
          {422, %{"error" => "self_link"}}

        %{method: "POST", body: %{"consumer_slug" => "dup"}} ->
          {409, %{"error" => "already_linked"}}

        _ ->
          :ok
      end)

      assert %{"error" => "tag_not_allowed"} =
               owner_cli
               |> put("/cli/v1/orgs/#{org.slug}/nodes/#{node_id}/tags", %{
                 "tags" => ["tag:secret"]
               })
               |> json_response(403)

      assert %{"error" => "self_link"} =
               owner_cli
               |> post("/cli/v1/orgs/#{org.slug}/links", %{"consumer_slug" => "self"})
               |> json_response(422)

      assert %{"error" => "already_linked"} =
               owner_cli
               |> post("/cli/v1/orgs/#{org.slug}/links", %{"consumer_slug" => "dup"})
               |> json_response(409)
    end
  end
end
