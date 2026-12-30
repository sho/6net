defmodule SixnetAccountsWeb.InspectionWebTest do
  @moduledoc """
  The pages that say how a network is doing: who is shown which, and what of
  the control API's answers is on them.
  """

  use SixnetAccountsWeb.ConnCase, async: false

  alias SixnetAccounts.Accounts.Account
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

    test "says whether, and why, and keeps what was asked", ctx do
      for {answer, said} <- [
            {%{allowed: true, basis: "acl_policy"}, "The access policy allows it."},
            {%{allowed: true, basis: "same_owner"}, "the same person&#39;s"},
            {%{allowed: true, basis: "explicit"}, "was opened for this device"},
            {%{allowed: true, basis: "a word from later"}, "port 5432."}
          ] do
        control("check", {200, answer})
        page = read(ctx.ada_conn, ask(ctx))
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
        page = read(ctx.ada_conn, ask(ctx))
        assert page =~ "Not allowed"
        refute page =~ "did not say why"
        refute page =~ reason
      end

      control("check", {200, %{allowed: false, reason: "a word from later"}})
      page = read(ctx.ada_conn, ask(ctx, %{"proto" => "udp"}))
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

    test "gives each reason its own sentence", ctx do
      for {reason, said} <- [
            {"no_grant", "no rule of the policy and no share"},
            {"port_not_declared", "but not on this port"},
            {"grant_expired", "It was allowed, and that has ended"},
            {"claim_expired", "The sign-in of one of the two has expired"},
            {"not_in_network", "has no address here any more"},
            {"network_closed", "network is closed"}
          ] do
        control("check", {200, %{allowed: false, reason: reason}})
        assert read(ctx.ada_conn, ask(ctx)) =~ said, reason
      end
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
            {%{kind: "admin", display: "Operator Olga"}, "6net"},
            {%{kind: "system", display: "link_sweep"}, "6net"},
            {%{kind: "tenant", display: "accounts-tenant"}, "6net"},
            {nil, "6net"}
          ] do
        control("timeline", {200, %{events: [event(%{actor: actor})]}})
        page = read(ctx.bob_conn, "activity")
        assert page =~ "09:15 UTC · #{by}<"
        for unsaid <- ~w(Olga link_sweep accounts-tenant), do: refute(page =~ unsaid)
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

    test "is the first page for a time that is none", ctx do
      for before <- ["before=yesterday", "before=", "before[]=1"] do
        read(ctx.bob_conn, "activity?" <> before)
      end

      assert Enum.map(ControlStub.full_calls(), & &1.query) == List.duplicate("limit=50", 3)
    end

    test "has a sentence for whatever the control API may say" do
      for ledger <- ~w(enrollment_events node_events node_grant_events node_service_events
              reach_grant_events org_egress_events network_policy_events later),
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
