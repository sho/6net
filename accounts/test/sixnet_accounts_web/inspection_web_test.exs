defmodule SixnetAccountsWeb.InspectionWebTest do
  @moduledoc """
  The pages that say how a network is doing: who is shown which, and what of
  the control API's answers is on them.
  """

  use SixnetAccountsWeb.ConnCase, async: false

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Inspection
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccountsWeb.InspectionHTML

  @pages ~w(check refusals activity)

  # An organisation of Bob's that Ada is a member of, each with a device in
  # it, and Eve, who is in no organisation of theirs and has a device too.
  setup do
    {bob_conn, bob} = signed_in("bob@example.com")
    {ada_conn, ada} = signed_in("ada@example.com")
    {eve_conn, eve} = signed_in("eve@example.com")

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
    server = placed!(org, bob, "server.bob", "fd06:6e7:0:3::2")
    laptop = placed!(org, ada, "laptop.ada", "fd06:6e7:0:3::3")
    theirs = device!(eve, name: "laptop.eve").node_id

    ControlStub.answer_with(fn _call -> :ok end)

    %{
      org: org,
      bob: bob,
      ada: ada,
      eve: eve,
      bob_conn: bob_conn,
      ada_conn: ada_conn,
      eve_conn: eve_conn,
      server: server,
      laptop: laptop,
      theirs: theirs
    }
  end

  defp signed_in(email) do
    conn = sign_in(build_conn(), email)
    {conn, Repo.get_by!(Account, email: email)}
  end

  defp placed!(org, account, name, address) do
    %{node_id: node_id} = device!(account, name: name)
    Repo.insert!(%DeviceAddress{node_id: node_id, org_id: org.id, address: address})
    node_id
  end

  defp read(conn, path, status \\ 200),
    do: conn |> get("/orgs/acme/" <> path) |> html_response(status)

  defp flash(conn), do: Phoenix.Flash.get(conn.assigns.flash, :error)

  # The control API answers this read with that, and any other call fails.
  defp control(suffix, answer) do
    ControlStub.answer_with(fn %{method: "GET", path: path} ->
      assert String.ends_with?(path, "/" <> suffix)
      answer
    end)
  end

  # What it would say of everybody, to somebody it takes for a manager.
  defp tell_all(ctx) do
    ControlStub.answer_with(fn %{path: path} ->
      case path |> String.split("/") |> List.last() do
        "refusals" -> {200, %{refusals: [refusal(ctx, %{})]}}
        "timeline" -> {200, %{events: [event(%{})]}}
        "check" -> {200, %{allowed: true, basis: "acl_policy", service: nil}}
      end
    end)
  end

  defp refusal(ctx, fields) do
    Map.merge(
      %{
        id: UUIDv7.generate(),
        source: "laptop-ada",
        source_node_id: ctx.laptop,
        destination: "server-bob",
        destination_node_id: ctx.server,
        protocol: "tcp",
        port: 5432,
        count: 3,
        first_seen_at: "2026-12-29T08:00:00.000000Z",
        last_seen_at: "2026-12-30T09:15:00.000000Z",
        reason: "no_grant",
        can_allow: true
      },
      fields
    )
  end

  defp event(fields) do
    Map.merge(
      %{
        ledger: "node_grant_events",
        event_id: UUIDv7.generate(),
        type: "granted",
        at: "2026-12-30T09:15:00.123456Z",
        subject: %{kind: "node_grant", id: UUIDv7.generate(), name: nil},
        actor: %{kind: "user", display: "bob"},
        correlation_id: nil,
        causation_id: nil
      },
      fields
    )
  end

  defp ask(ctx, fields \\ %{}) do
    asked = %{"from" => ctx.laptop, "to" => ctx.server, "port" => "5432", "proto" => "tcp"}
    "check?" <> URI.encode_query(Map.merge(asked, fields))
  end

  describe "who is shown a page" do
    test "is nobody who is not a member, and nothing is asked for them", ctx do
      ControlStub.expect_silence()

      for page <- @pages ++ [ask(ctx)] do
        assert read(ctx.eve_conn, page, 404) =~ "There is nothing at this address.", page
        assert get(build_conn(), "/orgs/acme/" <> page).status == 302, page
      end
    end

    test "is a member, for the check, and an owner, for the other two", ctx do
      tell_all(ctx)
      assert read(ctx.ada_conn, ask(ctx)) =~ "Allowed"
      assert [%{actor: actor}] = ControlStub.full_calls()
      assert actor.id == ctx.ada.id

      for page <- ["refusals", "activity"] do
        told = get(ctx.ada_conn, "/orgs/acme/" <> page)
        assert redirected_to(told) == "/orgs/acme"
        assert flash(told) == "Only an owner can see that."
        assert ControlStub.calls() == [], page
      end

      assert read(ctx.bob_conn, "refusals") =~ "laptop.ada"
      assert read(ctx.bob_conn, "activity") =~ "was given an address here"
    end

    test "is decided anew each time, by the role and the membership as they are", ctx do
      tell_all(ctx)
      ada = from(m in Membership, where: m.account_id == ^ctx.ada.id and m.org_id == ^ctx.org.id)

      Repo.update_all(ada, set: [role: :owner])
      assert read(ctx.ada_conn, "refusals") =~ "laptop.ada"

      Repo.update_all(ada, set: [role: :member])
      ControlStub.calls()

      for page <- ["refusals", "activity"],
          do: assert(get(ctx.ada_conn, "/orgs/acme/#{page}").status == 302)

      Repo.update_all(ada, set: [role: :owner, ended_at: DateTime.utc_now()])
      for page <- @pages, do: read(ctx.ada_conn, page, 404)
      assert ControlStub.calls() == []
    end

    test "is nobody once the organisation is closed", ctx do
      ControlStub.expect_silence()
      ctx.org |> Ecto.Changeset.change(closed_at: DateTime.utc_now()) |> Repo.update!()
      for page <- @pages, do: read(ctx.bob_conn, page, 404)
    end

    test "is shown it as wide as the organisation's page", ctx do
      tell_all(ctx)

      for page <- @pages do
        assert read(ctx.bob_conn, page) =~ ~s(<body class="shell-console">), page
      end
    end

    test "is offered it on the organisation's page", ctx do
      assert ctx.bob_conn |> links() |> Enum.sort() == Enum.sort(@pages)
      assert links(ctx.ada_conn) == ["check"]
    end

    defp links(conn) do
      page = conn |> get("/orgs/acme") |> html_response(200)
      for page_name <- @pages, page =~ ~s(href="/orgs/acme/#{page_name}"), do: page_name
    end
  end

  describe "the check" do
    test "asks nothing until it is asked, and offers the devices listed here", ctx do
      ControlStub.expect_silence()
      page = read(ctx.ada_conn, "check")
      for id <- [ctx.laptop, ctx.server], do: assert(page =~ ~s(<option value="#{id}">))
      refute page =~ ctx.theirs
      refute page =~ "answer-title"
    end

    test "tells a member, and no owner, that one of the two has to be theirs", ctx do
      said = "One of the two has to be yours."
      assert read(ctx.ada_conn, "check") =~ said
      refute read(ctx.bob_conn, "check") =~ said
    end

    test "says whether, and why, and keeps what was asked", ctx do
      for {answer, said} <- [
            {%{allowed: true, basis: "acl_policy"}, "The access policy allows it."},
            {%{allowed: true, basis: "same_owner"}, "the same person&#39;s"},
            {%{allowed: true, basis: "explicit"}, "was opened for this device"},
            {%{allowed: true, basis: "a word from later"}, "port 5432."}
          ] do
        control("check", {200, answer})
        page = read(ctx.bob_conn, ask(ctx))
        assert page =~ "</svg>Allowed</h2>"
        refute page =~ "Not allowed"
        refute page =~ "a word from later"
        assert page =~ said
        assert page =~ ~s(<option value="#{ctx.laptop}" selected>)
        assert page =~ ~s(value="5432")
      end

      for reason <- ~w(no_grant port_not_declared grant_expired claim_expired not_in_network
              network_closed) do
        control("check", {200, %{allowed: false, reason: reason}})
        page = read(ctx.bob_conn, ask(ctx))
        assert page =~ "Not allowed"
        refute page =~ "did not say why"
        refute page =~ reason
      end

      control("check", {200, %{allowed: false, reason: "a word from later"}})
      page = read(ctx.bob_conn, ask(ctx, %{"proto" => "udp"}))
      assert page =~ "Not allowed"
      assert page =~ "UDP port 5432. 6net did not say why."
      refute page =~ "a word from later"

      assert URI.decode_query(List.last(ControlStub.full_calls()).query) == %{
               "from" => ctx.laptop,
               "to" => ctx.server,
               "port" => "5432",
               "proto" => "udp"
             }
    end

    # What each word of the control API's is to an owner, and whether a member
    # reads it where the other device is somebody else's: that the organisation
    # is closed, and what allows it where that is the policy. Every other
    # refusal is one sentence.
    @reasons [
      {"no_grant", "Nothing here allows it: no rule of the policy and no share.", :an_owners},
      {"port_not_declared", "may reach the other, but not on this port.", :an_owners},
      {"network_closed", "network is closed.", :told},
      {"grant_expired", "It was allowed, and that has ended.", :an_owners},
      {"claim_expired", "The sign-in of one of the two has expired.", :an_owners},
      {"not_in_network", "One of the two has no address here any more.", :an_owners},
      {"stale_filter", "had not been told of that yet.", :an_owners},
      {"a word from later", "6net did not say why.", :an_owners},
      {nil, "6net did not say why.", :an_owners}
    ]
    @bases [
      {"acl_policy", "The access policy allows it.", :told},
      {"same_owner", "Both devices are the same person&#39;s", :untold},
      {"explicit", "was opened for this device", :untold},
      {"a word from later", "port 5432. </p>", :untold}
    ]
    @an_owners "Nothing lets the one reach the other now. An owner of this organisation can see why."

    test "gives an owner every reason, and a member one sentence for all but a closed network",
         ctx do
      phone = placed!(ctx.org, ctx.ada, "phone.ada", "fd06:6e7:0:3::4")
      out = ask(ctx)
      back = ask(ctx, %{"from" => ctx.server, "to" => ctx.laptop})
      own = ask(ctx, %{"to" => phone})

      for {reason, said, member} <- @reasons do
        control("check", {200, %{allowed: false, reason: reason}})

        for {conn, asked} <- [{ctx.bob_conn, out}, {ctx.bob_conn, own}, {ctx.ada_conn, own}] do
          page = read(conn, asked)
          assert page =~ said, inspect(reason)
          refute page =~ @an_owners, inspect(reason)
        end

        for asked <- [out, back] do
          page = read(ctx.ada_conn, asked)
          assert page =~ "Not allowed</h2>"
          assert page =~ said == (member == :told), inspect(reason)
          assert page =~ @an_owners == (member == :an_owners), inspect(reason)
        end
      end
    end

    test "is the same page to a member, to the byte, as for a sign-in that has expired", ctx do
      # But for the token of the form that signs out, which is new each time.
      page = fn reason, asked ->
        control("check", {200, %{allowed: false, reason: reason}})
        page = read(ctx.ada_conn, asked)
        assert [_one] = Regex.scan(~r/name="_csrf_token" value="[^"]*"/, page)
        String.replace(page, ~r/name="_csrf_token" value="[^"]*"/, "")
      end

      for asked <- [ask(ctx), ask(ctx, %{"from" => ctx.server, "to" => ctx.laptop})] do
        expired = page.("claim_expired", asked)
        assert expired =~ @an_owners

        for {reason, _said, :an_owners} <- @reasons,
            do: assert(page.(reason, asked) == expired, inspect(reason))
      end
    end

    test "tells a member what allows it where that is the policy, and else only that", ctx do
      for {basis, said, member} <- @bases do
        control("check", {200, %{allowed: true, basis: basis}})
        assert read(ctx.bob_conn, ask(ctx)) =~ said, basis
        page = read(ctx.ada_conn, ask(ctx))
        assert page =~ "</svg>Allowed</h2>"
        assert page =~ "The access policy allows it." == (member == :told), basis
        unless member == :told, do: assert(page =~ ~r/port 5432\. <\/p>/, basis)
      end
    end

    test "is of a device of the member's own, or asks nothing", ctx do
      desktop = placed!(ctx.org, ctx.bob, "desktop.bob", "fd06:6e7:0:3::5")
      ControlStub.expect_silence()

      for {from, to} <- [{ctx.server, desktop}, {desktop, ctx.server}] do
        page = read(ctx.ada_conn, ask(ctx, %{"from" => from, "to" => to}), 422)
        assert page =~ "One of the two devices has to be yours."
        refute page =~ "answer-title"
      end

      # What was refused so is not counted as asked.
      counted = from(h in "rate_hits", where: h.limit == "access_check_by_account")
      assert Repo.aggregate(counted, :count) == 0

      control("check", {200, %{allowed: true, basis: "acl_policy"}})
      assert read(ctx.bob_conn, ask(ctx, %{"to" => desktop, "from" => ctx.server})) =~ "Allowed"

      # Their device stops being theirs to ask about once it is removed.
      ControlStub.expect_silence()
      gone = from(d in Device, where: d.node_id == ^ctx.laptop)
      Repo.update_all(gone, set: [removed_at: DateTime.utc_now()])
      read(ctx.ada_conn, ask(ctx), 422)
      page = read(ctx.ada_conn, "check")
      assert page =~ "You have no device with an address here to ask about."
      refute page =~ ~s(<form class="box-body)
      assert read(ctx.bob_conn, "check") =~ ~s(<form class="box-body)
    end

    test "is asked sixty times in ten minutes by one account, and then not", ctx do
      control("check", {200, %{allowed: true, basis: "acl_policy"}})
      now = DateTime.utc_now()

      hit = fn at ->
        %{limit: "access_check_by_account", subject: ctx.ada.id, at: DateTime.add(now, at)}
      end

      Repo.insert_all("rate_hits", for(_n <- 1..59, do: hit.(-60)) ++ [hit.(-700)])
      assert read(ctx.ada_conn, ask(ctx)) =~ "Allowed"
      ControlStub.calls()

      ControlStub.expect_silence()
      conn = get(ctx.ada_conn, "/orgs/acme/" <> ask(ctx))
      page = html_response(conn, 429)
      assert page =~ "You have asked as often as you may for now. Try again in 9 minutes."
      refute page =~ "answer-title"
      assert [seconds] = get_resp_header(conn, "retry-after")
      assert String.to_integer(seconds) in 480..540

      # The page itself is not limited, nor is anybody else.
      read(ctx.ada_conn, "check")
      control("check", {200, %{allowed: true, basis: "acl_policy"}})
      assert read(ctx.bob_conn, ask(ctx)) =~ "Allowed"
    end

    test "tells devices of one name apart by their addresses", ctx do
      [sixth, seventh] =
        for last <- [6, 7], do: placed!(ctx.org, ctx.ada, nil, "fd06:6e7:0:3::#{last}")

      page = read(ctx.bob_conn, "check")

      options =
        for [_all, said] <- Regex.scan(~r{<option value="[^"]+">(.*?)</option>}, page), do: said

      ada = ctx.ada.label
      assert "a device at fd06:6e7:0:3::6 (#{ada})" in options
      assert "a device at fd06:6e7:0:3::7 (#{ada})" in options
      assert "laptop.ada (#{ada})" in options

      control("check", {200, %{allowed: true, basis: "acl_policy"}})
      page = read(ctx.bob_conn, ask(ctx, %{"from" => sixth, "to" => seventh}))
      assert page =~ "<strong>a device at fd06:6e7:0:3::6</strong>"
      assert page =~ "<strong>a device at fd06:6e7:0:3::7</strong>"
    end

    test "shows no more of the answer than that", ctx do
      service = %{id: ctx.theirs, kind: "a-kind", port: 5432, node_id: ctx.theirs}
      answer = %{allowed: true, basis: "explicit", reach_grant_id: ctx.theirs, service: service}
      control("check", {200, answer})
      page = read(ctx.ada_conn, ask(ctx))
      refute page =~ ctx.theirs
      refute page =~ "a-kind"
    end

    test "is of two of the devices listed here, a port and a protocol, or asks nothing", ctx do
      ControlStub.expect_silence()

      for {fields, said} <- [
            {%{"to" => ctx.theirs}, "two of the devices listed"},
            {%{"from" => ctx.theirs}, "two of the devices listed"},
            {%{"to" => "fd06:6e7:0:3::1"}, "two of the devices listed"},
            {%{"to" => "laptop.ada"}, "two of the devices listed"},
            {%{"from" => ""}, "two of the devices listed"},
            {%{"to" => ctx.laptop}, "two different devices"},
            {%{"port" => "0"}, "from 1 to 65535"},
            {%{"port" => "65536"}, "from 1 to 65535"},
            {%{"port" => "22x"}, "from 1 to 65535"},
            {%{"port" => ""}, "from 1 to 65535"},
            {%{"proto" => "icmp"}, "TCP or UDP"}
          ] do
        assert read(ctx.ada_conn, ask(ctx, fields), 422) =~ said, inspect(fields)
      end

      read(ctx.ada_conn, "check?from[]=#{ctx.laptop}&to[a]=b&port[]=1", 422)
      read(ctx.ada_conn, "check?port=22", 422)
    end

    test "never says that a device may be reached for want of an answer", ctx do
      for answer <- [
            :no_answer,
            {200, %{}},
            {200, %{allowed: "true"}},
            {200, %{allowed: nil}},
            {404, %{error: "not_found"}},
            {422, %{error: "invalid"}},
            {500, %{error: "unavailable"}},
            {500, %{allowed: true, basis: "acl_policy"}},
            {:text, 200, "<html>true</html>"}
          ] do
        control("check", answer)
        page = read(ctx.ada_conn, ask(ctx), 503)
        assert page =~ "could not answer that right now", inspect(answer)
        refute page =~ "answer-title", inspect(answer)
      end
    end

    test "needs two devices to ask about", ctx do
      ControlStub.expect_silence()
      Repo.delete_all(from(a in DeviceAddress, where: a.node_id == ^ctx.server))
      page = read(ctx.ada_conn, "check")
      assert page =~ "There have to be two devices"
      refute page =~ "<form class=\"box-body"
    end
  end

  describe "the refused connections" do
    test "are told with the devices as they are listed here, and nothing to press", ctx do
      control(
        "refusals",
        {200,
         %{
           refusals: [
             refusal(ctx, %{}),
             refusal(ctx, %{
               source: "guest.partner",
               source_node_id: ctx.theirs,
               port: 22,
               count: 1,
               reason: "a word from later"
             })
           ]
         }}
      )

      page = read(ctx.bob_conn, "refusals")
      assert [%{actor: %{kind: "user", id: id}}] = ControlStub.full_calls()
      assert id == ctx.bob.id

      for said <- [
            "laptop.ada",
            "server.bob",
            "<code>5432</code>",
            "30 December 2026, 09:15 UTC",
            "3 times since 29 December 2026, 08:00 UTC",
            "no rule of the policy and no share",
            # One that is not of a person here is told as it was named.
            "guest.partner",
            "6net did not say why."
          ] do
        assert page =~ said, said
      end

      # A name of ours goes before the control API's word for the same device,
      # and whose the other is, is not ours to say here.
      for unsaid <- ["laptop-ada", "server-bob", "laptop.eve", ctx.theirs, "a word from later"] do
        refute page =~ unsaid, unsaid
      end

      [_all, main] = Regex.run(~r{<table.*?>(.*)</table>}s, page)
      refute main =~ "<form"
      refute main =~ "<button"
      refute main =~ "<a "
    end

    test "say which end is which, how often, and that a device was not told yet", ctx do
      row = refusal(ctx, %{count: 1, reason: "stale_filter"})
      control("refusals", {200, %{refusals: [row]}})
      page = read(ctx.bob_conn, "refusals")
      assert page =~ ~r{data-label="From"><div><strong>laptop\.ada</strong>}
      assert page =~ ~r{data-label="To"><div><strong>server\.bob</strong>}
      assert page =~ "the device had not been told of that yet"
      refute page =~ "times since"
    end

    test "are the newest hundred, and say so where there are more", ctx do
      row = fn n ->
        at = DateTime.add(~U[2026-12-30 09:00:00Z], n)
        refusal(ctx, %{port: 1000 + n, last_seen_at: DateTime.to_iso8601(at)})
      end

      ports = fn page ->
        for [_all, port] <- Regex.scan(~r{<code>(\d+)</code>}, page), do: String.to_integer(port)
      end

      # In no order, so that the order is this service's own.
      control("refusals", {200, %{refusals: Enum.shuffle(for n <- 1..101, do: row.(n))}})
      page = read(ctx.bob_conn, "refusals")
      assert ports.(page) == Enum.to_list(1101..1002//-1)
      assert page =~ "The newest 100 are shown. There are more."

      control("refusals", {200, %{refusals: for(n <- 1..100, do: row.(n))}})
      page = read(ctx.bob_conn, "refusals")
      assert length(ports.(page)) == 100
      refute page =~ "There are more"
    end

    test "may be none", ctx do
      assert read(ctx.bob_conn, "refusals") =~ "Nothing was refused lately."
    end

    test "leave out a row that cannot be read", ctx do
      rows = [
        refusal(ctx, %{port: "5432"}),
        refusal(ctx, %{last_seen_at: "yesterday"}),
        refusal(ctx, %{count: nil}),
        "a row",
        nil,
        refusal(ctx, %{port: 2222, source: nil, source_node_id: nil, reason: nil})
      ]

      control("refusals", {200, %{refusals: rows}})
      page = read(ctx.bob_conn, "refusals")
      assert length(String.split(page, ~s(data-label="Port"))) == 2
      assert page =~ "2222"
      assert page =~ "a device"
    end
  end

  describe "the activity" do
    test "reads well with a name and without one", ctx do
      gone = UUIDv7.generate()

      events = [
        # As the control API says it since it names what an event is about.
        event(%{
          subject: %{kind: "node_grant", id: gone, node_id: gone, name: "phone.ada"},
          type: "deactivated"
        }),
        event(%{
          subject: %{kind: "node_grant", id: gone, node_id: gone, name: "phone.ada"},
          type: "reactivated"
        }),
        event(%{
          ledger: "node_service_events",
          type: "approved",
          subject: %{kind: "node_service", id: gone, node_id: ctx.server, name: nil}
        }),
        # As it did before.
        event(%{type: "tags_set"}),
        event(%{
          ledger: "reach_grant_events",
          subject: %{kind: "reach_grant", id: gone, name: nil},
          actor: %{kind: "worker", display: "reach_expiry"},
          type: "expired"
        }),
        event(%{
          ledger: "node_events",
          type: "claimed",
          subject: %{kind: "node", id: ctx.laptop, name: nil}
        }),
        event(%{
          ledger: "network_policy_events",
          type: "policy_set",
          subject: %{kind: "organization", id: ctx.org.id, name: "Acme"}
        }),
        event(%{ledger: "a ledger from later", type: "changed", subject: nil})
      ]

      control("timeline", {200, %{events: events}})

      assert told(read(ctx.bob_conn, "activity")) == [
               "phone.ada lost its address here",
               "phone.ada was given its address here back",
               "A port of server.bob was shared",
               "The tags of a device were changed",
               "Access to a device ran out",
               "laptop.ada was added",
               "The access policy was saved",
               "Something else was changed"
             ]
    end

    defp told(page) do
      for [_all, said] <-
            Regex.scan(~r{<div class="row-main">\s*<span class="break">(.*?)</span>}, page),
          do: said
    end

    test "names a person who did it, and nobody of 6net's own", ctx do
      for {actor, by} <- [
            {%{kind: "user", display: "<b>ada"}, "&lt;b&gt;ada"},
            {%{kind: "user", display: nil}, "Somebody"},
            # The control API may have only the person's id to give.
            {%{kind: "user", display: ctx.ada.id}, "Somebody"},
            {%{kind: "user", display: String.upcase(ctx.ada.id)}, "Somebody"},
            {%{kind: "user", display: String.replace(ctx.ada.id, "-", "")}, "Somebody"},
            {%{kind: "user", display: "{#{ctx.ada.id}}"}, "Somebody"},
            {%{kind: "user", display: "urn:uuid:#{ctx.ada.id}"}, "Somebody"},
            {%{kind: "user", display: "user #{ctx.ada.id}"}, "Somebody"},
            {%{kind: "user", display: "#{ctx.ada.id} (Ada)"}, "Somebody"},
            {%{kind: "user", display: ""}, "Somebody"},
            {%{kind: "user", display: " \t\u00A0"}, "Somebody"},
            {%{kind: "user", display: "sixteen letters!"}, "sixteen letters!"},
            {%{kind: "user", display: "Ada 01a2c5f6-fe19"}, "Ada 01a2c5f6-fe19"},
            {%{kind: "admin", display: "Operator Olga"}, "6net"},
            {%{kind: "system", display: "link_sweep"}, "6net"},
            {%{kind: "tenant", display: "accounts-tenant"}, "6net"},
            {nil, "6net"}
          ] do
        control("timeline", {200, %{events: [event(%{actor: actor})]}})
        page = read(ctx.bob_conn, "activity")
        assert page =~ "09:15 UTC · #{by}<"
        for unsaid <- ~w(Olga link_sweep accounts-tenant), do: refute(page =~ unsaid)
        refute page =~ ctx.ada.id
      end
    end

    test "is told a page at a time, by the time of the last event sent", ctx do
      at = fn second -> "2026-12-30T09:00:#{second}.123456Z" end
      full = for second <- 59..10//-1, do: event(%{at: at.(second)})

      # One that cannot be read does not end the pages.
      control("timeline", {200, %{events: List.replace_at(full, 3, %{at: at.(56)})}})
      page = read(ctx.bob_conn, "activity")
      assert length(told(page)) == 49
      refute page =~ "Newest"
      older = "/orgs/acme/activity?" <> URI.encode_query(before: at.(10))
      assert page =~ ~s(href="#{older}")

      control("timeline", {200, %{events: Enum.take(full, 49)}})
      page = ctx.bob_conn |> get(older) |> html_response(200)
      assert page =~ "Newest"
      refute page =~ "Older"

      assert [first, second] =
               for(call <- ControlStub.full_calls(), do: URI.decode_query(call.query))

      assert first == %{"limit" => "50"}
      assert second == %{"limit" => "50", "before" => at.(10)}
    end

    test "goes on from the last event that has a time, where the last has none", ctx do
      at = fn second -> "2026-12-30T09:00:#{second}.123456Z" end
      full = for second <- 59..10//-1, do: event(%{at: at.(second)})

      for unread <- [
            nil,
            "a row",
            %{},
            event(%{at: "junk"}),
            event(%{at: "9999-12-31T00:00:00Z"})
          ] do
        events = full |> List.replace_at(49, unread) |> List.replace_at(48, unread)
        control("timeline", {200, %{events: events}})
        older = "/orgs/acme/activity?" <> URI.encode_query(before: at.(12))
        assert read(ctx.bob_conn, "activity") =~ ~s(href="#{older}"), inspect(unread)
      end

      control("timeline", {200, %{events: List.duplicate("a row", 50)}})
      refute read(ctx.bob_conn, "activity") =~ "Older"
    end

    test "is the first page for a time that no page of these gave", ctx do
      ahead = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.to_iso8601()

      junk =
        ["yesterday", "", "1999-12-31T23:59:59Z", "-0001-01-01T00:00:00Z", ahead] ++
          ["9999-12-31T23:59:59Z", "2026-12-30", "2026-12-30T09:00:00", <<0>>]

      for query <- ["before[]=1", "before[a]=1" | Enum.map(junk, &URI.encode_query(before: &1))] do
        page = read(ctx.bob_conn, "activity?" <> query)
        assert page =~ "Nothing has happened here yet.", query
        refute page =~ "There is nothing older.", query
        refute page =~ "Newest", query
        assert [%{query: "limit=50"}] = ControlStub.full_calls()
      end
    end

    test "sends on a time as it writes one itself", ctx do
      now = DateTime.utc_now()
      ahead = DateTime.add(now, 23, :hour)

      for {given, sent} <- [
            {"2026-12-30T16:00:00.5+07:00", "2026-12-30T09:00:00.5Z"},
            {DateTime.to_iso8601(now), DateTime.to_iso8601(now)},
            {DateTime.to_iso8601(ahead), DateTime.to_iso8601(ahead)},
            {"2000-01-01T00:00:00Z", "2000-01-01T00:00:00Z"}
          ] do
        page = read(ctx.bob_conn, "activity?" <> URI.encode_query(before: given))
        assert page =~ "There is nothing older."
        assert [%{query: query}] = ControlStub.full_calls()
        assert URI.decode_query(query) == %{"limit" => "50", "before" => sent}
      end
    end

    test "tells what the owners decided about devices, and who did", ctx do
      device = %{kind: "node", id: ctx.laptop, node_id: ctx.laptop, name: "laptop.ada"}
      network = %{kind: "organization", id: ctx.org.id, node_id: nil, name: "Acme"}

      events =
        for {type, subject} <- [
              {"let_in", device},
              {"taken_out", device},
              {"approval_on", network},
              {"approval_off", network},
              {"later", network}
            ],
            do: event(%{ledger: "place_decisions", type: type, subject: subject})

      control("timeline", {200, %{events: events}})
      page = read(ctx.bob_conn, "activity")

      assert told(page) == [
               "laptop.ada was let in",
               "laptop.ada was taken out",
               "Device approval was turned on",
               "Device approval was turned off",
               "Something was decided about devices"
             ]

      assert page =~ "09:15 UTC · bob<"
      refute page =~ "something else was changed"
    end

    test "has a sentence for whatever the control API may say" do
      for ledger <- ~w(enrollment_events node_events node_grant_events node_service_events
              reach_grant_events org_egress_events network_policy_events place_decisions later),
          type <- ["later"],
          device <- [nil, "laptop.ada"] do
        said = InspectionHTML.happened(%{what: {ledger, type}, device: device})
        assert String.first(said) =~ ~r/[A-Z]/ or String.starts_with?(said, "laptop.ada")
        refute said =~ "later"
      end
    end
  end

  describe "a page that was not answered" do
    test "says so on the organisation's page, and is not an empty list", ctx do
      for page <- ["refusals", "activity"],
          answer <- [
            :no_answer,
            {200, %{}},
            {200, %{refusals: nil, events: %{}}},
            {404, %{error: "not_found"}},
            {422, %{error: "person_required"}},
            {500, %{error: "unavailable"}},
            {500, %{refusals: [], events: []}},
            {:text, 200, "[]"}
          ] do
        ControlStub.answer_with(fn _call -> answer end)
        told = get(ctx.bob_conn, "/orgs/acme/" <> page)
        assert redirected_to(told) == "/orgs/acme"
        assert flash(told) =~ "could not answer that right now", inspect({page, answer})
      end
    end

    test "is asked for nothing before there is a network", ctx do
      ControlStub.expect_silence()
      ctx.org |> Ecto.Changeset.change(prefix: nil) |> Repo.update!()

      for page <- ["refusals", "activity"] do
        assert flash(get(ctx.bob_conn, "/orgs/acme/" <> page)) =~ "not ready yet"
      end

      assert Inspection.check(ctx.bob, "acme", %{}) == {:error, :org_not_ready}
      refute ctx.bob_conn |> get("/orgs/acme") |> html_response(200) =~ "/orgs/acme/check"
    end
  end
end
