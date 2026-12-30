defmodule SixnetAccountsWeb.ApprovalWebTest do
  @moduledoc """
  The page for letting devices in: who may do what on it, in whose name each
  call is made, and what of the control API's answers is shown.
  """

  use SixnetAccountsWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Approval
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccountsWeb.ApprovalHTML

  @unreadable [
    :no_answer,
    {404, %{error: "not_found"}},
    {404, %{errors: %{detail: "Not Found"}}},
    {403, %{error: "read_only"}},
    {500, %{error: "unavailable"}},
    {200, %{}},
    {:text, 200, "<html></html>"}
  ]

  # An organisation of Bob's that Ada and Cy are members of, each with a device
  # that waits, and Eve, who is in none of theirs and has a device too.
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

    everybody(ctx)
    ctx
  end

  defp signed_in(email) do
    conn = sign_in(build_conn(), email)
    {conn, Repo.get_by!(Account, email: email)}
  end

  # A row of the waiting list, as the control API has one.
  defp row(ctx, who, fields \\ %{}) do
    node = ctx.devices[who]

    Map.merge(
      %{
        node_id: node,
        name: "#{who}-laptop",
        owner: %{kind: "user", id: Map.fetch!(ctx, who).id, name: "#{who}"},
        registered_at: "2026-12-30T09:15:00.123456Z",
        enrollment_id: ControlStub.claim_of(node),
        claim_expires_at: nil,
        claim_lapsed: false
      },
      fields
    )
  end

  # Whoever asks is told of everybody's, whatever role they are said to have.
  defp everybody(ctx),
    do: control(%{"waiting" => {200, %{waiting: Enum.map([:bob, :ada, :cy], &row(ctx, &1))}}})

  # The control API of an organisation that asks, answering each call named by
  # the last part of its path as given, and any other as usual.
  defp control(answers) do
    ControlStub.answer_with(fn %{path: path} ->
      last = path |> String.split("/") |> List.last()

      cond do
        is_map_key(answers, last) -> answers[last]
        last == path_id(path) -> {200, %{id: last, device_approval: true}}
        true -> :ok
      end
    end)

    ControlStub.calls()
    :ok
  end

  defp path_id("/networks/" <> id), do: id
  defp path_id(_other), do: nil

  defp page(conn, status \\ 200), do: conn |> get("/orgs/acme/devices") |> html_response(status)

  defp let_in(conn, node, claim \\ nil) do
    post(conn, "/orgs/acme/devices/#{node}/let-in", %{
      "enrollment_id" => claim || ControlStub.claim_of(node)
    })
  end

  defp set(conn, said), do: post(conn, "/orgs/acme/devices/approval", %{"approval" => said})

  defp error(conn), do: Phoenix.Flash.get(conn.assigns.flash, :error)
  defp info(conn), do: Phoenix.Flash.get(conn.assigns.flash, :info)

  describe "in whose name" do
    test "each call is made, and as one who reads or who may change", ctx do
      org = ctx.org.id
      ada_node = ctx.devices.ada

      steps = [
        {ctx.bob, "read", fn -> page(ctx.bob_conn) end,
         [{"GET", "/networks/#{org}"}, {"GET", "/networks/#{org}/waiting"}]},
        {ctx.ada, "read", fn -> page(ctx.ada_conn) end,
         [{"GET", "/networks/#{org}"}, {"GET", "/networks/#{org}/waiting"}]},
        {ctx.bob, "manage", fn -> set(ctx.bob_conn, "on") end,
         [{"PUT", "/networks/#{org}/device-approval"}]},
        {ctx.bob, "manage", fn -> set(ctx.bob_conn, "off") end,
         [{"DELETE", "/networks/#{org}/device-approval"}]},
        {ctx.bob, "manage", fn -> let_in(ctx.bob_conn, ada_node) end,
         [{"PUT", "/networks/#{org}/nodes/#{ada_node}/place"}]}
      ]

      for {who, role, act, expected} <- steps do
        act.()
        calls = ControlStub.full_calls()
        assert Enum.map(calls, &{&1.method, &1.path}) == expected

        for call <- calls do
          assert %{kind: "user", id: id} = call.actor
          assert id == who.id
          assert call.role == role
          assert call.query == ""

          # Nobody else is named: not in the path, nor as who acts.
          for other <- [ctx.bob, ctx.ada, ctx.cy, ctx.eve], other.id != who.id do
            refute call.path =~ other.id
            refute inspect(call.actor) =~ other.id
          end
        end
      end
    end

    test "each press has a key of its own", ctx do
      for _press <- 1..2, do: let_in(ctx.bob_conn, ctx.devices.ada)
      for _press <- 1..2, do: set(ctx.bob_conn, "on")
      keys = Enum.map(ControlStub.full_calls(), & &1.key)
      assert length(keys) == 4 and Enum.uniq(keys) == keys
      assert Enum.all?(keys, &is_binary/1)
    end

    test "the page's forms hold no key", ctx do
      refute page(ctx.bob_conn) =~ "key"
    end
  end

  describe "the page" do
    test "shows an owner every device that waits, whose it is, and what to press", ctx do
      page = page(ctx.bob_conn)

      for who <- [:bob, :ada, :cy] do
        assert page =~ "#{who}-laptop"
        assert page =~ Map.fetch!(ctx, who).label
        assert page =~ ~s(action="/orgs/acme/devices/#{ctx.devices[who]}/let-in")
        assert page =~ ~s(value="#{ControlStub.claim_of(ctx.devices[who])}")
      end

      assert page =~ "Turn approval off"
    end

    test "is a wide console", ctx do
      for conn <- [ctx.bob_conn, ctx.ada_conn],
          do: assert(page(conn) =~ ~s(<body class="shell-console">))
    end

    test "says beside the button how many come in when approval is turned off", ctx do
      rows = Enum.map([:bob, :ada, :cy], &row(ctx, &1))

      for {answer, status, said} <- [
            {{200, %{waiting: rows}}, 200, "the 3 devices that are waiting come in"},
            {{200, %{waiting: Enum.take(rows, 1)}}, 200, "the 1 device that is waiting comes in"},
            {{200, %{waiting: []}}, 200, "None is waiting now."},
            {:no_answer, 503, "6net could not count them right now."}
          ] do
        control(%{"waiting" => answer})
        assert page(ctx.bob_conn, status) =~ said
        refute page(ctx.ada_conn, status) =~ said
      end
    end

    test "says to an owner what letting in does and what the list does not tell", ctx do
      for {answer, status} <- [
            {{200, %{waiting: [row(ctx, :ada)]}}, 200},
            {{200, %{waiting: []}}, 200},
            {:no_answer, 503}
          ] do
        control(%{"waiting" => answer})
        page = page(ctx.bob_conn, status)
        assert page =~ "A device that is let in may be in this organisation from then on."
        assert page =~ "person can keep it out of a network"
        assert page =~ "taken out of this organisation is listed as waiting like any other"
        refute page(ctx.ada_conn, status) =~ "keep it out"
      end
    end

    test "shows a member their own alone, whatever is answered, and nothing to press", ctx do
      page = ctx.ada_conn |> page() |> without_form_token()
      assert page =~ "ada-laptop"
      assert page =~ "waits until an owner lets it in"
      refute page =~ "<form method=\"post\" action=\"/orgs"
      refute page =~ "let-in"

      for who <- [:bob, :cy] do
        refute page =~ "#{who}-laptop"
        refute page =~ ctx.devices[who]
        refute page =~ Map.fetch!(ctx, who).label
      end
    end

    test "goes by the rows here for whose a device is, and not by the answer", ctx do
      # Cy's, said to be Ada's.
      theirs = row(ctx, :cy, %{owner: %{kind: "user", id: ctx.ada.id, name: "ada"}})
      control(%{"waiting" => {200, %{waiting: [theirs, row(ctx, :ada)]}}})
      page = page(ctx.ada_conn)
      assert page =~ "ada-laptop"
      refute page =~ "cy-laptop"
      refute page =~ ctx.devices.cy
    end

    test "does not say that nothing waits of a device no row here knows yet", ctx do
      control(%{"waiting" => {200, %{waiting: [row(ctx, :ada, %{node_id: UUIDv7.generate()})]}}})
      page = page(ctx.ada_conn, 503)
      assert page =~ "could not show the devices that are waiting"
      refute page =~ "is waiting."
    end

    test "shows a member their device though its row here is marked removed, by its claim", ctx do
      spare = device!(ctx.ada, name: "spare", enrollment_id: UUIDv7.generate())

      waits = fn claim ->
        spare_row =
          row(ctx, :ada, %{node_id: spare.node_id, name: "ada-spare", enrollment_id: claim})

        control(%{"waiting" => {200, %{waiting: [row(ctx, :ada), spare_row]}}})
      end

      from(d in Device, where: d.node_id == ^spare.node_id)
      |> Repo.update_all(set: [removed_at: DateTime.utc_now()])

      waits.(spare.enrollment_id)
      page = page(ctx.ada_conn)
      assert page =~ "ada-laptop"
      assert page =~ "ada-spare"

      # By another claim, or by none, the row does not say whose it is. Nor is
      # it left out, as if it did not wait.
      for claim <- [UUIDv7.generate(), nil] do
        waits.(claim)
        page = page(ctx.ada_conn, 503)
        assert page =~ "could not show the devices that are waiting"
        refute page =~ "is waiting."
      end
    end

    test "does not go by a row marked removed that was another account's", ctx do
      claim = UUIDv7.generate()

      gone = device!(ctx.cy, enrollment_id: claim, removed_at: DateTime.utc_now()).node_id
      row = row(ctx, :ada, %{node_id: gone, name: "no-longer-cys", enrollment_id: claim})
      control(%{"waiting" => {200, %{waiting: [row]}}})
      page = page(ctx.ada_conn, 503)
      refute page =~ "no-longer-cys"
      refute page =~ "is waiting."
    end

    test "does not go by a row marked removed where neither it nor the list names a claim", ctx do
      gone = device!(ctx.ada, enrollment_id: nil, removed_at: DateTime.utc_now()).node_id
      row = row(ctx, :ada, %{node_id: gone, name: "ada-old", enrollment_id: nil})
      control(%{"waiting" => {200, %{waiting: [row]}}})
      page = page(ctx.ada_conn, 503)
      refute page =~ "ada-old"
      refute page =~ "is waiting."
    end

    test "leaves out the device of one who is a member no more", ctx do
      Repo.update_all(from(m in Membership, where: m.account_id == ^ctx.cy.id),
        set: [ended_at: DateTime.utc_now()]
      )

      page = page(ctx.bob_conn)
      assert page =~ "ada-laptop"
      refute page =~ "cy-laptop"
    end

    test "says that none waits only where it was told so", ctx do
      control(%{"waiting" => {200, %{waiting: []}}})
      assert page(ctx.bob_conn) =~ "No device is waiting."
      assert page(ctx.ada_conn) =~ "None of your devices is waiting."

      no_claim = ctx |> row(:ada) |> Map.delete(:enrollment_id)

      for answer <-
            @unreadable ++
              [
                {200, %{waiting: nil}},
                {200, %{waiting: [no_claim]}},
                {200, %{waiting: ["a device"]}},
                {200, %{waiting: [row(ctx, :ada, %{node_id: "a device"})]}}
              ],
          conn <- [ctx.bob_conn, ctx.ada_conn] do
        control(%{"waiting" => answer})
        page = page(conn, 503)
        assert page =~ "could not show the devices that are waiting", inspect(answer)
        refute page =~ "device is waiting.", inspect(answer)
        refute page =~ "devices is waiting.", inspect(answer)
      end
    end

    test "offers no setting that it was not told of, and asks no further", ctx do
      # The last is a control API older than the setting.
      for answer <- @unreadable ++ [{200, %{device_approval: nil}}, {200, %{prefix: "fd06::/80"}}],
          conn <- [ctx.bob_conn, ctx.ada_conn] do
        control(%{ctx.org.id => answer})
        page = page(conn, 503)
        assert page =~ "6net could not show this right now", inspect(answer)
        refute page =~ "Turn approval", inspect(answer)
        refute page =~ "waiting", inspect(answer)
        assert ControlStub.calls() == [{"GET", "/networks/#{ctx.org.id}"}]
      end
    end

    test "of an organisation that does not ask lists nothing, and offers an owner to", ctx do
      control(%{ctx.org.id => {200, %{device_approval: false}}})
      page = page(ctx.bob_conn)
      assert page =~ "comes in by itself"
      assert page =~ "Turn approval on"
      assert page =~ "puts no device out"
      refute page =~ "waiting-title"
      assert ControlStub.calls() == [{"GET", "/networks/#{ctx.org.id}"}]

      page = page(ctx.ada_conn)
      assert page =~ "comes in by itself"
      refute page =~ "Turn approval"
    end

    test "gives back a claim that no enrolment made as one", ctx do
      control(%{"waiting" => {200, %{waiting: [row(ctx, :ada, %{enrollment_id: nil})]}}})
      assert page(ctx.bob_conn) =~ ~s(name="enrollment_id" value="")
      ControlStub.calls()
      post(ctx.bob_conn, "/orgs/acme/devices/#{ctx.devices.ada}/let-in", %{"enrollment_id" => ""})
      assert [%{body: %{"enrollment_id" => nil} = body}] = ControlStub.full_calls()
      assert map_size(body) == 1
    end

    test "is linked from a shared organisation's, for each of its members", ctx do
      for conn <- [ctx.bob_conn, ctx.ada_conn],
          do: assert(conn |> get("/orgs/acme") |> html_response(200) =~ ~s(/orgs/acme/devices"))
    end
  end

  describe "who may" do
    test "a member changes nothing, and nothing is sent", ctx do
      for conn <- [
            set(ctx.ada_conn, "on"),
            set(ctx.ada_conn, "off"),
            let_in(ctx.ada_conn, ctx.devices.ada),
            let_in(ctx.ada_conn, ctx.devices.cy)
          ] do
        assert redirected_to(conn) == "/orgs/acme/devices"
        assert error(conn) == "Only an owner can do that."
      end

      assert ControlStub.calls() == []
    end

    test "somebody who is no member is told there is nothing here", ctx do
      assert ctx.eve_conn |> get("/orgs/acme/devices") |> html_response(404)
      assert ctx.eve_conn |> set("on") |> html_response(404)
      assert ctx.eve_conn |> let_in(ctx.devices.eve) |> html_response(404)
      assert build_conn() |> get("/orgs/acme/devices") |> redirected_to() =~ "/login"
      assert ControlStub.calls() == []
    end

    test "an owner lets in no device but a live member's, and nothing is sent", ctx do
      # One who has left, and a device that was removed.
      Repo.update_all(from(m in Membership, where: m.account_id == ^ctx.cy.id),
        set: [ended_at: DateTime.utc_now()]
      )

      gone = device!(ctx.ada, removed_at: DateTime.utc_now()).node_id

      said =
        for node <- [ctx.devices.eve, ctx.devices.cy, gone, UUIDv7.generate(), "a-device"] do
          conn = let_in(ctx.bob_conn, node, ControlStub.claim_of(ctx.devices.ada))
          assert redirected_to(conn) == "/orgs/acme/devices"
          error(conn)
        end

      assert Enum.uniq(said) == [ApprovalHTML.problem(:no_such_device)]
      assert hd(said) =~ "If it has just joined, try again in a moment."
      assert ControlStub.calls() == []
    end

    test "a personal organisation, and one with no network yet, have no such page", ctx do
      personal = Orgs.personal(ctx.bob)
      personal |> Ecto.Changeset.change(prefix: "fd06:6e7:0:9::/80") |> Repo.update!()
      Repo.update_all(from(o in Org, where: o.id == ^ctx.org.id), set: [prefix: nil])

      for {slug, reason} <- [{personal.slug, :personal}, {"acme", :org_not_ready}],
          conn <- [
            get(ctx.bob_conn, "/orgs/#{slug}/devices"),
            post(ctx.bob_conn, "/orgs/#{slug}/devices/approval", %{"approval" => "on"}),
            post(ctx.bob_conn, "/orgs/#{slug}/devices/#{ctx.devices.bob}/let-in", %{
              "enrollment_id" => ""
            })
          ] do
        assert redirected_to(conn) == "/orgs/#{slug}"
        assert error(conn) == ApprovalHTML.problem(reason)
      end

      refute ctx.bob_conn |> get("/orgs/#{personal.slug}") |> html_response(200) =~
               "Device approval"

      assert ControlStub.calls() == []
    end

    test "a form that says neither on nor off, or names no claim, sends nothing", ctx do
      path = "/orgs/acme/devices/"

      for conn <- [
            post(ctx.bob_conn, path <> "approval", %{}),
            post(ctx.bob_conn, path <> "approval", %{"approval" => "maybe"}),
            post(ctx.bob_conn, path <> "approval", %{"approval" => %{"on" => "on"}}),
            post(ctx.bob_conn, path <> ctx.devices.ada <> "/let-in", %{}),
            post(ctx.bob_conn, path <> ctx.devices.ada <> "/let-in", %{"enrollment_id" => "x"}),
            post(ctx.bob_conn, path <> ctx.devices.ada <> "/let-in", %{"enrollment_id" => ["x"]})
          ] do
        assert redirected_to(conn) == "/orgs/acme/devices"
        assert error(conn) =~ "Nothing was changed."
      end

      assert ControlStub.calls() == []
    end

    test "a form that says neither on nor off is answered by who sends it", ctx do
      said = %{"approval" => "maybe"}
      assert ctx.eve_conn |> post("/orgs/acme/devices/approval", said) |> html_response(404)
      assert ctx.eve_conn |> post("/orgs/nothing/devices/approval", said) |> html_response(404)
      member = post(ctx.ada_conn, "/orgs/acme/devices/approval", said)
      assert error(member) == "Only an owner can do that."
      assert ControlStub.calls() == []
    end
  end

  describe "a change" do
    test "is made on the word of the claim the page gave", ctx do
      claim = ControlStub.claim_of(ctx.devices.ada)
      let_in(ctx.bob_conn, ctx.devices.ada, claim)
      assert [%{body: body}] = ControlStub.full_calls()
      assert body == %{"enrollment_id" => claim}
    end

    test "of the setting is logged with who made it, unless nothing was changed", ctx do
      Logger.put_module_level(Approval, :info)
      on_exit(fn -> Logger.delete_module_level(Approval) end)

      log = fn who, said, answers ->
        ControlStub.answer_in_turn(answers)
        capture_log(fn -> set(who, said) end)
      end

      for said <- ["on", "off"] do
        what =
          "device approval of organisation #{ctx.org.id} turned #{said} by account #{ctx.bob.id}"

        done = log.(ctx.bob_conn, said, [:ok])
        assert done =~ what
        refute done =~ "no answer says"
        refute done =~ ctx.bob.label
        unsure = log.(ctx.bob_conn, said, [:no_answer, :no_answer])
        assert unsure =~ what <> ": no answer says whether it was done"
        refute log.(ctx.bob_conn, said, [{404, %{error: "not_found"}}]) =~ "device approval"
        refute log.(ctx.ada_conn, said, [:ok]) =~ "device approval"
      end
    end

    @tag :capture_log
    test "is not said to be undone where the service was paused between the two tries", ctx do
      ControlStub.answer_with(fn _call ->
        State.pause("a test")
        :no_answer
      end)

      assert error(set(ctx.bob_conn, "off")) == ApprovalHTML.problem(:unsure)
      assert length(ControlStub.calls()) == 1
    end

    test "that was looked at and refused changed nothing, whatever the first try met", ctx do
      for second <- [{404, %{error: "not_found"}}, {422, %{error: "invalid"}}],
          act <- [&set(&1, "on"), &set(&1, "off"), &let_in(&1, ctx.devices.ada)] do
        ControlStub.answer_in_turn([:no_answer, second])
        assert error(act.(ctx.bob_conn)) =~ "Nothing was changed.", inspect(second)
      end
    end

    test "that was told to try again changed nothing, whoever refused the second try", ctx do
      for second <- [{401, %{error: "unauthorized"}}, {429, %{error: "rate_limited"}}],
          act <- [&set(&1, "on"), &set(&1, "off"), &let_in(&1, ctx.devices.ada)] do
        ControlStub.answer_in_turn([{503, %{error: "retry"}}, second])
        assert error(act.(ctx.bob_conn)) =~ "Nothing was changed.", inspect(second)
      end
    end

    test "is not said to be undone where the second try was refused unread", ctx do
      for second <- [
            {401, %{error: "unauthorized"}},
            {403, %{error: "read_only"}},
            {404, %{errors: %{detail: "Not Found"}}},
            {429, %{error: "rate_limited"}}
          ],
          act <- [&set(&1, "on"), &set(&1, "off"), &let_in(&1, ctx.devices.ada)] do
        ControlStub.answer_in_turn([:no_answer, second])
        assert error(act.(ctx.bob_conn)) == ApprovalHTML.problem(:unsure), inspect(second)
      end
    end

    test "says what was done", ctx do
      assert info(set(ctx.bob_conn, "on")) =~ "wait here until an owner lets them in"
      assert info(set(ctx.bob_conn, "off")) =~ "are coming in"
      conn = let_in(ctx.bob_conn, ctx.devices.ada)
      assert redirected_to(conn) == "/orgs/acme/devices"
      assert info(conn) =~ "The device was let in."
    end

    test "reads the same whether the device has a place now or has none", ctx do
      [active, absent] =
        for status <- ["active", "absent"] do
          answer = %{network_id: ctx.org.id, node_id: ctx.devices.ada, status: status}
          rest = [row(ctx, :bob), row(ctx, :cy)]
          control(%{"place" => {200, answer}, "waiting" => {200, %{waiting: rest}}})

          pressed = let_in(ctx.bob_conn, ctx.devices.ada)
          next = pressed |> recycle() |> get(redirected_to(pressed))

          {pressed.status, redirected_to(pressed), pressed.assigns.flash,
           next |> html_response(200) |> without_form_token(), ControlStub.calls()}
        end

      assert active == absent
    end

    test "is sent once more, with its key, where there was no answer", ctx do
      for first <- [:no_answer, {503, %{error: "retry"}}],
          act <- [&set(&1, "on"), &set(&1, "off"), &let_in(&1, ctx.devices.ada)] do
        ControlStub.answer_in_turn([first, :ok])
        assert info(act.(ctx.bob_conn))
        assert [one, two] = ControlStub.full_calls()
        assert one == two
      end
    end

    test "is not said to be done, or not done, where that is not known", ctx do
      in_use = {409, %{error: "idempotency_key_in_use"}}

      for answers <- [
            [:no_answer, :no_answer],
            [{503, %{error: "retry"}}, :no_answer],
            [:no_answer, in_use],
            [:no_answer, {500, %{error: "unavailable"}}],
            [{500, %{error: "unavailable"}}],
            [{:text, 502, "<html></html>"}],
            [{200, %{}}]
          ],
          act <- [&set(&1, "on"), &set(&1, "off"), &let_in(&1, ctx.devices.ada)] do
        ControlStub.answer_in_turn(answers)
        conn = act.(ctx.bob_conn)
        assert error(conn) == ApprovalHTML.problem(:unsure), inspect(answers)
        refute info(conn)
        assert length(ControlStub.calls()) == length(answers)
      end
    end

    test "that was refused says why, and that nothing was changed", ctx do
      for {error, said} <- [
            {"claim_changed", "signed in again"},
            {"not_a_member", "has not finished joining"},
            {"not_a_persons_device", "not a person's device"},
            {"network_closed", "network is closed"},
            {"no_gateway", "cannot take devices in right now"},
            {"another", "could not do that"}
          ] do
        ControlStub.answer_in_turn([{409, %{error: error}}])
        said_here = error(let_in(ctx.bob_conn, ctx.devices.ada))
        assert said_here =~ "Nothing was changed."
        assert said_here =~ said
      end

      retry = {503, %{error: "retry"}}

      for answers <- [
            [{404, %{error: "not_found"}}],
            [{404, %{errors: %{detail: "Not Found"}}}],
            [{422, %{error: "invalid"}}],
            [retry, retry]
          ],
          act <- [&set(&1, "on"), &set(&1, "off"), &let_in(&1, ctx.devices.ada)] do
        ControlStub.answer_in_turn(answers)
        assert error(act.(ctx.bob_conn)) =~ "Nothing was changed.", inspect(answers)
      end
    end

    @tag :capture_log
    test "waits for nothing, and pauses nothing, whatever is answered", ctx do
      ControlStub.answer_in_turn([{404, %{error: "not_found"}}])
      let_in(ctx.bob_conn, ctx.devices.ada)
      refute State.paused?()

      State.pause("a test")
      ControlStub.expect_silence()
      assert error(set(ctx.bob_conn, "on")) =~ "Nothing was changed."
      assert page(ctx.bob_conn, 503) =~ "6net could not show this right now"
    end
  end

  # The token against forged forms is another at every rendering.
  defp without_form_token(page) do
    assert page =~ ~s(name="_csrf_token" value=")
    String.replace(page, ~r/name="_csrf_token" value="[^"]*"/, "")
  end
end
