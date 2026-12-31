defmodule SixnetAccountsWeb.AbsenceWebTest do
  @moduledoc """
  A device's page: keeping it out of an organisation and letting it back, in
  whose name each call is made, what its person is told of how it stands, and
  what an owner is not.
  """

  use SixnetAccountsWeb.ConnCase, async: false

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Share
  alias SixnetAccountsWeb.DevicesHTML

  @unreadable [
    :no_answer,
    {404, %{error: "not_found"}},
    {404, %{errors: %{detail: "Not Found"}}},
    {403, %{error: "read_only"}},
    {500, %{error: "unavailable"}},
    {200, %{}},
    {:text, 200, "<html></html>"}
  ]

  # Bob owns Acme, which Ada is a member of. Ada owns Beta alone. Each has a
  # device that is listed in their own network.
  setup do
    {bob_conn, bob} = signed_in("bob@example.com")
    {ada_conn, ada} = signed_in("ada@example.com")
    acme = org!("Acme")
    beta = org!("Beta")
    membership!(acme, bob, role: :owner)
    membership!(acme, ada)
    membership!(beta, ada, role: :owner)

    ctx = %{
      acme: acme,
      beta: beta,
      bob: bob,
      ada: ada,
      bob_conn: bob_conn,
      ada_conn: ada_conn,
      laptop: joined!(ada, "ada-laptop"),
      bobs: joined!(bob, "bob-laptop")
    }

    control(%{})
    ctx
  end

  defp signed_in(email) do
    conn = sign_in(build_conn(), email)
    {conn, Repo.get_by!(Account, email: email)}
  end

  defp org!(name) do
    Repo.insert!(%Org{
      name: name,
      slug: String.downcase(name),
      personal: false,
      prefix: ControlStub.prefix(nil),
      network_requested_at: DateTime.utc_now()
    })
  end

  defp joined!(account, name, fields \\ []) do
    id = UUIDv7.generate()
    claim = ControlStub.claim_of(id)
    device = device!(account, [node_id: id, name: name, enrollment_id: claim] ++ fields)
    addressed!(device.node_id, Orgs.personal(account))
    device
  end

  defp addressed!(node_id, org) do
    now = DateTime.utc_now()

    Repo.insert_all(DeviceAddress, [
      %{node_id: node_id, org_id: org.id, address: "fd06::1", inserted_at: now, updated_at: now}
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

  defp absences(ctx, rows), do: %{"/people/#{ctx.ada.id}/absences" => {200, %{absences: rows}}}

  defp absent(network, device) do
    %{network_id: network, node_id: device.node_id, enrollment_id: device.enrollment_id}
  end

  defp node_path(org, device), do: "/networks/#{org.id}/nodes/#{device.node_id}"
  defp absence_path(org, device), do: node_path(org, device) <> "/absence"

  defp waiting(org, device, owner), do: list("waiting", org, device, owner)
  defp removed(org, device, owner), do: list("removed", org, device, owner)

  defp list(name, org, device, owner) do
    row = %{
      node_id: device.node_id,
      name: device.name,
      owner: %{kind: "user", id: owner.id, name: "x"},
      enrollment_id: device.enrollment_id
    }

    %{"/networks/#{org.id}/#{name}" => {200, %{name => [row]}}}
  end

  defp page(conn, device, status \\ 200),
    do: conn |> get("/devices/#{device.node_id}") |> html_response(status)

  defp press(conn, what, device, slug \\ "acme", claim \\ nil) do
    post(conn, "/devices/#{device.node_id}/orgs/#{slug}/#{what}", %{
      "enrollment_id" => claim || device.enrollment_id || ""
    })
  end

  defp error(conn), do: Phoenix.Flash.get(conn.assigns.flash, :error)
  defp info(conn), do: Phoenix.Flash.get(conn.assigns.flash, :info)

  # What the page says of one organisation, and its button.
  defp row(page, name) do
    [_before, rest] = String.split(page, ~s(<strong class="break">#{name}</strong>), parts: 2)
    rest |> String.split("</li>", parts: 2) |> hd()
  end

  describe "in whose name" do
    test "each call is made, and as one who reads or who may change", ctx do
      %{acme: acme, beta: beta, ada: ada, laptop: laptop} = ctx
      personal = Orgs.personal(ada)

      reads =
        [{"GET", "/people/#{ada.id}/absences"}] ++
          for org <- [acme, beta],
              path <- [
                node_path(org, laptop),
                "/networks/#{org.id}/removed",
                "/networks/#{org.id}/waiting"
              ],
              do: {"GET", path}

      unnamed = joined!(ada, "old", enrollment_id: nil)

      control(%{
        node_path(personal, unnamed) =>
          {200, ControlStub.node(unnamed.node_id, ada.id, "fd06::1")}
      })

      find = {"GET", node_path(personal, unnamed)}

      steps = [
        {fn -> page(ctx.ada_conn, laptop) end, reads},
        {fn -> press(ctx.ada_conn, "keep-out", laptop) end,
         [{"PUT", absence_path(acme, laptop)}]},
        {fn -> press(ctx.ada_conn, "let-back", laptop) end,
         [{"DELETE", absence_path(acme, laptop)}]},
        {fn -> press(ctx.ada_conn, "keep-out", unnamed) end,
         [find, {"PUT", absence_path(acme, unnamed)}]},
        {fn -> press(ctx.ada_conn, "let-back", unnamed) end,
         [find, {"DELETE", absence_path(acme, unnamed)}]}
      ]

      for {act, expected} <- steps do
        act.()
        calls = ControlStub.full_calls()
        # The organisations are read side by side.
        assert Enum.sort(Enum.map(calls, &{&1.method, &1.path})) == Enum.sort(expected)

        for call <- calls do
          assert %{kind: "user", id: id} = call.actor
          assert id == ada.id
          assert call.role == if(call.method == "GET", do: "read", else: "manage")
          assert call.query == ""
          refute call.path =~ ctx.bob.id
          refute inspect(call.actor) =~ ctx.bob.id
        end
      end
    end

    test "what somebody keeps out is asked for in their own name alone", ctx do
      page(ctx.bob_conn, ctx.bobs)
      assert [%{path: path, actor: %{id: actor}} | _more] = ControlStub.full_calls()
      assert path == "/people/#{ctx.bob.id}/absences"
      assert actor == ctx.bob.id
    end

    test "each press has a key of its own, and no form holds one", ctx do
      for what <- ["keep-out", "let-back", "keep-out", "let-back"],
          do: press(ctx.ada_conn, what, ctx.laptop)

      keys = Enum.map(ControlStub.full_calls(), & &1.key)
      assert length(keys) == 4 and Enum.uniq(keys) == keys
      assert Enum.all?(keys, &is_binary/1)
      refute page(ctx.ada_conn, ctx.laptop) =~ "key"
    end
  end

  describe "who may" do
    test "nobody but its person, an owner of the organisation neither, and nothing is sent",
         ctx do
      gone = joined!(ctx.bob, "gone", removed_at: DateTime.utc_now())

      answers =
        for id <- [ctx.laptop.node_id, gone.node_id, UUIDv7.generate(), "a-device"],
            conn <- [
              get(ctx.bob_conn, "/devices/#{id}"),
              press(ctx.bob_conn, "keep-out", %{ctx.laptop | node_id: id}),
              press(ctx.bob_conn, "let-back", %{ctx.laptop | node_id: id})
            ],
            do: html_response(conn, 404)

      assert length(Enum.uniq(answers)) == 1
      assert build_conn() |> get("/devices/#{ctx.laptop.node_id}") |> redirected_to() =~ "/login"
      assert ControlStub.calls() == []
    end

    test "in no organisation they are not in", ctx do
      Repo.update_all(
        from(m in Membership, where: m.org_id == ^ctx.acme.id and m.account_id == ^ctx.ada.id),
        set: [ended_at: DateTime.utc_now()]
      )

      for slug <- ["acme", "nothing"],
          what <- ["keep-out", "let-back"],
          do: assert(ctx.ada_conn |> press(what, ctx.laptop, slug) |> html_response(404))

      assert ControlStub.calls() == []
    end

    test "never in the personal organisation, nor in one with no network yet", ctx do
      personal = Orgs.personal(ctx.ada)
      personal |> Ecto.Changeset.change(prefix: "fd06:6e7:0:9::/80") |> Repo.update!()
      Repo.update_all(from(o in Org, where: o.id == ^ctx.acme.id), set: [prefix: nil])

      for {slug, reason} <- [{personal.slug, :personal}, {"acme", :org_not_ready}],
          what <- ["keep-out", "let-back"] do
        conn = press(ctx.ada_conn, what, ctx.laptop, slug)
        assert redirected_to(conn) == "/devices/#{ctx.laptop.node_id}"
        assert error(conn) == DevicesHTML.problem(reason)
      end

      assert ControlStub.calls() == []
      page = page(ctx.ada_conn, ctx.laptop)
      refute page =~ personal.slug
      assert row(page, "Acme") =~ "network is not ready yet"
      refute row(page, "Acme") =~ "<form"
      assert row(page, "Beta") =~ "<form"
    end

    test "not while the device is being removed", ctx do
      {:ok, _lane} = SixnetAccounts.Cli.Devices.remove(ctx.ada, ctx.laptop.node_id)

      for what <- ["keep-out", "let-back"],
          do:
            assert(
              error(press(ctx.ada_conn, what, ctx.laptop)) == DevicesHTML.problem(:being_removed)
            )

      assert ControlStub.calls() == []

      for rows <- [[], [absent(ctx.acme.id, ctx.laptop)]] do
        control(absences(ctx, rows))
        page = page(ctx.ada_conn, ctx.laptop)
        assert page =~ "is being removed"
        refute page =~ "/keep-out"
        refute page =~ "/let-back"
      end
    end

    test "not before it is listed in its person's own network, but it may be let back", ctx do
      Repo.delete_all(from(a in DeviceAddress, where: a.node_id == ^ctx.laptop.node_id))
      # It is in Acme first, which does not make it one that has joined.
      addressed!(ctx.laptop.node_id, ctx.acme)

      refused = press(ctx.ada_conn, "keep-out", ctx.laptop)
      assert error(refused) == DevicesHTML.problem(:not_joined_yet)
      assert ControlStub.calls() == []

      control(absences(ctx, [absent(ctx.acme.id, ctx.laptop)]))
      page = page(ctx.ada_conn, ctx.laptop)
      assert page =~ "has not finished joining"
      assert row(page, "Acme") =~ "/let-back"
      refute page =~ "/keep-out"
      assert info(press(ctx.ada_conn, "let-back", ctx.laptop))
    end
  end

  describe "the claim" do
    test "is the row's, and a page from before another is told so with nothing sent", ctx do
      press(ctx.ada_conn, "keep-out", ctx.laptop)
      assert [%{body: body}] = ControlStub.full_calls()
      assert body == %{"enrollment_id" => ctx.laptop.enrollment_id}

      for what <- ["keep-out", "let-back"], said <- [UUIDv7.generate(), "", "x", ["x"]] do
        conn =
          post(ctx.ada_conn, "/devices/#{ctx.laptop.node_id}/orgs/acme/#{what}", %{
            "enrollment_id" => said
          })

        assert error(conn) == DevicesHTML.problem(:claim_changed)
      end

      unsaid = post(ctx.ada_conn, "/devices/#{ctx.laptop.node_id}/orgs/acme/keep-out", %{})
      assert error(unsaid) == DevicesHTML.problem(:claim_changed)
      assert ControlStub.calls() == []
    end

    test "is read where the row has none, and never sent as none", ctx do
      device = joined!(ctx.ada, "old", enrollment_id: nil)
      find = node_path(Orgs.personal(ctx.ada), device)
      node = ControlStub.node(device.node_id, ctx.ada.id, "fd06::1")
      assert page(ctx.ada_conn, device) =~ ~s(name="enrollment_id" value="")

      for {what, method} <- [{"keep-out", "PUT"}, {"let-back", "DELETE"}] do
        control(%{find => {200, node}})
        assert info(press(ctx.ada_conn, what, device))
        assert [%{method: "GET"}, %{method: ^method, body: body}] = ControlStub.full_calls()
        assert body == %{"enrollment_id" => ControlStub.claim_of(device.node_id)}

        for answer <-
              @unreadable ++
                [
                  {200, %{node | "enrollment_id" => nil}},
                  {200, %{node | "enrollment_id" => "x"}},
                  {200, Map.delete(node, "enrollment_id")},
                  {200, %{node | "owner" => %{"kind" => "user", "id" => ctx.bob.id}}},
                  {200, %{node | "owner" => %{"kind" => "machine", "id" => ctx.ada.id}}},
                  {200, %{node | "node_id" => UUIDv7.generate()}}
                ] do
          control(%{find => answer})
          conn = press(ctx.ada_conn, what, device)
          assert error(conn) == DevicesHTML.problem(:claim_unknown), inspect(answer)
          assert ControlStub.calls() == [{"GET", find}]
        end
      end
    end
  end

  describe "the page" do
    test "says how the device stands in each organisation, and offers what may be done", ctx do
      %{acme: acme, laptop: laptop, ada: ada} = ctx
      node = ControlStub.node(laptop.node_id, ada.id, "fd06::a")

      for {answers, said, offered} <- [
            {absences(ctx, [absent(acme.id, laptop)]), "You keep it out", "let-back"},
            {%{node_path(acme, laptop) => {200, node}}, "In, at fd06::a", "keep-out"},
            {waiting(acme, laptop, ada), "Waiting for an owner to let it in", "keep-out"},
            {removed(acme, laptop, ada), "An owner took it out. An owner can let it back in",
             "keep-out"},
            {Map.merge(removed(acme, laptop, ada), waiting(acme, laptop, ada)),
             "An owner took it out", "keep-out"},
            {%{}, "Not in at the moment, and not because of you", "keep-out"}
          ] do
        control(answers)
        page = page(ctx.ada_conn, laptop)
        assert row(page, "Acme") =~ said
        assert row(page, "Acme") =~ ~s(/devices/#{laptop.node_id}/orgs/acme/#{offered}")
        assert row(page, "Acme") =~ ~s(value="#{laptop.enrollment_id}")
        assert row(page, "Beta") =~ "Not in at the moment"
      end
    end

    test "says that they keep it out before anything else, and asks no more of it", ctx do
      node = ControlStub.node(ctx.laptop.node_id, ctx.ada.id, "fd06::a")

      ctx
      |> absences([absent(ctx.acme.id, ctx.laptop)])
      |> Map.merge(%{node_path(ctx.acme, ctx.laptop) => {200, node}})
      |> Map.merge(waiting(ctx.acme, ctx.laptop, ctx.ada))
      |> Map.merge(removed(ctx.acme, ctx.laptop, ctx.ada))
      |> control()

      assert row(page(ctx.ada_conn, ctx.laptop), "Acme") =~ "You keep it out"
      refute Enum.any?(ControlStub.calls(), &(elem(&1, 1) =~ ctx.acme.id))
    end

    test "is about this device, and not about another of theirs", ctx do
      other = joined!(ctx.ada, "ada-phone")

      ctx
      |> absences([absent(ctx.acme.id, other)])
      |> Map.merge(waiting(ctx.acme, other, ctx.ada))
      |> Map.merge(removed(ctx.acme, other, ctx.ada))
      |> control()

      page = page(ctx.ada_conn, ctx.laptop)
      assert row(page, "Acme") =~ "Not in at the moment"
      refute page =~ "ada-phone"
    end

    test "counts those they are not in, and names none", ctx do
      elsewhere = for _n <- 1..2, do: UUIDv7.generate()

      for {networks, said} <- [
            {Enum.take(elsewhere, 1), "1 organisation that you are not in now"},
            {elsewhere, "2 organisations that you are not in now"}
          ] do
        control(absences(ctx, Enum.map([ctx.acme.id | networks], &absent(&1, ctx.laptop))))
        page = page(ctx.ada_conn, ctx.laptop)
        assert page =~ said
        for network <- networks, do: refute(page =~ network)
      end

      control(%{})
      refute page(ctx.ada_conn, ctx.laptop) =~ "that you are not in now"
    end

    test "does not say what they keep out, and offers nothing, unless it was told", ctx do
      no_node = %{network_id: ctx.acme.id, enrollment_id: nil}

      for answer <-
            @unreadable ++
              [
                {200, %{absences: nil}},
                {200, %{absences: [no_node]}},
                {200, %{absences: ["a network"]}},
                {200, %{absences: [%{absent(ctx.acme.id, ctx.laptop) | network_id: "x"}]}}
              ] do
        control(%{"/people/#{ctx.ada.id}/absences" => answer})
        page = page(ctx.ada_conn, ctx.laptop, 503)
        assert page =~ "could not show right now which organisations you keep", inspect(answer)
        refute page =~ "/keep-out"
        refute page =~ "/let-back"
        refute page =~ "You keep it out"
        assert ControlStub.calls() == [{"GET", "/people/#{ctx.ada.id}/absences"}]
      end
    end

    test "says of the one organisation it was not told of that it could not tell", ctx do
      not_theirs = ControlStub.node(ctx.laptop.node_id, ctx.bob.id, "fd06::a")

      answers =
        for(
          answer <- @unreadable ++ [{200, not_theirs}],
          answer != {404, %{error: "not_found"}},
          do: %{node_path(ctx.acme, ctx.laptop) => answer}
        ) ++
          for(
            list <- ["waiting", "removed"],
            answer <- @unreadable,
            do: %{"/networks/#{ctx.acme.id}/#{list}" => answer}
          )

      for answer <- answers do
        control(answer)
        page = page(ctx.ada_conn, ctx.laptop, 503)
        assert row(page, "Acme") =~ "could not tell right now", inspect(answer)
        assert row(page, "Beta") =~ "Not in at the moment", inspect(answer)
      end
    end

    test "tells of no other person's device that waits or was taken out", ctx do
      bobs = %{ctx.laptop | name: "bob-laptop"}
      control(Map.merge(waiting(ctx.acme, bobs, ctx.bob), removed(ctx.acme, bobs, ctx.bob)))
      page = page(ctx.ada_conn, ctx.laptop)
      refute page =~ "Waiting for an owner"
      refute page =~ "An owner took it out"
      refute page =~ "bob-laptop"
    end

    test "does not say that a device is in where its sign-in has lapsed", ctx do
      node =
        ctx.laptop.node_id
        |> ControlStub.node(ctx.ada.id, "fd06::a")
        |> Map.put("claim_lapsed", true)

      control(%{node_path(ctx.acme, ctx.laptop) => {200, node}})
      row = row(page(ctx.ada_conn, ctx.laptop), "Acme")
      refute row =~ "In, at"
      assert row =~ "sign-in has expired"
      assert row =~ "/keep-out"
    end

    test "does not count an organisation that is closed as one to join again", ctx do
      Repo.update_all(from(o in Org, where: o.id == ^ctx.acme.id),
        set: [closed_at: DateTime.utc_now()]
      )

      control(absences(ctx, [absent(ctx.acme.id, ctx.laptop)]))
      refute page(ctx.ada_conn, ctx.laptop) =~ "that you are not in now"
    end

    test "is a wide console, and says where it is in the top bar", ctx do
      page = page(ctx.ada_conn, ctx.laptop)
      assert page =~ ~s(<body class="shell-console">)
      assert page =~ ~s(<a href="/" aria-current="page">Overview</a>)
    end

    test "is linked from the first page, for each device", ctx do
      assert ctx.ada_conn |> get("/") |> html_response(200) =~
               ~s(href="/devices/#{ctx.laptop.node_id}")
    end

    test "says so where they are in no shared organisation", ctx do
      Repo.update_all(from(m in Membership, where: m.org_id in ^[ctx.acme.id, ctx.beta.id]),
        set: [ended_at: DateTime.utc_now()]
      )

      assert page(ctx.ada_conn, ctx.laptop) =~ "You are in no shared organisation."
    end
  end

  describe "a change" do
    test "says what was done", ctx do
      out = press(ctx.ada_conn, "keep-out", ctx.laptop)
      assert redirected_to(out) == "/devices/#{ctx.laptop.node_id}"
      assert info(out) =~ "This device is out of Acme"
      back = press(ctx.ada_conn, "let-back", ctx.laptop)
      assert info(back) =~ "You no longer keep this device out of Acme"
    end

    test "is sent once more, with its key, where there was no answer", ctx do
      for first <- [:no_answer, {503, %{error: "retry"}}], what <- ["keep-out", "let-back"] do
        ControlStub.answer_in_turn([first, :ok])
        assert info(press(ctx.ada_conn, what, ctx.laptop))
        assert [one, two] = ControlStub.full_calls()
        assert one == two
      end
    end

    test "is not said to be done, or not done, where that is not known", ctx do
      in_use = {409, %{error: "idempotency_key_in_use"}}

      for answers <- [
            [:no_answer, :no_answer],
            [{503, %{error: "retry"}}, :no_answer],
            [in_use],
            [:no_answer, in_use],
            [:no_answer, {401, %{error: "unauthorized"}}],
            [:no_answer, {404, %{errors: %{detail: "Not Found"}}}],
            [{500, %{error: "unavailable"}}],
            [{200, %{}}],
            [{200, %{absent: "yes"}}]
          ],
          # Whether it is kept out is read back, which here does not tell.
          {what, read_back} <- [
            {"keep-out", [:no_answer]},
            {"keep-out", [{200, %{absences: []}}]},
            {"let-back", []}
          ] do
        ControlStub.answer_in_turn(answers ++ read_back)
        conn = press(ctx.ada_conn, what, ctx.laptop)
        assert error(conn) == DevicesHTML.problem(:unsure), inspect(answers)
        refute info(conn)
        assert redirected_to(conn) == "/devices/#{ctx.laptop.node_id}"
        assert length(ControlStub.calls()) == length(answers ++ read_back)
      end
    end

    test "that was refused says that nothing was changed", ctx do
      retry = {503, %{error: "retry"}}

      for {answers, reason} <- [
            {[{409, %{error: "claim_changed"}}], :claim_changed},
            {[:no_answer, {409, %{error: "claim_changed"}}], :claim_changed},
            {[{404, %{error: "not_found"}}], :refused},
            {[:no_answer, {404, %{error: "not_found"}}], :refused},
            {[{404, %{errors: %{detail: "Not Found"}}}], :refused},
            {[{422, %{error: "invalid"}}], :refused},
            {[retry, retry], :refused}
          ],
          what <- ["keep-out", "let-back"] do
        ControlStub.answer_in_turn(answers)
        said = error(press(ctx.ada_conn, what, ctx.laptop))
        assert said == DevicesHTML.problem(reason), inspect(answers)
        assert said =~ "Nothing was changed."
      end

      refute State.paused?()
    end
  end

  describe "what it shares" do
    setup ctx do
      share =
        share!(ctx.acme, ctx.ada, node_id: ctx.laptop.node_id, service_id: UUIDv7.generate())

      # Its other shares, which are none of this.
      others = [
        share!(ctx.beta, ctx.ada, node_id: ctx.laptop.node_id),
        share!(ctx.acme, ctx.ada, node_id: joined!(ctx.ada, "ada-phone").node_id),
        share!(ctx.acme, ctx.bob, node_id: ctx.bobs.node_id)
      ]

      %{share: share, others: others}
    end

    defp live?(share), do: is_nil(Repo.reload!(share).removed_at)

    test "is closed once it is kept out, by the way that unsharing goes, and stays so", ctx do
      assert info(press(ctx.ada_conn, "keep-out", ctx.laptop))
      refute live?(ctx.share)
      assert Enum.all?(ctx.others, &live?/1)

      service = ctx.share.service_id

      assert [{"PUT", _absence}, {"DELETE", closed}] = ControlStub.calls()
      assert closed == "/networks/#{ctx.acme.id}/services/#{service}"
      assert [%Command{kind: :unshare_port, state: :delivered} = sent] = Repo.all(Command)
      assert sent.actor["id"] == ctx.ada.id

      # Kept out again, there is nothing more to close; let back, nothing opens.
      for what <- ["keep-out", "let-back"], do: press(ctx.ada_conn, what, ctx.laptop)
      assert Enum.map(ControlStub.calls(), &elem(&1, 0)) == ["PUT", "DELETE"]
      refute live?(ctx.share)
      assert length(Repo.all(Command)) == 1
    end

    test "is cancelled where it was not sent, and followed by its removal", ctx do
      for {state, lost?, kinds} <- [
            {:queued, false, [{:share_port, :cancelled}, {:unshare_port, :queued}]},
            {:unanswered, true, [{:share_port, :unanswered}, {:unshare_port, :queued}]}
          ] do
        Repo.delete_all(Command)
        Repo.delete_all(Share)
        share = share!(ctx.acme, ctx.ada, node_id: ctx.laptop.node_id)
        sent = command!(fn -> Commands.share_port(ctx.acme, share, nil) end)

        Repo.update_all(from(c in Command, where: c.id == ^sent.id),
          set: [state: state, lost_answer: lost?]
        )

        lanes =
          SixnetAccounts.Cli.Shares.withdraw_kept_out(ctx.ada, ctx.acme.id, ctx.laptop.node_id)

        assert lanes == [ctx.acme.id]
        refute live?(share)
        assert Repo.all(from(c in Command, order_by: c.seq, select: {c.kind, c.state})) == kinds
      end
    end

    test "is closed as well where only the read after says that it is kept out", ctx do
      in_use = {409, %{error: "idempotency_key_in_use"}}
      kept_out = {200, %{absences: [absent(ctx.acme.id, ctx.laptop)]}}

      for answers <- [[:no_answer, :no_answer], [:no_answer, in_use], [{200, %{}}]] do
        Repo.delete_all(Command)
        Repo.update_all(from(s in Share, where: s.id == ^ctx.share.id), set: [removed_at: nil])
        ControlStub.answer_in_turn(answers ++ [kept_out, :ok])

        assert info(press(ctx.ada_conn, "keep-out", ctx.laptop)) =~ "is out of Acme"
        refute live?(ctx.share)
        assert Enum.all?(ctx.others, &live?/1)
        calls = ControlStub.full_calls()
        assert [%{method: "GET"} = read, %{method: "DELETE"}] = Enum.take(calls, -2)
        assert read.path == "/people/#{ctx.ada.id}/absences"
        assert {read.actor.id, read.role} == {ctx.ada.id, "read"}
      end
    end

    test "is left as it is where the device was not kept out, or that is not known", ctx do
      elsewhere = [absent(ctx.beta.id, ctx.laptop), absent(ctx.acme.id, ctx.bobs)]

      for answers <- [
            [:no_answer, :no_answer, :no_answer],
            [:no_answer, :no_answer, {200, %{absences: elsewhere}}],
            [{409, %{error: "claim_changed"}}],
            [{404, %{error: "not_found"}}]
          ] do
        ControlStub.answer_in_turn(answers)
        assert error(press(ctx.ada_conn, "keep-out", ctx.laptop))
        assert live?(ctx.share)
        assert Repo.all(Command) == []
      end
    end

    test "is not touched by letting the device back", ctx do
      assert info(press(ctx.ada_conn, "let-back", ctx.laptop))
      assert live?(ctx.share)
      assert Repo.all(Command) == []
    end

    @tag :capture_log
    test "is closed later where the lane cannot be delivered now, and the device is out", ctx do
      control(%{
        "/networks/#{ctx.acme.id}/services/#{ctx.share.service_id}" =>
          {500, %{error: "unavailable"}}
      })

      assert info(press(ctx.ada_conn, "keep-out", ctx.laptop)) =~ "is out of Acme"
      refute live?(ctx.share)
      assert [%Command{state: :unanswered}] = Repo.all(Command)

      control(%{})
      Repo.update_all(Command, set: [next_attempt_at: nil])
      assert Lanes.deliver(ctx.acme.id) == :done
    end
  end

  describe "an owner" do
    test "is told nothing of it on any page of the organisation's", ctx do
      addressed!(ctx.bobs.node_id, ctx.acme)

      # Everything an owner's pages read, for a device that is kept out, and for
      # one that is not there for another reason.
      [kept_out, not_there] =
        for rows <- [[absent(ctx.acme.id, ctx.laptop)], []] do
          control(absences(ctx, rows))

          pages =
            for path <- ["", "/devices", "/activity", "/refusals", "/check", "/policy"],
                do:
                  ctx.bob_conn
                  |> get("/orgs/acme" <> path)
                  |> html_response(200)
                  |> String.replace(~r/name="_csrf_token" value="[^"]*"/, "")

          calls = ControlStub.calls()
          refute Enum.any?(calls, &(elem(&1, 1) =~ "absence"))
          for page <- pages, do: refute(page =~ "ada-laptop")
          {pages, calls}
        end

      assert kept_out == not_there
      assert Repo.get!(Device, ctx.laptop.node_id).removed_at == nil
    end
  end
end
