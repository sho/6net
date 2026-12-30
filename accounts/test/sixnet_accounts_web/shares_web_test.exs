defmodule SixnetAccountsWeb.SharesWebTest do
  use SixnetAccountsWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccounts.Orgs.Share

  setup do
    ControlStub.answer_with(fn _call -> :ok end)

    bob = account!()
    {:ok, acme} = Orgs.create(bob, "Acme")
    assert Lanes.deliver(acme.id) == :done

    ada = account!()
    {:ok, _invite, invite} = Invites.create(bob, acme.id, nil)
    {:ok, :joined, _org} = Invites.accept(ada, invite, unique_caller())
    assert Lanes.deliver(acme.id) == :done

    {text, token} = cli_login!(ada)
    laptop = device!(ada)
    bind!(token, laptop.node_id)
    addressed!(laptop.node_id, acme)
    ControlStub.full_calls()

    %{ada: ada, bob: bob, acme: Repo.reload!(acme), text: text, laptop: laptop.node_id}
  end

  defp bind!(token, node_id),
    do: Repo.update_all(from(t in CliToken, where: t.id == ^token.id), set: [node_id: node_id])

  defp addressed!(node_id, org) do
    now = DateTime.utc_now()

    Repo.insert_all(DeviceAddress, [
      %{node_id: node_id, org_id: org.id, address: "fd06::1", inserted_at: now, updated_at: now}
    ])
  end

  defp cli(text), do: build_conn() |> put_req_header("authorization", "Bearer " <> text)

  defp share(text, body), do: text |> cli() |> put("/cli/v1/device/shares", body)
  defp unshare(text, body), do: text |> cli() |> delete("/cli/v1/device/shares", body)

  defp commands(kind), do: Repo.all(from(c in Command, where: c.kind == ^kind, order_by: c.seq))

  describe "sharing" do
    test "opens a port in one organisation, in force at once", ctx do
      answer =
        ctx.text
        |> share(%{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})
        |> json_response(200)

      assert answer == %{
               "org" => %{"id" => ctx.acme.id, "slug" => ctx.acme.slug, "name" => "Acme"},
               "node_id" => ctx.laptop,
               "port" => 22,
               "kind" => "ssh",
               "gateway_access" => false,
               "in_force" => true
             }

      service = ControlStub.service_id()

      assert [
               %{
                 method: "PUT",
                 path: "/networks/" <> path,
                 body: %{"kind" => "ssh"},
                 actor: %{kind: "user", id: actor}
               },
               %{method: "PUT", path: approval}
             ] = ControlStub.full_calls()

      assert path == "#{ctx.acme.id}/nodes/#{ctx.laptop}/services/22"
      assert approval == "/networks/#{ctx.acme.id}/services/#{service}/approval"
      assert actor == ctx.ada.id
      assert [%Share{service_id: ^service, removed_at: nil}] = Repo.all(Share)
    end

    test "says that `api` lets 6net's gateway in, and `ssh` and `desk` do not", ctx do
      for {kind, port, gateway} <- [{"api", 8080, true}, {"desk", 7000, false}] do
        assert %{"kind" => ^kind, "gateway_access" => ^gateway, "in_force" => true} =
                 ctx.text
                 |> share(%{"org" => ctx.acme.slug, "port" => port, "kind" => kind})
                 |> json_response(200)
      end
    end

    test "the same share again is asked for again; another kind on the port is refused", ctx do
      body = %{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"}
      assert %{"in_force" => true} = ctx.text |> share(body) |> json_response(200)
      first = ControlStub.full_calls()
      [before] = Repo.all(Share)

      assert %{"in_force" => true} = ctx.text |> share(body) |> json_response(200)
      again = ControlStub.full_calls()
      assert Enum.map(again, &{&1.method, &1.path}) == Enum.map(first, &{&1.method, &1.path})
      # A call of its own, not the first one's answer over again.
      assert MapSet.disjoint?(MapSet.new(first, & &1.key), MapSet.new(again, & &1.key))
      assert Enum.all?(again, &(&1.actor.id == ctx.ada.id))

      # The same share, and when it was last asked for.
      assert [share] = Repo.all(Share)
      assert %{share | updated_at: before.updated_at} == before
      assert DateTime.after?(share.updated_at, before.updated_at)

      assert %{"error" => "port_taken"} =
               ctx.text |> share(%{body | "kind" => "api"}) |> json_response(409)

      assert length(commands(:share_port)) == 2
    end

    test "again while it is on its way, it is not asked for twice", ctx do
      body = %{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"}
      hold_lane!(ctx.acme)
      assert %{"in_force" => false} = ctx.text |> share(body) |> json_response(200)
      [before] = Repo.all(Share)
      assert %{"in_force" => false} = ctx.text |> share(body) |> json_response(200)
      assert [%Command{state: :queued}] = commands(:share_port)
      assert [share] = Repo.all(Share)
      assert DateTime.after?(share.updated_at, before.updated_at)
    end

    test "again, after one whose answer was lost, it is in force by an answer of its own", ctx do
      body = %{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"}

      # What the first one is told when it is sent again: that it was done, or
      # that the service it made was removed since.
      for first_told <- [:ok, {409, %{error: "service_removed"}}] do
        Repo.delete_all(from(c in Command, where: c.kind == :share_port))
        Repo.delete_all(Share)

        ControlStub.answer_with(fn call ->
          if call.path =~ "/approval", do: :no_answer, else: :ok
        end)

        assert %{"in_force" => false} = ctx.text |> share(body) |> json_response(200)
        [%Command{id: first, state: :unanswered}] = commands(:share_port)
        Repo.update_all(from(c in Command, where: c.id == ^first), set: [next_attempt_at: nil])

        ControlStub.answer_with(fn call ->
          if call.path =~ "/approval" and call.key =~ first, do: first_told, else: :ok
        end)

        ControlStub.full_calls()
        assert %{"in_force" => true} = ctx.text |> share(body) |> json_response(200)
        keys = for call <- ControlStub.full_calls(), call.path =~ "/approval", do: call.key
        assert Enum.any?(keys, &(not (&1 =~ first)))
        assert [%Share{removed_at: nil}] = Repo.all(Share)
      end
    end

    test "again, it is not taken for another port that is on its way", ctx do
      body = %{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"}
      assert %{"in_force" => true} = ctx.text |> share(body) |> json_response(200)
      hold_lane!(ctx.acme)
      ctx.text |> share(%{body | "port" => 80}) |> json_response(200)
      ctx.text |> share(body) |> json_response(200)
      assert [22, 80, 22] = for(command <- commands(:share_port), do: command.body["port"])
    end

    test "again, and refused, the port is not shared", ctx do
      body = %{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"}
      assert %{"in_force" => true} = ctx.text |> share(body) |> json_response(200)

      ControlStub.answer_with(fn call ->
        if call.path =~ "/services/", do: {409, %{error: "node_not_active"}}, else: :ok
      end)

      assert %{"error" => "device_not_in_org"} = ctx.text |> share(body) |> json_response(409)
      assert [%Share{removed_at: %DateTime{}}] = Repo.all(Share)
    end

    test "refuses what is not a share of this device in a named organisation", ctx do
      for body <- [
            %{"port" => 22, "kind" => "ssh"},
            %{"org" => ctx.acme.slug, "port" => 22},
            %{"org" => ctx.acme.slug, "port" => 22, "kind" => "db"},
            %{"org" => ctx.acme.slug, "port" => 0, "kind" => "ssh"},
            %{"org" => ctx.acme.slug, "port" => 65_536, "kind" => "ssh"},
            %{"org" => ctx.acme.slug, "port" => "ssh", "kind" => "ssh"}
          ] do
        assert %{"error" => "invalid_request"} = ctx.text |> share(body) |> json_response(400)
      end

      # An organisation she is not in, or that does not exist.
      {:ok, other} = Orgs.create(ctx.bob, "Other")

      for slug <- [other.slug, "nowhere-12345"] do
        assert %{"error" => "not_found"} =
                 ctx.text
                 |> share(%{"org" => slug, "port" => 22, "kind" => "ssh"})
                 |> json_response(404)
      end

      assert commands(:share_port) == []
    end

    test "needs a token bound to its device", ctx do
      {text, _token} = cli_login!(ctx.ada)

      assert %{"error" => "not_joined"} =
               text
               |> share(%{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})
               |> json_response(409)

      assert %{"error" => "not_joined"} =
               text |> unshare(%{"org" => ctx.acme.slug, "port" => 22}) |> json_response(409)
    end

    # Bob had the laptop before her, and the token he left on it is still
    # bound to it. The device is hers, and so are its shares.
    test "and unsharing need the device to be the token's account's", ctx do
      assert %{"in_force" => true} =
               ctx.text
               |> share(%{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})
               |> json_response(200)

      # Her own token on it has ended since.
      Repo.update_all(from(t in CliToken, where: t.node_id == ^ctx.laptop),
        set: [revoked_at: DateTime.utc_now()]
      )

      {his_text, his} = cli_login!(ctx.bob)
      bind!(his, ctx.laptop)
      before = Repo.aggregate(Command, :count)
      ControlStub.full_calls()

      assert %{"error" => "not_joined"} =
               his_text
               |> share(%{"org" => ctx.acme.slug, "port" => 8080, "kind" => "api"})
               |> json_response(409)

      assert %{"error" => "not_joined"} =
               his_text |> unshare(%{"org" => ctx.acme.slug, "port" => 22}) |> json_response(409)

      assert [%Share{port: 22, account_id: hers, removed_at: nil}] = Repo.all(Share)
      assert hers == ctx.ada.id
      assert Repo.aggregate(Command, :count) == before
      assert ControlStub.full_calls() == []

      # Once the row says the device has left her, it is not hers to keep
      # him from: that is for the control API to say.
      Repo.update_all(from(d in SixnetAccounts.Orgs.Device, where: d.node_id == ^ctx.laptop),
        set: [removed_at: DateTime.utc_now()]
      )

      assert %{"in_force" => _either} =
               his_text
               |> share(%{"org" => ctx.acme.slug, "port" => 8080, "kind" => "api"})
               |> json_response(200)
    end

    test "needs her membership to be in force there", ctx do
      eve = account!()
      {:ok, _invite, invite} = Invites.create(ctx.bob, ctx.acme.id, nil)
      {:ok, :joined, _org} = Invites.accept(eve, invite, unique_caller())
      {text, token} = cli_login!(eve)
      node = device!(eve).node_id
      bind!(token, node)
      addressed!(node, ctx.acme)

      # Her "add" has not been delivered.
      assert %{"error" => "org_not_ready"} =
               text
               |> share(%{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})
               |> json_response(409)

      assert commands(:share_port) == []
    end

    test "needs the device to have its address there", ctx do
      {:ok, beta} = Orgs.create(ctx.ada, "Beta")
      assert Lanes.deliver(beta.id) == :done
      ControlStub.full_calls()

      # Not in the events' list, and not there when asked.
      assert %{"error" => "device_not_in_org"} =
               ctx.text
               |> share(%{"org" => beta.slug, "port" => 22, "kind" => "ssh"})
               |> json_response(409)

      assert [%{method: "GET", path: path}] = ControlStub.full_calls()
      assert path == "/networks/#{beta.id}/nodes/#{ctx.laptop}"

      # There already, though the events have not said so yet.
      ControlStub.answer_with(fn
        %{method: "GET", path: "/networks/" <> _rest} ->
          {200, ControlStub.node(ctx.laptop, ctx.ada.id, "fd06::2")}

        call ->
          ControlStub.success(call)
      end)

      assert %{"in_force" => true} =
               ctx.text
               |> share(%{"org" => beta.slug, "port" => 22, "kind" => "ssh"})
               |> json_response(200)
    end

    test "tells the person what the control API refused, and the port stays unshared", ctx do
      for {status, error, said} <- [
            {409, "port_taken", {409, "port_taken"}},
            {409, "node_not_active", {409, "device_not_in_org"}},
            {404, "not_found", {409, "device_not_in_org"}},
            {422, "kind_not_allowed", {422, "kind_not_allowed"}}
          ] do
        ControlStub.answer_with(fn
          %{method: "PUT", path: "/networks/" <> rest} = call ->
            if rest =~ "/services/",
              do: {status, %{error: error}},
              else: ControlStub.success(call)

          call ->
            ControlStub.success(call)
        end)

        {said_status, said_error} = said

        assert %{"error" => ^said_error} =
                 ctx.text
                 |> share(%{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})
                 |> json_response(said_status)

        refute Repo.exists?(from(s in Share, where: is_nil(s.removed_at)))
      end

      assert Commands.lane_status(ctx.acme.id) == :empty
    end

    test "409 service_removed on step 2 approval refuses the share without stopping the lane",
         ctx do
      ControlStub.answer_with(fn
        %{method: "PUT", path: "/networks/" <> rest} = call ->
          if rest =~ "/approval",
            do: {409, %{error: "service_removed"}},
            else: ControlStub.success(call)

        call ->
          ControlStub.success(call)
      end)

      assert %{"error" => "device_not_in_org"} =
               ctx.text
               |> share(%{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})
               |> json_response(409)

      refute Repo.exists?(from(s in Share, where: is_nil(s.removed_at)))
      assert Commands.lane_status(ctx.acme.id) == :empty
    end

    test "undelivered org returns 409 org_not_ready without calling control", ctx do
      {:ok, gamma} = Orgs.create(ctx.ada, "Gamma")
      ControlStub.full_calls()

      assert %{"error" => "org_not_ready"} =
               ctx.text
               |> share(%{"org" => gamma.slug, "port" => 22, "kind" => "ssh"})
               |> json_response(409)

      assert ControlStub.calls() == []
    end

    test "cancelled share command reports taking_effect rather than in_force", ctx do
      {:ok, command} =
        Repo.transact(fn ->
          share =
            Repo.insert!(%Share{
              org_id: ctx.acme.id,
              account_id: ctx.ada.id,
              node_id: ctx.laptop,
              port: 22,
              kind: "ssh"
            })

          {:ok, Commands.share_port(ctx.acme, share, nil)}
        end)

      Repo.update_all(from(c in Command, where: c.id == ^command.id), set: [state: :cancelled])
      assert SixnetAccounts.Cli.Shares.outcome(command) == :taking_effect
    end

    test "one that is refused is not shared, though another port is asked for behind it", ctx do
      hold_lane!(ctx.acme)

      for port <- [22, 80] do
        body = %{"org" => ctx.acme.slug, "port" => port, "kind" => "ssh"}
        assert %{"in_force" => false} = ctx.text |> share(body) |> json_response(200)
      end

      ControlStub.answer_with(fn call ->
        if call.path =~ "/services/22", do: {409, %{error: "node_not_active"}}, else: :ok
      end)

      hold_lane!(ctx.acme, nil)
      assert Lanes.deliver(ctx.acme.id) == :done
      assert [80] = Repo.all(from(s in Share, where: is_nil(s.removed_at), select: s.port))
    end

    test "a lost answer leaves it taking effect, and it lands later", ctx do
      ControlStub.answer_with(fn _call -> :no_answer end)

      assert %{"in_force" => false} =
               ctx.text
               |> share(%{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})
               |> json_response(200)

      ControlStub.answer_with(fn _call -> :ok end)
      Repo.update_all(Command, set: [next_attempt_at: nil])
      assert Lanes.deliver(ctx.acme.id) == :done
      assert [%Command{state: :delivered}] = commands(:share_port)
    end
  end

  describe "unsharing" do
    test "closes it, from a body or a query, and again is nothing", ctx do
      share(ctx.text, %{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})
      ControlStub.full_calls()

      assert ctx.text |> unshare(%{"org" => ctx.acme.slug, "port" => 22}) |> json_response(200) ==
               %{
                 "org" => %{"id" => ctx.acme.id, "slug" => ctx.acme.slug, "name" => "Acme"},
                 "node_id" => ctx.laptop,
                 "port" => 22,
                 "in_force" => true
               }

      assert ControlStub.calls() == [
               {"DELETE", "/networks/#{ctx.acme.id}/services/#{ControlStub.service_id()}"}
             ]

      assert %{"in_force" => true, "port" => 22} =
               ctx.text
               |> cli()
               |> delete("/cli/v1/device/shares?org=#{ctx.acme.slug}&port=22")
               |> json_response(200)

      assert asked() == [reading(ctx)]
      assert length(commands(:unshare_port)) == 1

      assert %{"error" => "invalid_request"} =
               ctx.text |> unshare(%{"org" => ctx.acme.slug}) |> json_response(400)
    end

    test "a share never sent is cancelled, and its removal finds nothing", ctx do
      hold_lane!(ctx.acme)

      assert %{"in_force" => false} =
               ctx.text
               |> share(%{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})
               |> json_response(200)

      assert %{"in_force" => false} =
               ctx.text |> unshare(%{"org" => ctx.acme.slug, "port" => 22}) |> json_response(200)

      assert [%Command{state: :cancelled}] = commands(:share_port)
      assert ControlStub.calls() == []

      on_the_port(ctx, 22, "removed")
      hold_lane!(ctx.acme, nil)
      assert Lanes.deliver(ctx.acme.id) == :done
      assert asked() == [reading(ctx)]
      assert [%Command{state: :delivered}] = commands(:unshare_port)
    end

    test "a share whose first try may have opened the port is closed, whatever stopped the next",
         ctx do
      # The approval's answer is lost, and then the credential is refused.
      ControlStub.answer_with(fn call ->
        if call.path =~ "/approval", do: :no_answer, else: :ok
      end)

      ctx.text
      |> share(%{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})
      |> json_response(200)

      Repo.update_all(Command, set: [next_attempt_at: nil])
      ControlStub.answer_with(fn _call -> {401, %{error: "unauthorized"}} end)
      capture_log(fn -> assert Lanes.deliver(ctx.acme.id) == :paused end)
      assert [%Command{state: :waiting}] = commands(:share_port)

      assert %{"in_force" => false} =
               ctx.text |> unshare(%{"org" => ctx.acme.slug, "port" => 22}) |> json_response(200)

      assert [%Command{state: :cancelled}] = commands(:share_port)
      assert [%Command{state: :queued}] = commands(:unshare_port)

      Repo.update_all(State, set: [paused_at: nil, paused_reason: nil])
      on_the_port(ctx, 22, "approved")
      ControlStub.full_calls()
      assert Lanes.deliver(ctx.acme.id) == :done
      assert asked() == [reading(ctx), closing(ctx)]
    end
  end

  # What the control API has on a port of the laptop in Acme.
  defp on_the_port(ctx, port, state) do
    service = %{
      id: ControlStub.service_id(),
      node_id: ctx.laptop,
      port: port,
      kind: "ssh",
      state: state
    }

    ControlStub.answer_with(fn call ->
      if in_full(call) == reading(ctx), do: {200, %{services: [service]}}, else: :ok
    end)
  end

  # Every call so far, each with its query.
  defp asked, do: Enum.map(ControlStub.full_calls(), &in_full/1)

  defp in_full(%{query: ""} = call), do: {call.method, call.path}
  defp in_full(call), do: {call.method, call.path <> "?" <> call.query}

  defp reading(ctx), do: {"GET", "/networks/#{ctx.acme.id}/services?node_id=#{ctx.laptop}"}

  defp closing(ctx),
    do: {"DELETE", "/networks/#{ctx.acme.id}/services/#{ControlStub.service_id()}"}

  describe "unsharing a port that no share here is for" do
    test "closes what the control API has on it", ctx do
      for state <- ["approved", "declared"] do
        on_the_port(ctx, 22, state)

        assert %{"in_force" => true} =
                 ctx.text
                 |> unshare(%{"org" => ctx.acme.slug, "port" => 22})
                 |> json_response(200)

        # Looked for again as it is closed, and nothing else is asked or made.
        assert asked() == [reading(ctx), reading(ctx), closing(ctx)]
      end

      assert [%Command{state: :delivered} = sent, _second] = commands(:unshare_port)
      assert sent.actor["id"] == ctx.ada.id
      assert sent.account_id == ctx.ada.id
      assert commands(:share_port) == []
      refute Repo.exists?(from(s in Share, where: is_nil(s.removed_at)))
    end

    test "sends nothing where it has nothing there", ctx do
      nothing = [
        fn -> on_the_port(ctx, 22, "removed") end,
        fn -> on_the_port(ctx, 80, "approved") end,
        fn -> ControlStub.answer_with(fn _call -> {404, %{error: "not_found"}} end) end
      ]

      for has <- nothing do
        has.()

        assert %{"in_force" => true} =
                 ctx.text
                 |> unshare(%{"org" => ctx.acme.slug, "port" => 22})
                 |> json_response(200)

        assert asked() == [reading(ctx)]
      end

      assert {commands(:unshare_port), Repo.all(Share)} == {[], []}
    end

    test "says to try again where it does not answer, and writes nothing", ctx do
      for answer <- [:no_answer, {500, %{error: "internal"}}, {200, %{}}, {404, %{}}] do
        ControlStub.answer_with(fn _call -> answer end)

        assert %{"error" => "retry"} =
                 ctx.text
                 |> unshare(%{"org" => ctx.acme.slug, "port" => 22})
                 |> json_response(503)
      end

      assert {commands(:unshare_port), Repo.all(Share)} == {[], []}
    end

    test "is taking effect until it is sent, and asked again is one removal", ctx do
      hold_lane!(ctx.acme)
      on_the_port(ctx, 22, "approved")

      for _twice <- 1..2 do
        assert %{"in_force" => false} =
                 ctx.text
                 |> unshare(%{"org" => ctx.acme.slug, "port" => 22})
                 |> json_response(200)
      end

      assert asked() == [reading(ctx)]
      assert [%Command{state: :queued}] = commands(:unshare_port)
      assert [%Share{port: 22, kind: "ssh", removed_at: %DateTime{}}] = Repo.all(Share)
    end

    test "closes it though it was asked for here meanwhile, and that was never sent", ctx do
      body = %{"org" => ctx.acme.slug, "port" => 22}

      for kind <- ["ssh", "api"] do
        on_the_port(ctx, 22, "approved")
        hold_lane!(ctx.acme)
        ctx.text |> share(Map.put(body, "kind", kind)) |> json_response(200)
        assert %{"in_force" => false} = ctx.text |> unshare(body) |> json_response(200)
        assert %Command{state: :cancelled} = List.last(commands(:share_port))

        ControlStub.full_calls()
        hold_lane!(ctx.acme, nil)
        assert Lanes.deliver(ctx.acme.id) == :done
        assert asked() == [reading(ctx), closing(ctx)]
      end
    end

    test "says to try again where what it answers cannot be read", ctx do
      service = %{port: 22, kind: "ssh", state: "approved"}

      for unread <- [1, %{}, Map.delete(service, :kind), %{service | port: "22"}] do
        ControlStub.answer_with(fn _call -> {200, %{services: [unread]}} end)

        assert %{"error" => "retry"} =
                 ctx.text
                 |> unshare(%{"org" => ctx.acme.slug, "port" => 22})
                 |> json_response(503)
      end

      assert {commands(:unshare_port), Repo.all(Share)} == {[], []}
    end

    test "asks nothing of an organisation the person is not in", ctx do
      {:ok, theirs} = Orgs.create(account!("mallory@example.com"), "Theirs")
      ControlStub.full_calls()

      assert %{"error" => "not_found"} =
               ctx.text |> unshare(%{"org" => theirs.slug, "port" => 22}) |> json_response(404)

      assert asked() == []
    end
  end

  # Nothing is sent in it until it is let go on.
  defp hold_lane!(org, stopped_at \\ DateTime.utc_now()) do
    Repo.insert_all(SixnetAccounts.Control.Lane, [%{lane: org.id, next_seq: 1}],
      on_conflict: [set: [stopped_at: stopped_at]],
      conflict_target: :lane
    )
  end

  describe "unsharing what was asked for again" do
    test "closes the port though the second asking was not sent", ctx do
      body = %{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"}

      for first <- [:delivered, :unanswered] do
        Repo.delete_all(Command)
        Repo.delete_all(Share)
        # Her "add", which sharing goes by.
        command = add!(ctx.acme, ctx.ada)
        Repo.update_all(from(c in Command, where: c.id == ^command.id), set: [state: :delivered])

        if first == :unanswered, do: ControlStub.answer_with(fn _call -> :no_answer end)
        share(ctx.text, body)
        ControlStub.answer_with(fn _call -> :ok end)
        assert [%Command{state: ^first} = sent] = commands(:share_port)

        # An operator's reconciliation puts another in the place of one that
        # was sent and never answered.
        if first == :unanswered do
          Repo.update_all(from(c in Command, where: c.id == ^sent.id), set: [state: :cancelled])
        end

        hold_lane!(ctx.acme)
        assert %{"in_force" => false} = ctx.text |> share(body) |> json_response(200)
        assert [_first, %Command{state: :queued}] = commands(:share_port)
        ControlStub.full_calls()

        ctx.text |> unshare(%{"org" => ctx.acme.slug, "port" => 22}) |> json_response(200)
        assert [_first, %Command{state: :cancelled}] = commands(:share_port)
        assert [%Command{state: :queued}] = commands(:unshare_port)

        hold_lane!(ctx.acme, nil)
        assert Lanes.deliver(ctx.acme.id) == :done
        assert [%Command{state: :delivered}] = commands(:unshare_port)
      end
    end
  end

  describe "unsharing what a reconciliation kept" do
    test "closes the port, though no asking for it is known to have been sent", ctx do
      body = %{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"}
      assert %{"in_force" => true} = ctx.text |> share(body) |> json_response(200)

      # As this service's database had it before it was sent, and reconciled.
      Repo.update_all(from(c in Command, where: c.kind == :share_port),
        set: [state: :cancelled, first_sent_at: nil]
      )

      hold_lane!(ctx.acme)
      ctx.text |> share(body) |> json_response(200)
      ctx.text |> unshare(%{"org" => ctx.acme.slug, "port" => 22}) |> json_response(200)
      assert [%Command{state: :queued}] = commands(:unshare_port)
    end
  end

  describe "leaving, removal and closing" do
    test "leaving withdraws the share, a share not sent is cancelled, and rejoining restores none",
         ctx do
      share(ctx.text, %{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})

      # A second share, not sent yet.
      {:ok, unsent} =
        Repo.transact(fn ->
          share =
            Repo.insert!(%Share{
              org_id: ctx.acme.id,
              account_id: ctx.ada.id,
              node_id: ctx.laptop,
              port: 80,
              kind: "api"
            })

          {:ok, Commands.share_port(ctx.acme, share, nil)}
        end)

      {:ok, _org} = Orgs.leave(ctx.ada, ctx.acme.id)

      refute Repo.exists?(from(s in Share, where: is_nil(s.removed_at)))
      assert Repo.reload!(unsent).state == :cancelled
      assert commands(:unshare_port) == []
      ControlStub.full_calls()
      assert Lanes.deliver(ctx.acme.id) == :done
      assert ControlStub.calls() == [{"DELETE", "/networks/#{ctx.acme.id}/members/#{ctx.ada.id}"}]

      {:ok, _invite, invite} = Invites.create(ctx.bob, ctx.acme.id, nil)
      {:ok, :joined, _org} = Invites.accept(ctx.ada, invite, unique_caller())
      assert Lanes.deliver(ctx.acme.id) == :done
      refute Repo.exists?(from(s in Share, where: is_nil(s.removed_at)))

      refute Enum.any?(ControlStub.calls(), fn {_method, path} -> path =~ "/services" end)
    end

    test "being removed, or removing the device, cancels a share not sent", ctx do
      write = fn port ->
        {:ok, command} =
          Repo.transact(fn ->
            share =
              Repo.insert!(%Share{
                org_id: ctx.acme.id,
                account_id: ctx.ada.id,
                node_id: ctx.laptop,
                port: port,
                kind: "ssh"
              })

            {:ok, Commands.share_port(ctx.acme, share, nil)}
          end)

        command
      end

      first = write.(22)
      {:ok, _lane} = SixnetAccounts.Cli.Devices.remove(ctx.ada, ctx.laptop)
      assert Repo.reload!(first).state == :cancelled

      second = write.(23)
      {:ok, _org} = Orgs.remove_member(ctx.bob, ctx.acme.id, ctx.ada.id)
      assert Repo.reload!(second).state == :cancelled
      refute Repo.exists?(from(s in Share, where: is_nil(s.removed_at)))
    end

    test "closing the account cancels a share not sent, and its removal still goes", ctx do
      {:ok, command} =
        Repo.transact(fn ->
          share =
            Repo.insert!(%Share{
              org_id: ctx.acme.id,
              account_id: ctx.ada.id,
              node_id: ctx.laptop,
              port: 22,
              kind: "ssh"
            })

          {:ok, Commands.share_port(ctx.acme, share, nil)}
        end)

      assert {:ok, _lanes} = Closing.close(ctx.ada.id, :deleted)
      assert Repo.reload!(command).state == :cancelled
      assert [%Command{state: :queued}] = commands(:remove_member)
    end

    test "closing an org withdraws live shares and cancels unsent share commands", ctx do
      share(ctx.text, %{"org" => ctx.acme.slug, "port" => 22, "kind" => "ssh"})

      {:ok, unsent} =
        Repo.transact(fn ->
          share =
            Repo.insert!(%Share{
              org_id: ctx.acme.id,
              account_id: ctx.ada.id,
              node_id: ctx.laptop,
              port: 80,
              kind: "api"
            })

          {:ok, Commands.share_port(ctx.acme, share, nil)}
        end)

      assert {:ok, _org} = Orgs.close(ctx.bob, ctx.acme.id)
      refute Repo.exists?(from(s in Share, where: is_nil(s.removed_at)))
      assert Repo.reload!(unsent).state == :cancelled
    end
  end

  describe "what is shared now" do
    test "is read from the control API, on the device list and the home page", ctx do
      ControlStub.answer_with(fn
        %{method: "GET", path: "/networks/" <> rest} = call ->
          if rest == "#{ctx.acme.id}/nodes" do
            node =
              ControlStub.node(ctx.laptop, ctx.ada.id, "fd06::1", %{
                "services" => [
                  %{
                    "id" => UUIDv7.generate(),
                    "kind" => "ssh",
                    "port" => 22,
                    "state" => "approved"
                  },
                  %{
                    "id" => UUIDv7.generate(),
                    "kind" => "api",
                    "port" => 80,
                    "state" => "removed"
                  },
                  %{
                    "id" => UUIDv7.generate(),
                    "kind" => "db",
                    "port" => 5432,
                    "state" => "approved"
                  }
                ]
              })

            {200, %{nodes: [node]}}
          else
            ControlStub.success(call)
          end

        call ->
          ControlStub.success(call)
      end)

      assert %{"devices" => [%{"shares" => shares}]} =
               ctx.text |> cli() |> get("/cli/v1/devices") |> json_response(200)

      assert shares == [
               %{
                 "org_id" => ctx.acme.id,
                 "slug" => ctx.acme.slug,
                 "name" => "Acme",
                 "port" => 22,
                 "kind" => "ssh"
               }
             ]

      home = build_conn() |> sign_in(ctx.ada.email) |> get("/") |> html_response(200)
      assert home =~ "Port 22 (ssh) shared with your devices in Acme"

      # When nothing is shared, it says so.
      ControlStub.answer_with(fn call -> ControlStub.success(call) end)

      assert %{"devices" => [%{"shares" => []}]} =
               ctx.text |> cli() |> get("/cli/v1/devices") |> json_response(200)

      assert build_conn() |> sign_in(ctx.ada.email) |> get("/") |> html_response(200) =~
               "Sharing is off"
    end
  end
end
