defmodule SixnetAccountsWeb.TakeOutWebTest do
  @moduledoc """
  Taking a device out of an organisation and letting it back: who may, in whose
  name each call is made, what of the control API's answers is shown, and what
  becomes of what the device shares.
  """

  use SixnetAccountsWeb.ConnCase, async: false

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccountsWeb.ApprovalHTML

  @unreadable [
    :no_answer,
    {404, %{errors: %{detail: "Not Found"}}},
    {403, %{error: "read_only"}},
    {500, %{error: "unavailable"}},
    {200, %{}},
    {:text, 200, "<html></html>"}
  ]

  @not_there {404, %{error: "not_found"}}

  # Bob owns Acme, which Ada and Cy are members of. Eve is not. Each has a
  # device, and those of the members are in.
  setup do
    {bob_conn, bob} = signed_in("bob@example.com")
    {ada_conn, ada} = signed_in("ada@example.com")
    {eve_conn, eve} = signed_in("eve@example.com")
    cy = account!("cyrus.the.elder@example.com")

    org =
      Repo.insert!(%Org{
        name: "Acme",
        slug: "acme",
        personal: false,
        prefix: ControlStub.prefix(nil),
        network_requested_at: DateTime.utc_now()
      })

    membership!(org, bob, role: :owner)
    membership!(org, ada)
    membership!(org, cy)

    devices =
      for {who, account} <- [bob: bob, ada: ada, cy: cy, eve: eve], into: %{} do
        {who, device!(account, name: "#{who}-laptop").node_id}
      end

    for who <- [:bob, :ada, :cy], do: addressed!(devices[who], org)

    ctx = %{
      org: org,
      bob: bob,
      ada: ada,
      cy: cy,
      eve: eve,
      bob_conn: bob_conn,
      ada_conn: ada_conn,
      eve_conn: eve_conn,
      devices: devices
    }

    control(ctx, %{})
    ctx
  end

  defp signed_in(email) do
    conn = sign_in(build_conn(), email)
    {conn, Repo.get_by!(Account, email: email)}
  end

  defp addressed!(node_id, org) do
    now = DateTime.utc_now()

    Repo.insert_all(DeviceAddress, [
      %{node_id: node_id, org_id: org.id, address: "fd06::1", inserted_at: now, updated_at: now}
    ])
  end

  defp net(ctx, rest \\ ""), do: "/networks/#{ctx.org.id}#{rest}"
  defp node_path(ctx, who), do: net(ctx, "/nodes/#{ctx.devices[who]}")
  defp place(ctx, who), do: node_path(ctx, who) <> "/place"

  # The control API of an organisation that asks, with every member's device in,
  # answering each path as given and any other as usual.
  defp control(ctx, answers) do
    usual =
      for who <- [:bob, :ada, :cy], into: %{net(ctx) => {200, %{device_approval: true}}} do
        {node_path(ctx, who), {200, node(ctx, who)}}
      end

    answers = Map.merge(usual, answers)
    ControlStub.answer_with(fn %{path: path} -> answers[path] || :ok end)
    ControlStub.calls()
    :ok
  end

  defp node(ctx, who), do: ControlStub.node(ctx.devices[who], Map.fetch!(ctx, who).id, "fd06::1")

  defp row(ctx, who, fields \\ %{}) do
    Map.merge(
      %{
        node_id: ctx.devices[who],
        name: "#{who}-laptop",
        owner: %{kind: "user", id: Map.fetch!(ctx, who).id, name: "#{who}"},
        enrollment_id: ControlStub.claim_of(ctx.devices[who])
      },
      fields
    )
  end

  defp removed(ctx, rows), do: %{net(ctx, "/removed") => {200, %{removed: rows}}}
  defp waiting(ctx, rows), do: %{net(ctx, "/waiting") => {200, %{waiting: rows}}}

  defp devices(conn, status \\ 200) do
    page = conn |> get("/orgs/acme/devices") |> html_response(status)
    String.replace(page, ~r/name="_csrf_token" value="[^"]*"/, "")
  end

  # The page from its list of devices taken out on, and what is before it.
  defp halves(page) do
    [before, rest] = String.split(page, ~s(id="removed-title"), parts: 2)
    {before, rest}
  end

  defp ask(conn, node, slug \\ "acme"), do: get(conn, "/orgs/#{slug}/devices/#{node}/take-out")

  defp take_out(conn, node, claim \\ nil, slug \\ "acme") do
    post(conn, "/orgs/#{slug}/devices/#{node}/take-out", %{
      "enrollment_id" => claim || ControlStub.claim_of(node)
    })
  end

  defp error(conn), do: Phoenix.Flash.get(conn.assigns.flash, :error)
  defp info(conn), do: Phoenix.Flash.get(conn.assigns.flash, :info)

  describe "in whose name" do
    test "each call is made, and as one who reads or who may change", ctx do
      %{bob_conn: conn, devices: %{ada: node}} = ctx
      read = {"GET", node_path(ctx, :ada)}

      for {act, expected} <- [
            {fn -> ask(conn, node) end, [read]},
            {fn -> take_out(conn, node) end, [read, {"DELETE", place(ctx, :ada)}]}
          ] do
        act.()
        calls = ControlStub.full_calls()
        assert Enum.map(calls, &{&1.method, &1.path}) == expected

        for call <- calls do
          assert %{kind: "user", id: id} = call.actor
          assert id == ctx.bob.id
          assert call.role == if(call.method == "GET", do: "read", else: "manage")
          assert call.query == ""
          refute inspect(call.actor) =~ ctx.ada.id
        end
      end
    end

    test "each press has a key of its own, and no form holds one", ctx do
      for _press <- 1..2, do: take_out(ctx.bob_conn, ctx.devices.ada)
      keys = for %{method: "DELETE", key: key} <- ControlStub.full_calls(), do: key
      assert [one, two] = keys
      assert is_binary(one) and is_binary(two) and one != two
      refute ctx.bob_conn |> ask(ctx.devices.ada) |> html_response(200) =~ "key"
    end

    test "it is on the word of the claim that the page gave", ctx do
      claim = UUIDv7.generate()

      for {given, sent} <- [{claim, claim}, {"", nil}] do
        take_out(ctx.bob_conn, ctx.devices.ada, given)
        assert [%{method: "GET"}, %{body: body}] = ControlStub.full_calls()
        assert body == %{"enrollment_id" => sent}
      end
    end
  end

  describe "who may" do
    test "a member takes nothing out, theirs neither, and nothing is sent", ctx do
      for node <- [ctx.devices.ada, ctx.devices.cy, ctx.devices.eve, "a-device"],
          conn <- [ask(ctx.ada_conn, node), take_out(ctx.ada_conn, node, "x")] do
        assert redirected_to(conn) == "/orgs/acme/devices"
        assert error(conn) == "Only an owner can do that."
      end

      assert ControlStub.calls() == []
    end

    test "somebody who is no member is told there is nothing here", ctx do
      for slug <- ["acme", "nothing"], node <- [ctx.devices.ada, ctx.devices.eve] do
        assert ctx.eve_conn |> ask(node, slug) |> html_response(404)
        assert ctx.eve_conn |> take_out(node, nil, slug) |> html_response(404)
      end

      assert build_conn() |> ask(ctx.devices.ada) |> redirected_to() =~ "/login"
      assert ControlStub.calls() == []
    end

    test "an owner takes out no device but a live member's, and nothing is sent", ctx do
      Repo.update_all(from(m in Membership, where: m.account_id == ^ctx.cy.id),
        set: [ended_at: DateTime.utc_now()]
      )

      gone = device!(ctx.ada, removed_at: DateTime.utc_now()).node_id

      said =
        for node <- [ctx.devices.eve, ctx.devices.cy, gone, UUIDv7.generate(), "a-device"],
            conn <- [
              ask(ctx.bob_conn, node),
              take_out(ctx.bob_conn, node, ControlStub.claim_of(ctx.devices.ada))
            ] do
          assert redirected_to(conn) == "/orgs/acme/devices"
          error(conn)
        end

      assert Enum.uniq(said) == [ApprovalHTML.problem(:no_such_device)]
      assert ControlStub.calls() == []
    end

    test "nobody in a personal organisation, nor in one with no network yet", ctx do
      personal = Orgs.personal(ctx.bob)
      personal |> Ecto.Changeset.change(prefix: "fd06:6e7:0:9::/80") |> Repo.update!()
      addressed!(ctx.devices.bob, personal)
      Repo.update_all(from(o in Org, where: o.id == ^ctx.org.id), set: [prefix: nil])

      for {slug, reason} <- [{personal.slug, :personal}, {"acme", :org_not_ready}],
          conn <- [
            ask(ctx.bob_conn, ctx.devices.bob, slug),
            take_out(ctx.bob_conn, ctx.devices.bob, nil, slug)
          ] do
        assert redirected_to(conn) == "/orgs/#{slug}"
        assert error(conn) == ApprovalHTML.problem(reason)
      end

      page = ctx.bob_conn |> get("/orgs/#{personal.slug}") |> html_response(200)
      assert page =~ "bob-laptop"
      refute page =~ "take-out"
      assert ControlStub.calls() == []
    end

    test "a form that names no claim sends nothing", ctx do
      path = "/orgs/acme/devices/#{ctx.devices.ada}/take-out"

      for said <- [%{}, %{"enrollment_id" => "x"}, %{"enrollment_id" => ["x"]}] do
        conn = post(ctx.bob_conn, path, said)
        assert redirected_to(conn) == "/orgs/acme/devices"
        assert error(conn) =~ "Nothing was changed."
      end

      assert ControlStub.calls() == []
    end
  end

  describe "the organisation's page" do
    test "offers it to an owner beside each member's device, and to no member", ctx do
      page = ctx.bob_conn |> get("/orgs/acme") |> html_response(200)

      for who <- [:bob, :ada, :cy],
          do: assert(page =~ ~s(href="/orgs/acme/devices/#{ctx.devices[who]}/take-out"))

      page = ctx.ada_conn |> get("/orgs/acme") |> html_response(200)
      assert page =~ "ada-laptop"
      refute page =~ "take-out"
    end

    test "does not offer it for the device of one who is a member no more", ctx do
      Repo.update_all(from(m in Membership, where: m.account_id == ^ctx.cy.id),
        set: [ended_at: DateTime.utc_now()]
      )

      page = ctx.bob_conn |> get("/orgs/acme") |> html_response(200)
      assert page =~ "cy-laptop"
      refute page =~ "#{ctx.devices.cy}/take-out"
      assert page =~ "#{ctx.devices.ada}/take-out"
    end
  end

  describe "the page that asks" do
    test "names the device and whose it is, says what ends, and has what the form needs", ctx do
      page = ctx.bob_conn |> ask(ctx.devices.ada) |> html_response(200)
      assert page =~ "ada-laptop"
      assert page =~ ctx.ada.label
      assert page =~ "Acme"
      assert page =~ "loses its address"
      assert page =~ "stays out until an owner lets it back in"
      assert page =~ "is not shared again when it is let back in"
      assert page =~ "Its person stays a member"
      assert page =~ "it comes in as a new device does"
      assert page =~ "waits for an owner only while Acme asks for approval"
      assert page =~ ~s(action="/orgs/acme/devices/#{ctx.devices.ada}/take-out")
      claim = ControlStub.claim_of(ctx.devices.ada)
      assert page =~ ~s(name="enrollment_id" value="#{claim}")
      assert Enum.map(ControlStub.full_calls(), & &1.method) == ["GET"]
    end

    test "gives the claim that the organisation has now, which no enrolment may have made",
         ctx do
      for claim <- [UUIDv7.generate(), nil] do
        node = %{node(ctx, :ada) | "enrollment_id" => claim}
        control(ctx, %{node_path(ctx, :ada) => {200, node}})
        page = ctx.bob_conn |> ask(ctx.devices.ada) |> html_response(200)
        assert page =~ ~s(name="enrollment_id" value="#{claim}")
      end
    end
  end

  describe "a name" do
    test "is the control API's on the page that asks where none is kept here, as text", ctx do
      device = Repo.get_by!(Device, node_id: ctx.devices.ada)
      Repo.update!(Ecto.Changeset.change(device, name: nil))

      for {name, shown} <- [{"<b>x</b>", "&lt;b&gt;x&lt;/b&gt;"}, {nil, "this device"}] do
        control(ctx, %{node_path(ctx, :ada) => {200, %{node(ctx, :ada) | "name" => name}}})
        page = ctx.bob_conn |> ask(ctx.devices.ada) |> html_response(200)
        assert page =~ shown
        refute page =~ "<b>x"
      end
    end

    test "is shown as text on the lists, whatever is in it", ctx do
      named = %{name: "<b>x</b>"}
      waiting = waiting(ctx, [row(ctx, :cy, named)])
      control(ctx, Map.merge(waiting, removed(ctx, [row(ctx, :ada, named)])))
      page = devices(ctx.bob_conn)
      assert length(String.split(page, "&lt;b&gt;x&lt;/b&gt;")) == 3
      refute page =~ "<b>x"
    end
  end

  describe "a device that is not in" do
    # What the control API says of it elsewhere is asked for by neither.
    test "has one answer whatever the reason, and nothing is sent to take it out", ctx do
      rows = [row(ctx, :ada)]

      answers =
        for elsewhere <- [%{}, waiting(ctx, rows), removed(ctx, rows)],
            act <- [&ask/2, &take_out/2] do
          control(ctx, Map.put(elsewhere, node_path(ctx, :ada), @not_there))
          conn = act.(ctx.bob_conn, ctx.devices.ada)
          assert ControlStub.calls() == [{"GET", node_path(ctx, :ada)}]
          {conn.status, redirected_to(conn), conn.assigns.flash}
        end

      # One that has gone between the two calls has it as well.
      control(ctx, %{place(ctx, :ada) => @not_there})
      conn = take_out(ctx.bob_conn, ctx.devices.ada)
      answers = [{conn.status, redirected_to(conn), conn.assigns.flash} | answers]

      assert [{302, "/orgs/acme/devices", %{"error" => said}}] = Enum.uniq(answers)
      assert said == ApprovalHTML.problem(:not_in)
      assert said =~ "not in this organisation at the moment"
      refute said =~ "keep"
      refute said =~ "person"
    end

    test "is not said to be out where that could not be read, and nothing is sent", ctx do
      node = node(ctx, :ada)

      for answer <-
            @unreadable ++
              [
                {200, Map.delete(node, "enrollment_id")},
                {200, %{node | "enrollment_id" => "x"}},
                {200, %{node | "owner" => %{"kind" => "user", "id" => ctx.cy.id}}},
                {200, %{node | "owner" => %{"kind" => "machine", "id" => ctx.ada.id}}},
                {200, %{node | "node_id" => ctx.devices.cy}}
              ],
          act <- [&ask/2, &take_out/2] do
        control(ctx, %{node_path(ctx, :ada) => answer})
        conn = act.(ctx.bob_conn, ctx.devices.ada)
        assert redirected_to(conn) == "/orgs/acme/devices"
        assert error(conn) == ApprovalHTML.problem(:unread), inspect(answer)
        assert ControlStub.calls() == [{"GET", node_path(ctx, :ada)}]
      end
    end
  end

  describe "the list" do
    test "shows an owner every device taken out, whose it is, and what to press", ctx do
      rows = Enum.map([:bob, :ada, :cy], &row(ctx, &1))

      for asks? <- [true, false] do
        control(
          ctx,
          Map.put(removed(ctx, rows), net(ctx), {200, %{device_approval: asks?}})
        )

        {_before, list} = ctx.bob_conn |> devices() |> halves()

        for who <- [:bob, :ada, :cy] do
          assert list =~ "#{who}-laptop"
          assert list =~ Map.fetch!(ctx, who).label
          assert list =~ ~s(action="/orgs/acme/devices/#{ctx.devices[who]}/let-in")
          assert list =~ ~s(value="#{ControlStub.claim_of(ctx.devices[who])}")
        end

        assert list =~ "Let back in"
        assert list =~ "stays out until an owner lets it back in"
      end
    end

    test "shows a member their own alone, and nothing to press", ctx do
      control(ctx, removed(ctx, Enum.map([:bob, :ada, :cy], &row(ctx, &1))))
      page = devices(ctx.ada_conn)
      {_before, list} = halves(page)
      assert list =~ "ada-laptop"
      assert list =~ "An owner took it out. An owner can let it back in"
      refute page =~ "let-in"

      for who <- [:bob, :cy] do
        refute page =~ "#{who}-laptop"
        refute page =~ ctx.devices[who]
        refute page =~ Map.fetch!(ctx, who).label
      end
    end

    test "has a device that is on both alone, and it is not counted as waiting", ctx do
      waiting = waiting(ctx, [row(ctx, :ada), row(ctx, :cy)])
      control(ctx, Map.merge(waiting, removed(ctx, [row(ctx, :ada)])))

      {before, list} = ctx.bob_conn |> devices() |> halves()
      assert before =~ "cy-laptop"
      refute before =~ "ada-laptop"
      assert before =~ "the 1 device that is waiting comes in."
      assert list =~ "ada-laptop"
      refute list =~ "cy-laptop"

      {before, list} = ctx.ada_conn |> devices() |> halves()
      assert before =~ "None of your devices is waiting."
      assert list =~ "ada-laptop"
    end

    test "is not said to be empty, nor any device to wait, unless it was told", ctx do
      no_claim = ctx |> row(:ada) |> Map.delete(:enrollment_id)

      for answer <-
            @unreadable ++
              [
                @not_there,
                {200, %{removed: nil}},
                {200, %{removed: [no_claim]}},
                {200, %{removed: ["a device"]}},
                {200, %{waiting: []}}
              ],
          conn <- [ctx.bob_conn, ctx.ada_conn] do
        waiting = waiting(ctx, [row(ctx, :ada)])
        control(ctx, Map.put(waiting, net(ctx, "/removed"), answer))
        page = devices(conn, 503)
        assert page =~ "could not show the devices that were taken out", inspect(answer)
        assert page =~ "could not show the devices that are waiting", inspect(answer)
        refute page =~ "is taken out."
        refute page =~ "ada-laptop"
        refute page =~ "let-in"
      end

      control(ctx, %{})
      assert devices(ctx.bob_conn) =~ "No device is taken out."
      assert devices(ctx.ada_conn) =~ "None of your devices is taken out."
    end

    test "could not be told where nothing is asked: 503, and the setting is shown", ctx do
      control(ctx, %{
        net(ctx) => {200, %{device_approval: false}},
        net(ctx, "/removed") => :no_answer
      })

      page = devices(ctx.bob_conn, 503)
      assert page =~ "could not show the devices that were taken out"
      assert page =~ "Turn approval on"
      refute page =~ "let-in"
    end

    test "is said to be unknown alone where it is known that none waits", ctx do
      control(ctx, %{net(ctx, "/removed") => :no_answer})
      page = devices(ctx.bob_conn, 503)
      assert page =~ "could not show the devices that were taken out"
      assert page =~ "No device is waiting."
    end

    test "says that a device let in may be kept out, once, whether or not approval is on", ctx do
      for asks? <- [true, false] do
        control(ctx, Map.put(removed(ctx, []), net(ctx), {200, %{device_approval: asks?}}))
        page = devices(ctx.bob_conn)
        said = "A device's person can keep it out of a network."
        assert length(String.split(page, said)) == 2
      end
    end

    test "is shown where only the devices that wait could not be", ctx do
      control(ctx, Map.put(removed(ctx, [row(ctx, :ada)]), net(ctx, "/waiting"), :no_answer))
      {before, list} = ctx.bob_conn |> devices(503) |> halves()
      assert before =~ "could not show the devices that are waiting"
      assert list =~ "ada-laptop"
    end

    test "leaves out the device of one who is a member no more", ctx do
      Repo.update_all(from(m in Membership, where: m.account_id == ^ctx.cy.id),
        set: [ended_at: DateTime.utc_now()]
      )

      control(ctx, removed(ctx, [row(ctx, :ada), row(ctx, :cy)]))
      page = devices(ctx.bob_conn)
      assert page =~ "ada-laptop"
      refute page =~ "cy-laptop"
    end

    test "says nothing of when a device was taken out or by whom, nor where that is told",
         ctx do
      control(ctx, removed(ctx, [row(ctx, :ada, %{registered_at: "2026-12-30T09:15:00Z"})]))

      for conn <- [ctx.bob_conn, ctx.ada_conn] do
        page = devices(conn)
        refute page =~ "2026"
        refute page =~ "ctivity"
      end
    end

    test "reads the same after letting back whether the device has a place now or has none",
         ctx do
      [active, absent] =
        for status <- ["active", "absent"] do
          answer = %{network_id: ctx.org.id, node_id: ctx.devices.ada, status: status}
          control(ctx, %{place(ctx, :ada) => {200, answer}})

          pressed =
            post(ctx.bob_conn, "/orgs/acme/devices/#{ctx.devices.ada}/let-in", %{
              "enrollment_id" => ControlStub.claim_of(ctx.devices.ada)
            })

          page = pressed |> recycle() |> devices()
          assert info(pressed) == ApprovalHTML.let_in()
          {pressed.status, redirected_to(pressed), page, ControlStub.calls()}
        end

      assert active == absent
    end
  end

  describe "taking out" do
    test "says what was done", ctx do
      conn = take_out(ctx.bob_conn, ctx.devices.ada)
      assert redirected_to(conn) == "/orgs/acme/devices"
      assert info(conn) =~ "The device was taken out of Acme."
      refute error(conn)
    end

    test "is sent once more, with its key, where there was no answer", ctx do
      for first <- [:no_answer, {503, %{error: "retry"}}] do
        ControlStub.answer_in_turn([{200, node(ctx, :ada)}, first, :ok])
        assert info(take_out(ctx.bob_conn, ctx.devices.ada))
        assert [_read, one, two] = ControlStub.full_calls()
        assert one == two
      end
    end

    test "is not said to be done, or not done, where that is not known", ctx do
      # The list that is read after does not say so either.
      others = [
        row(ctx, :cy),
        row(ctx, :ada, %{enrollment_id: UUIDv7.generate()}),
        row(ctx, :cy, %{enrollment_id: ControlStub.claim_of(ctx.devices.ada)})
      ]

      for answers <- [
            [:no_answer, :no_answer],
            [:no_answer, {409, %{error: "idempotency_key_in_use"}}],
            [{500, %{error: "unavailable"}}],
            [{200, %{}}],
            [{200, %{status: "active"}}]
          ],
          list <- [:no_answer, {200, %{removed: []}}, {200, %{removed: others}}] do
        ControlStub.answer_in_turn([{200, node(ctx, :ada)} | answers] ++ [list])
        conn = take_out(ctx.bob_conn, ctx.devices.ada)
        assert error(conn) == ApprovalHTML.problem(:unsure), inspect(answers)
        refute info(conn)
        assert ctx |> net("/removed") == ControlStub.calls() |> List.last() |> elem(1)
      end
    end

    test "that was refused says why, and that nothing was changed", ctx do
      for {error, said} <- [
            {"claim_changed", "signed in again"},
            {"link_place", "End the link instead."},
            {"not_a_persons_device", "not a person's device"},
            {"network_closed", "network is closed"},
            {"another", "could not do that"}
          ] do
        control(ctx, %{place(ctx, :ada) => {409, %{error: error}}})
        said_here = error(take_out(ctx.bob_conn, ctx.devices.ada))
        assert said_here =~ "Nothing was changed."
        assert said_here =~ said
        assert length(ControlStub.calls()) == 2
      end

      refute State.paused?()
    end
  end

  describe "what the device shares" do
    setup ctx do
      share = share!(ctx.org, ctx.ada, node_id: ctx.devices.ada, service_id: UUIDv7.generate())

      # In another organisation of hers, and of another device and person here.
      others = [
        share!(Orgs.personal(ctx.ada), ctx.ada, node_id: ctx.devices.ada),
        share!(ctx.org, ctx.ada, node_id: device!(ctx.ada, name: "ada-phone").node_id),
        share!(ctx.org, ctx.cy, node_id: ctx.devices.cy)
      ]

      %{share: share, others: others}
    end

    defp live?(share), do: is_nil(Repo.reload!(share).removed_at)

    test "is withdrawn once it is out, in the owner's name, and not shared again", ctx do
      assert info(take_out(ctx.bob_conn, ctx.devices.ada))
      refute live?(ctx.share)
      assert Enum.all?(ctx.others, &live?/1)

      closed = net(ctx, "/services/#{ctx.share.service_id}")
      assert [{"GET", _node}, {"DELETE", _place}, {"DELETE", ^closed}] = ControlStub.calls()
      assert [%Command{kind: :unshare_port, state: :delivered} = sent] = Repo.all(Command)
      assert sent.actor["id"] == ctx.bob.id

      post(ctx.bob_conn, "/orgs/acme/devices/#{ctx.devices.ada}/let-in", %{
        "enrollment_id" => ControlStub.claim_of(ctx.devices.ada)
      })

      refute live?(ctx.share)
      assert length(Repo.all(Command)) == 1
    end

    test "is withdrawn as well where only the list after says that it is out", ctx do
      out = {200, %{removed: [row(ctx, :ada)]}}

      ControlStub.answer_in_turn([{200, node(ctx, :ada)}, :no_answer, :no_answer, out, :ok])
      assert info(take_out(ctx.bob_conn, ctx.devices.ada)) =~ "was taken out of Acme"
      refute live?(ctx.share)

      read = Enum.at(ControlStub.full_calls(), 3)
      assert {read.method, read.path} == {"GET", net(ctx, "/removed")}
      assert {read.actor.id, read.role} == {ctx.bob.id, "read"}
    end

    test "is left as it is where the device was not taken out, or that is not known", ctx do
      in_place = {200, node(ctx, :ada)}

      for answers <- [
            [@not_there],
            [:no_answer],
            [in_place, @not_there],
            [in_place, {409, %{error: "claim_changed"}}],
            [in_place, :no_answer, :no_answer, {200, %{removed: []}}]
          ] do
        ControlStub.answer_in_turn(answers)
        assert error(take_out(ctx.bob_conn, ctx.devices.ada))
        assert live?(ctx.share)
        assert Repo.all(Command) == []
      end
    end
  end
end
