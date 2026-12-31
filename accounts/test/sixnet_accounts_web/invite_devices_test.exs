defmodule SixnetAccountsWeb.InviteDevicesTest do
  @moduledoc """
  The page of an invitation: which of somebody's devices come in with them, what
  is sent of that and when, and that nobody joins before it was done.
  """

  use SixnetAccountsWeb.ConnCase, async: false

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Control
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Invite
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccountsWeb.InviteHTML

  @unreadable [
    :no_answer,
    {404, %{error: "not_found"}},
    {404, %{errors: %{detail: "Not Found"}}},
    {403, %{error: "read_only"}},
    {500, %{error: "unavailable"}},
    {200, %{}},
    {:text, 200, "<html></html>"}
  ]

  # Bob owns Acme and has a device. Ada has two, and holds an invitation to it.
  setup do
    {_bob_conn, bob} = signed_in("bob@example.com")
    {conn, ada} = signed_in("ada@example.com")
    {:ok, acme} = Orgs.create(bob, "Acme")
    control(%{})
    :in_force = Control.deliver([acme.id])
    acme = Repo.reload!(acme)
    {:ok, _invite, token} = Invites.create(bob, acme.id, "ada@example.com")

    ctx = %{
      acme: acme,
      bob: bob,
      ada: ada,
      token: token,
      conn: hold(conn, token),
      laptop: joined!(ada, "ada-laptop"),
      phone: joined!(ada, "ada-phone"),
      bobs: joined!(bob, "bob-laptop")
    }

    control(%{})
    ctx
  end

  defp signed_in(email) do
    conn = sign_in(build_conn(), email)
    {conn, Repo.get_by!(Account, email: email)}
  end

  defp hold(conn, token), do: conn |> post("/invites", %{"token" => token}) |> recycle()

  defp joined!(account, name, fields \\ []) do
    device = unlisted!(account, name, fields)
    listed!(device, account)
    device
  end

  defp unlisted!(account, name, fields \\ []) do
    id = UUIDv7.generate()
    claim = ControlStub.claim_of(id)
    device!(account, [node_id: id, name: name, enrollment_id: claim] ++ fields)
  end

  defp listed!(device, account) do
    now = DateTime.utc_now()

    Repo.insert_all(DeviceAddress, [
      %{
        node_id: device.node_id,
        org_id: Orgs.personal(account).id,
        address: "fd06::1",
        inserted_at: now,
        updated_at: now
      }
    ])
  end

  # Answers each call named by its method and path as given, or by its path
  # alone, and any other as usual.
  defp control(answers) do
    ControlStub.answer_with(fn %{method: method, path: path} ->
      answers[{method, path}] || answers[path] || :ok
    end)

    ControlStub.calls()
    :ok
  end

  defp absences(ctx, devices, org \\ nil) do
    rows =
      for device <- devices,
          do: %{
            network_id: (org || ctx.acme).id,
            node_id: device.node_id,
            enrollment_id: device.enrollment_id
          }

    %{"/people/#{ctx.ada.id}/absences" => {200, %{absences: rows}}}
  end

  defp asks(ctx, answer), do: %{"/networks/#{ctx.acme.id}" => answer}
  defp absence_path(ctx, device), do: "/networks/#{ctx.acme.id}/nodes/#{device.node_id}/absence"
  defp member_path(ctx), do: "/networks/#{ctx.acme.id}/members/#{ctx.ada.id}"

  defp page(conn, status \\ 200),
    do: conn |> get("/invites/confirm") |> html_response(status)

  # The form as the page has it, each box as it is ticked there.
  defp form(page) do
    for [input, id, field, value] <-
          Regex.scan(
            ~r/<input [^>]*name="devices\[([^\]]+)\]\[(\w+)\]" value="([^"]*)"[^>]*>/,
            page
          ),
        field != "in" or input =~ " checked>" or (input =~ ~s(type="hidden") and value == "1"),
        reduce: %{},
        do: (form -> Map.update(form, id, %{field => value}, &Map.put(&1, field, value)))
  end

  defp tick(form, device), do: put_in(form, [device.node_id, "in"], "1")
  defp untick(form, device), do: update_in(form, [device.node_id], &Map.delete(&1, "in"))
  defp ticked(form), do: for({id, %{"in" => "1"}} <- form, do: id) |> Enum.sort()
  defp ids(devices), do: devices |> Enum.map(& &1.node_id) |> Enum.sort()

  defp join(conn, form, org \\ Repo.get_by!(Org, name: "Acme")),
    do: post(conn, "/invites/accept", %{"org" => org.id, "devices" => form})

  defp member?(ctx), do: Enum.any?(Orgs.members(ctx.acme), &(&1.account_id == ctx.ada.id))
  defp unused?, do: match?([%{accepted_at: nil}], Repo.all(Invite))

  # What was changed, but for the person's own name, which goes with a membership.
  defp changing do
    for call <- ControlStub.full_calls(),
        call.method != "GET" and not String.starts_with?(call.path, "/people/"),
        do: call
  end

  defp changes, do: Enum.map(changing(), &{&1.method, &1.path})

  defp problem(reason), do: reason |> InviteHTML.not_joined() |> elem(1)

  describe "the page" do
    test "lists the person's own devices, each ticked unless they keep it out", ctx do
      other = %Org{id: UUIDv7.generate()}

      for {out, ticked} <- [
            {[], [ctx.laptop, ctx.phone]},
            {[ctx.phone], [ctx.laptop]},
            {[ctx.laptop, ctx.phone], []}
          ] do
        control(absences(ctx, out))
        page = page(ctx.conn)
        form = form(page)
        assert ids([ctx.laptop, ctx.phone]) == Enum.sort(Map.keys(form))
        assert ticked(form) == ids(ticked)
        assert form[ctx.laptop.node_id]["claim"] == ctx.laptop.enrollment_id
        assert page =~ "ada-laptop" and page =~ "ada-phone"
        refute page =~ "bob-laptop"
      end

      # What they keep out of another organisation is not said here.
      control(absences(ctx, [ctx.phone], other))
      assert ticked(form(page(ctx.conn))) == ids([ctx.laptop, ctx.phone])
      assert unused?()
    end

    test "reads in the name of the person, and only reads", ctx do
      page(ctx.conn)
      calls = ControlStub.full_calls()

      assert Enum.sort(Enum.map(calls, &{&1.method, &1.path})) ==
               Enum.sort([
                 {"GET", "/people/#{ctx.ada.id}/absences"},
                 {"GET", "/networks/#{ctx.acme.id}"}
               ])

      for call <- calls do
        assert %{kind: "user", id: id} = call.actor
        assert id == ctx.ada.id
        assert call.role == "read"
      end
    end

    test "says that an owner can take a device out", ctx do
      page = page(ctx.conn)
      assert page =~ "An owner of Acme can take a device of yours out of it."
      assert page =~ "get an address in it, but for any that the organisation has taken out."
    end

    test "says whether an owner lets devices in, and that it could not tell", ctx do
      lets_in = "lets each new device in"
      untold = "could not tell right now whether an owner"

      control(asks(ctx, {200, %{device_approval: true}}))
      page = page(ctx.conn)
      assert page =~ lets_in
      refute page =~ untold

      control(asks(ctx, {200, %{device_approval: false}}))
      page = page(ctx.conn)
      refute page =~ lets_in
      refute page =~ untold

      for answer <- @unreadable ++ [{200, %{device_approval: "no"}}] do
        control(asks(ctx, answer))
        page = page(ctx.conn)
        refute page =~ lets_in
        assert page =~ untold
        assert ticked(form(page)) == ids([ctx.laptop, ctx.phone])
      end
    end

    test "offers nothing where what they keep out was not told", ctx do
      path = "/people/#{ctx.ada.id}/absences"

      for answer <-
            @unreadable ++
              [{200, %{absences: nil}}, {200, %{absences: [%{network_id: ctx.acme.id}]}}] do
        control(%{path => answer})
        page = page(ctx.conn, 503)
        assert page =~ "could not show right now which devices you keep out"
        assert page =~ "unless you keep it out or the organisation has taken it out."
        refute page =~ ~s(action="/invites/accept")
        refute page =~ "ada-laptop"
        assert page =~ ~s(action="/invites/decline")
      end

      # Somebody with no device has nothing that could be missing.
      Repo.update_all(from(d in Device, where: d.account_id == ^ctx.ada.id),
        set: [removed_at: DateTime.utc_now()]
      )

      control(%{path => :no_answer})
      assert form(page(ctx.conn)) == %{}
      refute {"GET", path} in ControlStub.calls()
    end

    test "has no box for one that has not finished joining, nor any for one being removed", ctx do
      unlisted = unlisted!(ctx.ada, "ada-new")
      kept = unlisted!(ctx.ada, "ada-newer")
      {:ok, _lane} = Devices.remove(ctx.ada, ctx.phone.node_id)
      control(absences(ctx, [kept]))
      page = page(ctx.conn)
      form = form(page)

      assert Enum.sort(Map.keys(form)) == ids([ctx.laptop, unlisted, kept])
      assert ticked(form) == ids([ctx.laptop])
      for new <- [unlisted, kept], do: assert(form[new.node_id]["shown"] == "no_choice")
      assert page =~ "comes in with you unless the organisation has taken it out."
      assert page =~ "You keep it out, and it stays out."
      refute page =~ "ada-phone"

      # So nothing is said of either, and the person joins.
      assert ctx.conn |> join(form) |> redirected_to() == "/orgs/#{ctx.acme.slug}"
      assert changes() == [{"PUT", member_path(ctx)}]
    end

    test "asks nothing where the organisation's network is not made yet", ctx do
      Repo.update_all(from(o in Org, where: o.id == ^ctx.acme.id), set: [prefix: nil])
      page = page(ctx.conn)
      assert form(page) == %{}
      assert page =~ "once Acme&#39;s network is ready"
      assert ControlStub.calls() == []
      assert ctx.conn |> join(%{}) |> redirected_to() == "/orgs/#{ctx.acme.slug}"
      assert member?(ctx)
    end

    test "asks nothing of somebody who could not accept it", ctx do
      {eve_conn, eve} = signed_in("eve@example.com")
      joined!(eve, "eve-laptop")
      eve_conn = hold(eve_conn, ctx.token)
      page = page(eve_conn)
      assert page =~ "Join Acme?"
      refute page =~ "eve-laptop"
      refute page =~ "devices["
      assert ControlStub.calls() == []
    end

    test "shows a device's name as text", ctx do
      joined!(ctx.ada, "<b>x</b>")
      page = page(ctx.conn)
      assert page =~ "&lt;b&gt;x"
      refute page =~ "<b>x"
    end
  end

  describe "joining" do
    test "sends nothing about devices that come in as they were shown", ctx do
      joined = join(ctx.conn, form(page(ctx.conn)))
      assert redirected_to(joined) == "/orgs/#{ctx.acme.slug}"
      assert changes() == [{"PUT", member_path(ctx)}]
      assert member?(ctx)
    end

    test "keeps out what is unticked and lets back what is ticked, before they are a member",
         ctx do
      control(absences(ctx, [ctx.phone]))
      form = ctx.conn |> page() |> form() |> untick(ctx.laptop) |> tick(ctx.phone)
      test = self()

      ControlStub.answer_with(fn call ->
        if call.path =~ "/absence", do: send(test, {:member, member?(ctx)})
        :ok
      end)

      ControlStub.calls()
      assert ctx.conn |> join(form) |> redirected_to() == "/orgs/#{ctx.acme.slug}"
      calls = changing()

      assert [
               {"PUT", absence_path(ctx, ctx.laptop)},
               {"DELETE", absence_path(ctx, ctx.phone)},
               {"PUT", member_path(ctx)}
             ] == Enum.map(calls, &{&1.method, &1.path})

      assert_received {:member, false}
      assert_received {:member, false}
      assert member?(ctx)

      for {call, device} <- Enum.zip(calls, [ctx.laptop, ctx.phone]) do
        assert call.body == %{"enrollment_id" => device.enrollment_id}
        assert %{kind: "user", id: id} = call.actor
        assert id == ctx.ada.id
        assert call.role == "manage"
      end

      assert calls |> Enum.map(& &1.key) |> Enum.uniq() |> length() == 3
    end

    test "says again that an unticked device is out, though it was shown so", ctx do
      control(absences(ctx, [ctx.phone]))
      form = form(page(ctx.conn))
      ControlStub.calls()
      join(ctx.conn, form)
      assert changes() == [{"PUT", absence_path(ctx, ctx.phone)}, {"PUT", member_path(ctx)}]
    end

    test "keeps out one that is unticked, whatever the form says it was shown as", ctx do
      form = ctx.conn |> page() |> form() |> untick(ctx.laptop)
      path = absence_path(ctx, ctx.laptop)
      control(%{path => {500, %{error: "unavailable"}}})

      for shown <- ["in", "kept_out", "x", "", nil] do
        join(ctx.conn, put_in(form, [ctx.laptop.node_id, "shown"], shown))
        assert {"PUT", path} in changes()
      end
    end

    test "does not happen where a device could not be kept out or let back", ctx do
      control(absences(ctx, [ctx.phone]))
      shown = form(page(ctx.conn))

      for {form, device, method, absent} <- [
            {untick(shown, ctx.laptop), ctx.laptop, "PUT", true},
            {tick(shown, ctx.phone), ctx.phone, "DELETE", false}
          ],
          answer <- [
            :no_answer,
            {503, %{error: "retry"}},
            {500, %{error: "unavailable"}},
            {404, %{error: "not_found"}},
            {404, %{errors: %{detail: "Not Found"}}},
            {409, %{error: "claim_changed"}},
            {422, %{error: "invalid"}},
            {200, %{}},
            {200, %{absent: not absent}},
            {:text, 200, "<html></html>"}
          ] do
        control(Map.put(absences(ctx, [ctx.phone]), {method, absence_path(ctx, device)}, answer))
        again = join(ctx.conn, form)
        reason = if match?({409, _body}, answer), do: :claim_changed, else: :unsure
        {status, problem} = InviteHTML.not_joined(reason)
        page = html_response(again, status)
        assert page =~ problem
        # It is shown again as they left it.
        assert ticked(form(page)) == ticked(form)
        refute {"PUT", member_path(ctx)} in ControlStub.calls()
        refute member?(ctx)
        assert unused?()
      end

      # The invitation is held still, and works once it can be done.
      control(absences(ctx, [ctx.phone]))
      assert ctx.conn |> join(untick(shown, ctx.laptop)) |> redirected_to() =~ "/orgs/"
      assert member?(ctx)
    end

    test "goes on where what they keep out says that an unanswered keep-out was done", ctx do
      form = ctx.conn |> page() |> form() |> untick(ctx.laptop)
      silent = %{{"PUT", absence_path(ctx, ctx.laptop)} => :no_answer}
      control(Map.merge(absences(ctx, [ctx.laptop]), silent))
      assert ctx.conn |> join(form) |> redirected_to() == "/orgs/#{ctx.acme.slug}"
      assert member?(ctx)
    end

    test "takes nothing back that was done", ctx do
      form = ctx.conn |> page() |> form() |> untick(ctx.laptop) |> untick(ctx.phone)
      control(%{{"PUT", absence_path(ctx, ctx.phone)} => {500, %{error: "unavailable"}}})
      assert ctx.conn |> join(form) |> html_response(503)
      changes = changes()
      assert {"PUT", absence_path(ctx, ctx.laptop)} in changes
      refute Enum.any?(changes, &match?({"DELETE", _path}, &1))

      # Nor when the joining itself is refused.
      ControlStub.answer_with(fn call ->
        if call.path == absence_path(ctx, ctx.phone),
          do: Repo.update_all(Invite, set: [revoked_at: DateTime.utc_now()])

        :ok
      end)

      ControlStub.calls()
      assert ctx.conn |> join(form) |> html_response(410) =~ "does not work any more"
      assert changes() == Enum.map([ctx.laptop, ctx.phone], &{"PUT", absence_path(ctx, &1)})
      refute member?(ctx)
    end

    test "shows the page again, and sends nothing, when the devices are not those it showed",
         ctx do
      form = ctx.conn |> page() |> form() |> untick(ctx.laptop)
      ControlStub.calls()
      new = joined!(ctx.ada, "ada-new")
      again = ctx.conn |> join(form) |> html_response(409)
      assert again =~ problem(:devices_changed)
      assert changes() == []
      refute member?(ctx)
      # What they had chosen stays, and the new one is there to choose for.
      assert ticked(form(again)) == ids([ctx.phone, new])

      # Signed in again it is another claim, and nothing is sent about either.
      claim = UUIDv7.generate()

      Repo.update_all(from(d in Device, where: d.node_id == ^ctx.laptop.node_id),
        set: [enrollment_id: claim]
      )

      again = ctx.conn |> join(form(again)) |> html_response(409)
      assert form(again)[ctx.laptop.node_id]["claim"] == claim
      assert ticked(form(again)) == ids([ctx.phone, new])
      assert changes() == []

      # One that is gone meanwhile is no reason to ask again.
      Repo.update_all(from(d in Device, where: d.node_id == ^new.node_id),
        set: [removed_at: DateTime.utc_now()]
      )

      assert ctx.conn |> join(form(again)) |> redirected_to() == "/orgs/#{ctx.acme.slug}"
      assert {"PUT", absence_path(ctx, ctx.laptop)} in changes()
    end

    test "asks first where the form says nothing of their devices, or nothing that is read",
         ctx do
      node = ctx.laptop.node_id

      for params <- [
            %{},
            %{"devices" => "x"},
            %{"devices" => ["x"]},
            %{"devices" => %{node => "x"}},
            %{"devices" => %{node => %{"claim" => ["x"]}}},
            %{"devices" => %{node => %{"in" => "1"}}}
          ],
          org <- [%{}, %{"org" => ctx.acme.id}] do
        params = Map.merge(params, org)
        assert ctx.conn |> post("/invites/accept", params) |> html_response(409)
        assert changes() == []
        refute member?(ctx)
      end
    end

    test "sends nothing about somebody else's device", ctx do
      form =
        ctx.conn
        |> page()
        |> form()
        |> Map.put(ctx.bobs.node_id, %{
          "claim" => ctx.bobs.enrollment_id,
          "shown" => "in"
        })

      ControlStub.calls()
      join(ctx.conn, form)
      assert changes() == [{"PUT", member_path(ctx)}]
    end

    test "asks where the network was made since the page was opened", ctx do
      Repo.update_all(from(o in Org, where: o.id == ^ctx.acme.id), set: [prefix: nil])
      assert form(page(ctx.conn)) == %{}

      Repo.update_all(from(o in Org, where: o.id == ^ctx.acme.id),
        set: [prefix: ctx.acme.prefix]
      )

      again = ctx.conn |> join(%{}) |> html_response(409)
      assert ticked(form(again)) == ids([ctx.laptop, ctx.phone])
      refute member?(ctx)
    end

    test "sends nothing for an invitation that they cannot accept", ctx do
      {eve_conn, eve} = signed_in("eve@example.com")
      device = joined!(eve, "eve-laptop")
      eve_conn = hold(eve_conn, ctx.token)
      form = %{device.node_id => %{"claim" => device.enrollment_id, "shown" => "in"}}
      refused = join(eve_conn, form)
      assert html_response(refused, 403) =~ "for another address"
      # It stays held for the right one.
      assert refused |> recycle() |> page() =~ "Join Acme?"

      form = ctx.conn |> page() |> form() |> untick(ctx.laptop)
      ControlStub.calls()
      Repo.update_all(Invite, set: [revoked_at: DateTime.utc_now()])
      assert ctx.conn |> join(form) |> html_response(410)
      assert ControlStub.calls() == []
    end

    test "sends nothing for one who is a member already", ctx do
      form = ctx.conn |> page() |> form() |> untick(ctx.laptop)
      membership!(ctx.acme, ctx.ada)
      ControlStub.calls()
      again = join(ctx.conn, form)
      assert redirected_to(again) == "/orgs/#{ctx.acme.slug}"
      said = Phoenix.Flash.get(again.assigns.flash, :info)
      assert said =~ "You are a member of Acme already, so nothing was changed for your devices"
      assert ControlStub.calls() == []
    end

    test "tells a member who chose nothing only that they are one", ctx do
      unlisted!(ctx.ada, "ada-new")
      form = form(page(ctx.conn))
      membership!(ctx.acme, ctx.ada)
      again = join(ctx.conn, form)
      assert Phoenix.Flash.get(again.assigns.flash, :info) == "You are a member of Acme."
    end

    test "asks again where another invitation was opened since", ctx do
      {:ok, zoo} = Orgs.create(ctx.bob, "Zoo")
      :in_force = Control.deliver([zoo.id])
      {:ok, _invite, token} = Invites.create(ctx.bob, zoo.id, nil)
      control(absences(ctx, [ctx.phone]))
      shown = page(ctx.conn)
      assert [_all, org] = Regex.run(~r/name="org" value="([^"]+)"/, shown)
      assert org == ctx.acme.id
      form = shown |> form() |> tick(ctx.phone) |> untick(ctx.laptop)

      # She keeps the phone out of the other one too.
      control(absences(ctx, [ctx.phone], zoo))
      conn = hold(ctx.conn, token)

      # So it is where the form does not say which it is for.
      for org <- [%{"org" => org}, %{}, %{"org" => ""}, %{"org" => %{"id" => zoo.id}}] do
        page =
          conn |> post("/invites/accept", Map.put(org, "devices", form)) |> html_response(409)

        assert page =~ "You have opened another invitation since"
        assert page =~ "Join Zoo?"
        assert ticked(form(page)) == ids([ctx.laptop])
        assert changes() == []
        refute member?(ctx)
        refute Enum.any?(Orgs.members(zoo), &(&1.account_id == ctx.ada.id))
      end
    end

    test "asks somebody with no device again too, where another invitation was opened", ctx do
      {eve_conn, eve} = signed_in("eve@example.com")
      {:ok, zoo} = Orgs.create(ctx.bob, "Zoo")
      {:ok, _invite, token} = Invites.create(ctx.bob, zoo.id, nil)
      eve_conn = hold(eve_conn, token)

      again = post(eve_conn, "/invites/accept", %{"org" => ctx.acme.id})
      assert html_response(again, 409) =~ "You have opened another invitation since"
      refute Enum.any?(Orgs.members(zoo), &(&1.account_id == eve.id))

      # A form that names none, and says nothing of devices, is taken as it was.
      assert eve_conn |> post("/invites/accept", %{}) |> redirected_to() == "/orgs/#{zoo.slug}"
    end

    test "sends the same from there for one let back, and nothing for one with no box", ctx do
      new = unlisted!(ctx.ada, "ada-new")
      control(absences(ctx, [ctx.phone, new]))
      form = ctx.conn |> page() |> form() |> tick(ctx.phone)
      delete = {"DELETE", absence_path(ctx, ctx.phone)}
      control(%{delete => :no_answer, "/people/#{ctx.ada.id}/absences" => :no_answer})
      again = ctx.conn |> join(form) |> html_response(503) |> form()

      control(%{})
      assert ctx.conn |> join(again) |> redirected_to() == "/orgs/#{ctx.acme.slug}"
      assert changes() == [delete, {"PUT", member_path(ctx)}]
    end

    test "keeps what they chose where it could not be told what they keep out", ctx do
      form = ctx.conn |> page() |> form() |> untick(ctx.phone)
      list = "/people/#{ctx.ada.id}/absences"
      put = {"PUT", absence_path(ctx, ctx.phone)}
      control(%{put => :no_answer, list => :no_answer})
      again = ctx.conn |> join(form) |> html_response(503)
      assert again =~ "could not show right now which devices you keep out"
      assert [_all, org] = Regex.run(~r/name="org" value="([^"]+)"/, again)
      assert org == ctx.acme.id
      again = form(again)
      assert again[ctx.phone.node_id]["in"] != "1"
      assert again[ctx.laptop.node_id]["in"] == "1"

      # What is sent from there keeps the device out, and then they join.
      control(%{})
      assert ctx.conn |> join(again) |> redirected_to() == "/orgs/#{ctx.acme.slug}"
      assert changes() == [put, {"PUT", member_path(ctx)}]
    end

    test "leaves out what they kept out on its own page since, when it asks again", ctx do
      form = form(page(ctx.conn))
      new = joined!(ctx.ada, "ada-new")
      control(absences(ctx, [ctx.phone]))
      again = ctx.conn |> join(form) |> html_response(409) |> form()
      assert ticked(again) == ids([ctx.laptop, new])
      ControlStub.calls()
      join(ctx.conn, again)
      refute {"DELETE", absence_path(ctx, ctx.phone)} in changes()
    end

    test "asks again where a device that comes in was signed in again since", ctx do
      form = ctx.conn |> page() |> form() |> untick(ctx.laptop)
      ControlStub.calls()

      Repo.update_all(from(d in Device, where: d.node_id == ^ctx.phone.node_id),
        set: [enrollment_id: UUIDv7.generate()]
      )

      assert ctx.conn |> join(form) |> html_response(409) =~ problem(:devices_changed)
      assert changes() == []
      refute member?(ctx)
    end

    test "has a device ticked that there was nothing to choose for before", ctx do
      new = unlisted!(ctx.ada, "ada-new")
      form = form(page(ctx.conn))
      assert form[new.node_id]["shown"] == "no_choice"
      listed!(new, ctx.ada)
      another = joined!(ctx.ada, "ada-newer")
      again = ctx.conn |> join(form) |> html_response(409) |> form()
      assert ticked(again) == ids([ctx.laptop, ctx.phone, new, another])
    end

    test "never names a device by no claim", ctx do
      old = joined!(ctx.ada, "ada-old", enrollment_id: nil)
      find = "/networks/#{Orgs.personal(ctx.ada).id}/nodes/#{old.node_id}"
      form = ctx.conn |> page() |> form() |> untick(old)
      assert form[old.node_id]["claim"] == ""
      ControlStub.calls()

      # The control API does not say which it is.
      assert ctx.conn |> join(form) |> html_response(503)
      assert changes() == []
      refute member?(ctx)

      control(%{find => {200, ControlStub.node(old.node_id, ctx.ada.id, "fd06::1")}})
      assert ctx.conn |> join(form) |> redirected_to() == "/orgs/#{ctx.acme.slug}"

      assert [%{method: "PUT", body: %{"enrollment_id" => claim}} | _more] =
               changing()

      assert claim == ControlStub.claim_of(old.node_id)
    end
  end
end
