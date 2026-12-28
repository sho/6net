defmodule SixnetAccountsWeb.DeviceExpiryWebTest do
  @moduledoc """
  What a lapsed sign-in does to the CLI token bound to its device
  (`SixnetAccounts.Cli.DeviceExpiry`), over HTTP as the CLI calls it.
  """

  use SixnetAccountsWeb.ConnCase, async: false

  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Orgs.Device

  @day 86_400

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    ada = account!("ada@example.com")
    laptop = device!(ada, name: "laptop.ada", sign_in_expires_at: in_days(30))
    {text, token} = cli_login!(ada, %{"node_id" => laptop.node_id})
    ControlStub.full_calls()
    %{ada: ada, laptop: laptop, text: text, token: token}
  end

  defp in_days(days), do: DateTime.add(DateTime.utc_now(), days * @day)
  defp cli(text), do: build_conn() |> put_req_header("authorization", "Bearer " <> text)

  defp lapse!(device) do
    Repo.update_all(from(d in Device, where: d.node_id == ^device.node_id),
      set: [sign_in_expires_at: in_days(-1)]
    )
  end

  # A login as `6net login` makes it on a device that has joined: started and
  # polled with no token, and approved by `account` in a browser.
  defp login!(account, device) do
    started =
      build_conn()
      |> post("/oauth/device_authorization", %{
        "client_id" => "6net-cli",
        "device_label" => "laptop",
        "node_id" => device.node_id
      })
      |> json_response(200)

    {:ok, authorization} = DeviceAuth.claim(account, started["user_code"])
    {:ok, _approved} = DeviceAuth.decide(session!(account), authorization.id, :approve)

    build_conn()
    |> post("/oauth/token", %{
      "grant_type" => device_grant(),
      "client_id" => "6net-cli",
      "device_code" => started["device_code"]
    })
    |> json_response(200)
    |> Map.fetch!("access_token")
  end

  test "the saved token of a lapsed device is refused, on a read and on a write", ctx do
    %{laptop: laptop, text: text, token: token} = ctx

    # While the sign-in stands it reads and writes.
    assert %{"token" => %{"node_id" => node}} =
             text |> cli() |> get("/cli/v1/me") |> json_response(200)

    assert node == laptop.node_id

    assert %{"node_id" => ^node} =
             text |> cli() |> put("/cli/v1/device", %{"node_id" => node}) |> json_response(200)

    assert %{"devices" => [%{"expired" => false, "sign_in_expires_at" => at}]} =
             text |> cli() |> get("/cli/v1/devices") |> json_response(200)

    assert is_binary(at)

    lapse!(laptop)
    used = Repo.get!(CliToken, token.id).last_used_at
    ControlStub.expect_silence()

    for call <- [
          &get(&1, "/cli/v1/me"),
          &get(&1, "/cli/v1/devices"),
          &get(&1, "/cli/v1/orgs/personal/policy"),
          &put(&1, "/cli/v1/device", %{"node_id" => node}),
          &put(&1, "/cli/v1/device/shares", %{"port" => 22, "kind" => "ssh"}),
          &post(&1, "/cli/v1/devices", %{"label" => "another"}),
          &delete(&1, "/cli/v1/device/shares", %{"port" => 22}),
          &delete(&1, "/cli/v1/orgs/personal/policy")
        ] do
      conn = call.(cli(text))
      assert json_response(conn, 401) == %{"error" => "device_expired"}
      assert get_resp_header(conn, "www-authenticate") == [~s(Bearer realm="6net")]
    end

    # Nothing it asked for was done, and being refused is not a use of it.
    assert %Device{removed_at: nil} = Repo.get!(Device, laptop.node_id)
    assert %CliToken{revoked_at: nil, last_used_at: ^used} = Repo.get!(CliToken, token.id)
    assert Repo.aggregate(from(c in Command, where: c.kind == :remove_device), :count) == 0
  end

  test "a lapsed device can still be logged out: its token removes the device and ends", ctx do
    %{laptop: laptop, text: text, token: token} = ctx
    node = laptop.node_id
    lapse!(laptop)

    # What `6net logout` calls on a device that has joined.
    assert %{"removed" => ^node} =
             text |> cli() |> delete("/cli/v1/device") |> json_response(200)

    assert %Device{removed_at: %DateTime{}} = Repo.get!(Device, node)
    assert %CliToken{revoked_at: %DateTime{}} = Repo.get!(CliToken, token.id)

    # And it is a token no more, for this or anything else.
    for call <- [&get(&1, "/cli/v1/me"), &delete(&1, "/cli/v1/device")] do
      assert text |> cli() |> call.() |> json_response(401) == %{"error" => "unauthorized"}
    end
  end

  test "a lapsed device's token can end itself, and nothing else", ctx do
    %{laptop: laptop, text: text, token: token} = ctx
    lapse!(laptop)
    ControlStub.expect_silence()

    assert text |> cli() |> delete("/cli/v1/token") |> response(204) == ""
    assert %CliToken{revoked_at: %DateTime{}} = Repo.get!(CliToken, token.id)
    assert %Device{removed_at: nil} = Repo.get!(Device, laptop.node_id)

    assert text |> cli() |> get("/cli/v1/me") |> json_response(401) == %{
             "error" => "unauthorized"
           }
  end

  # As a token nobody has used for longer than the 90 days an unused token is
  # otherwise given.
  defp unused!(token) do
    Repo.update_all(from(t in CliToken, where: t.id == ^token.id),
      set: [inserted_at: in_days(-150), last_used_at: in_days(-120)]
    )
  end

  # One deadline: a token bound to a device of its account's lasts as long as
  # the device's sign-in, however long it has gone unused, and the two end
  # together.
  test "a token unused for longer than 90 days works until its device's sign-in lapses", ctx do
    %{laptop: laptop, text: text, token: token} = ctx
    node = laptop.node_id

    # A use is a use, so each call is made of a token unused again.
    for call <- [
          &get(&1, "/cli/v1/me"),
          &get(&1, "/cli/v1/devices"),
          &put(&1, "/cli/v1/device", %{"node_id" => node})
        ] do
      unused!(token)
      assert %{} = text |> cli() |> call.() |> json_response(200)
    end

    # The sign-in lapses, and so does the token's use, as any bound token's.
    unused!(token)
    lapse!(laptop)

    for call <- [&get(&1, "/cli/v1/me"), &get(&1, "/cli/v1/devices")] do
      assert text |> cli() |> call.() |> json_response(401) == %{"error" => "device_expired"}
    end

    assert %CliToken{revoked_at: nil} = Repo.get!(CliToken, token.id)
  end

  for {path, done} <- [{"/cli/v1/device", 200}, {"/cli/v1/token", 204}] do
    test "a token unused for longer than 90 days still logs its device out by DELETE #{path}, lapsed or not",
         ctx do
      %{ada: ada, text: text} = ctx

      for lapsed? <- [false, true] do
        device = device!(ada, sign_in_expires_at: in_days(30))
        {text, token} = cli_login!(ada, %{"node_id" => device.node_id})
        unused!(token)
        if lapsed?, do: lapse!(device)

        assert text |> cli() |> delete(unquote(path)) |> response(unquote(done))
        assert %CliToken{revoked_at: %DateTime{}} = Repo.get!(CliToken, token.id)
      end

      # The token the test began with is another device's, and is untouched.
      assert %{} = text |> cli() |> get("/cli/v1/me") |> json_response(200)
    end
  end

  # A lapsed device's token does not last for ever. For 90 days after the lapse
  # it is still a token, good for logging the device out; after that it has
  # ended, as any token unused for that long has.
  for {path, done} <- [{"/cli/v1/device", 200}, {"/cli/v1/token", 204}] do
    test "a lapsed device's token logs out by DELETE #{path} for 90 days after the lapse, and then has ended",
         ctx do
      %{ada: ada} = ctx

      lapsed! = fn days ->
        device = device!(ada, sign_in_expires_at: in_days(30))
        {text, token} = cli_login!(ada, %{"node_id" => device.node_id})
        unused!(token)

        Repo.update_all(from(d in Device, where: d.node_id == ^device.node_id),
          set: [sign_in_expires_at: in_days(-days)]
        )

        {text, token, device}
      end

      # Inside the 90 days it is refused as a lapsed device's, and logs out.
      {text, token, _device} = lapsed!.(89)

      assert text |> cli() |> get("/cli/v1/me") |> json_response(401) == %{
               "error" => "device_expired"
             }

      assert SixnetAccounts.Cli.Tokens.live?(token.id)
      assert text |> cli() |> delete(unquote(path)) |> response(unquote(done))
      assert %CliToken{revoked_at: %DateTime{}} = Repo.get!(CliToken, token.id)

      # Past them it is nobody's credentials, and is not listed as a token.
      {text, token, device} = lapsed!.(91)
      ControlStub.expect_silence()

      for call <- [&get(&1, "/cli/v1/me"), &delete(&1, unquote(path))] do
        assert text |> cli() |> call.() |> json_response(401) == %{"error" => "unauthorized"}
      end

      refute SixnetAccounts.Cli.Tokens.live?(token.id)
      refute token.id in Enum.map(SixnetAccounts.Cli.Tokens.list(ada), & &1.id)
      assert %Device{removed_at: nil} = Repo.get!(Device, device.node_id)
      assert %CliToken{revoked_at: nil} = Repo.get!(CliToken, token.id)
    end
  end

  # A token bound to a node its account has no device for has no sign-in to go
  # by, so it still ends after 90 days unused: an ended token is nobody's
  # credentials, and logging out then takes a login.
  for {whose, become} <- [
        {"a device that was removed", :removed},
        {"a device that is another account's now", :anothers},
        {"a node no device is known for", :unknown}
      ] do
    test "a token bound to #{whose} still ends after 90 days unused", ctx do
      %{laptop: laptop, text: text, token: token} = ctx
      node = laptop.node_id
      device = from(d in Device, where: d.node_id == ^node)

      case unquote(become) do
        :removed -> Repo.update_all(device, set: [removed_at: DateTime.utc_now()])
        :anothers -> Repo.update_all(device, set: [account_id: account!().id])
        :unknown -> Repo.delete_all(device)
      end

      # Used within 90 days it is a token still.
      Repo.update_all(from(t in CliToken, where: t.id == ^token.id),
        set: [inserted_at: in_days(-150), last_used_at: in_days(-89)]
      )

      assert %{"token" => %{"node_id" => ^node}} =
               text |> cli() |> get("/cli/v1/me") |> json_response(200)

      unused!(token)
      ControlStub.expect_silence()

      for lapsed? <- [false, true] do
        if lapsed?, do: lapse!(laptop)

        for call <- [
              &get(&1, "/cli/v1/me"),
              &delete(&1, "/cli/v1/device"),
              &delete(&1, "/cli/v1/token")
            ] do
          assert text |> cli() |> call.() |> json_response(401) == %{"error" => "unauthorized"}
        end
      end

      assert %CliToken{revoked_at: nil} = Repo.get!(CliToken, token.id)
    end
  end

  test "a login on a device whose token went unused gives it a new one, which logs out", ctx do
    %{ada: ada, laptop: laptop, text: text, token: token} = ctx
    node = laptop.node_id
    unused!(token)

    fresh = login!(ada, laptop)

    assert_in_delta DateTime.diff(Repo.get!(Device, node).sign_in_expires_at, DateTime.utc_now()),
                    180 * @day,
                    60

    # The login ended the one the device had, unused or not.
    assert text |> cli() |> get("/cli/v1/me") |> json_response(401) == %{
             "error" => "unauthorized"
           }

    assert %{"removed" => ^node} =
             fresh |> cli() |> delete("/cli/v1/device") |> json_response(200)
  end

  for lapsed? <- [false, true] do
    test "a logout by a binding left from before the device was another account's ends only its own token#{if lapsed?, do: ", lapsed or not"}",
         ctx do
      %{ada: ada, laptop: laptop, text: text, token: token} = ctx
      node = laptop.node_id

      # The machine is Bob's now, as the control API's events said, and he
      # shares a port of it. He has not signed in on it: that would have
      # ended her token, since a device has one.
      bob = account!()
      {:ok, acme} = SixnetAccounts.Orgs.create(bob, "Acme")

      Repo.update_all(from(d in Device, where: d.node_id == ^node),
        set: [account_id: bob.id, sign_in_expires_at: in_days(30)]
      )

      share = share!(acme, bob, node_id: node)
      if unquote(lapsed?), do: lapse!(laptop)
      personal = SixnetAccounts.Orgs.personal(ada)

      # Her network has no such node any more.
      ControlStub.answer_with(fn
        %{method: "GET"} -> {404, %{error: "not_found"}}
        _other -> :ok
      end)

      ControlStub.full_calls()

      assert text |> cli() |> delete("/cli/v1/device") |> json_response(200) ==
               %{"removed" => node, "in_force" => true}

      # Her token has ended, and what she let go of was her own: the removal
      # names nothing of his, and the control API was asked only what she had.
      assert %CliToken{revoked_at: %DateTime{}} = Repo.get!(CliToken, token.id)

      assert [%Command{account_id: whose, lane: lane, body: body}] =
               Repo.all(from(c in Command, where: c.kind == :remove_device))

      assert {whose, lane, body} == {ada.id, personal.id, %{"node_id" => node}}
      assert ControlStub.calls() == [{"GET", "/networks/#{personal.id}/nodes/#{node}"}]

      # Nothing of his has been touched: the device, and what he shares of it.
      assert %Device{removed_at: nil, account_id: owner} = Repo.get!(Device, node)
      assert owner == bob.id
      assert %{removed_at: nil} = Repo.reload!(share)

      # And he can sign in on it as before.
      ControlStub.answer_with(fn _call -> :ok end)
      {_text, bobs} = cli_login!(bob, %{"node_id" => node})
      assert bobs.node_id == node
    end
  end

  test "a token of the same account on another device, or on none, still works", ctx do
    %{ada: ada, laptop: laptop} = ctx
    desktop = device!(ada, name: "desktop.ada", sign_in_expires_at: in_days(30))
    {on_desktop, _token} = cli_login!(ada, %{"node_id" => desktop.node_id})
    {unbound, _token} = cli_login!(ada)
    lapse!(laptop)

    for text <- [on_desktop, unbound] do
      assert %{"account" => %{"id" => id}} =
               text |> cli() |> get("/cli/v1/me") |> json_response(200)

      assert id == ada.id
    end

    # Which says the laptop has expired, and when.
    assert %{"devices" => devices} =
             on_desktop |> cli() |> get("/cli/v1/devices") |> json_response(200)

    assert [true, false] ==
             for(
               name <- ["laptop.ada", "desktop.ada"],
               device = Enum.find(devices, &(&1["name"] == name)),
               do: device["expired"]
             )
  end

  test "signing in again on the device renews it: the new token works, the old one has ended",
       ctx do
    %{ada: ada, laptop: laptop, text: old} = ctx
    lapse!(laptop)

    assert old |> cli() |> get("/cli/v1/me") |> json_response(401) == %{
             "error" => "device_expired"
           }

    new = login!(ada, laptop)
    refute new == old

    # The login was answered with nothing sent, and its token works here at
    # once. The control API is told by the job the login queued: once, of a
    # time 180 days on.
    assert ControlStub.full_calls() == []
    assert new |> cli() |> get("/cli/v1/me") |> json_response(200)
    assert %{success: 1, failure: 0} = sign_in_jobs!()

    assert [%{method: "PUT", path: path, body: %{"expires_at" => sent} = body}] =
             ControlStub.full_calls()

    assert path == "/nodes/#{laptop.node_id}/claim-expiry"
    assert Map.keys(body) == ["expires_at"]
    {:ok, sent, 0} = DateTime.from_iso8601(sent)
    assert_in_delta DateTime.diff(sent, DateTime.utc_now()), 180 * @day, 60

    # The replacement reads and writes.
    node = laptop.node_id

    assert %{"token" => %{"node_id" => ^node}} =
             new |> cli() |> get("/cli/v1/me") |> json_response(200)

    assert %{"node_id" => ^node} =
             new |> cli() |> put("/cli/v1/device", %{"node_id" => node}) |> json_response(200)

    assert %{"devices" => [%{"expired" => false, "this_device" => true}]} =
             new |> cli() |> get("/cli/v1/devices") |> json_response(200)

    # The saved one was ended by the login, as any earlier token of the device is.
    assert old |> cli() |> get("/cli/v1/me") |> json_response(401) == %{"error" => "unauthorized"}
  end

  # What `6net devices` shows. The period may be made shorter between two
  # logins, or longer: a login never shows an earlier time than the one before.
  for {days, moves} <- [{30, "is left where it was"}, {365, "moves later"}] do
    test "the time `GET /cli/v1/devices` gives #{moves} at a login once the period is #{days} days",
         ctx do
      %{ada: ada, laptop: laptop, text: text} = ctx

      shown = fn text ->
        assert %{"devices" => [%{"expired" => false, "sign_in_expires_at" => at}]} =
                 text |> cli() |> get("/cli/v1/devices") |> json_response(200)

        {:ok, at, 0} = DateTime.from_iso8601(at)
        at
      end

      before = shown.(text)
      assert_in_delta DateTime.diff(before, DateTime.utc_now()), 180 * @day, 60

      Application.put_env(:sixnet_accounts, SixnetAccounts.Cli.DeviceExpiry, days: unquote(days))
      on_exit(fn -> Application.delete_env(:sixnet_accounts, SixnetAccounts.Cli.DeviceExpiry) end)

      fresh = login!(ada, laptop)
      after_login = shown.(fresh)

      if unquote(days) < 180 do
        assert after_login == before
        assert ControlStub.full_calls() == []
      else
        assert DateTime.compare(after_login, before) == :gt
        assert_in_delta DateTime.diff(after_login, DateTime.utc_now()), unquote(days) * @day, 60
      end

      # And the token it had has ended, as at any login on the device.
      assert text |> cli() |> get("/cli/v1/me") |> json_response(401) == %{
               "error" => "unauthorized"
             }
    end
  end

  test "a login nobody approved, or that somebody else did, leaves it lapsed", ctx do
    %{laptop: laptop, text: text} = ctx
    lapse!(laptop)
    ControlStub.expect_silence()

    started =
      build_conn()
      |> post("/oauth/device_authorization", %{
        "client_id" => "6net-cli",
        "device_label" => "laptop",
        "node_id" => laptop.node_id
      })
      |> json_response(200)

    poll = fn ->
      post(build_conn(), "/oauth/token", %{
        "grant_type" => device_grant(),
        "client_id" => "6net-cli",
        "device_code" => started["device_code"]
      })
    end

    assert %{"error" => "authorization_pending"} = json_response(poll.(), 400)

    assert text |> cli() |> get("/cli/v1/me") |> json_response(401) == %{
             "error" => "device_expired"
           }

    # Whoever has the laptop signs in as themselves: it is not their device.
    thief = account!()
    stolen = login!(thief, laptop)

    assert %{"token" => %{"node_id" => nil}, "account" => %{"id" => id}} =
             stolen |> cli() |> get("/cli/v1/me") |> json_response(200)

    assert id == thief.id

    assert text |> cli() |> get("/cli/v1/me") |> json_response(401) == %{
             "error" => "device_expired"
           }

    assert %Device{sign_in_expiry_send: nil} = Repo.get!(Device, laptop.node_id)
  end

  test "the home page says when each device's sign-in lapses, or that it has", ctx do
    %{ada: ada, laptop: laptop} = ctx
    device!(ada, name: "old.ada")
    conn = sign_in(build_conn(), ada.email)

    page = conn |> get("/") |> html_response(200)
    assert page =~ "Signed in until"
    refute page =~ "Sign-in expired"

    lapse!(laptop)
    page = conn |> get("/") |> html_response(200)
    assert page =~ "Sign-in expired. Run 6net login on this device to bring it back."
  end
end
