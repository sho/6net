defmodule SixnetWeb.Api.TextTest do
  @moduledoc """
  Text with a NUL byte in it, which the database does not hold: 422 `invalid`
  wherever it would be stored or looked for, with the key left free. Where it
  gets no further than being read, the call is answered as for any other text.
  """

  use SixnetWeb.ConnCase, async: true

  import SixnetWeb.ApiHelpers

  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias SixnetWeb.Api.Reply

  @nul "a\0b"

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    person = member!(credential, network)
    node = machine_node!(credential, network)
    %{credential: credential, network: network, person: person, node: node}
  end

  defp ask(ctx, verb, path, status, body \\ %{}, headers \\ %{}) do
    headers = Map.merge(acting(ctx.person), headers)
    call!(ctx.credential, verb, path, status, body, headers)
  end

  defp refused(ctx, verb, path, body \\ %{}, headers \\ %{}),
    do: assert(ask(ctx, verb, path, 422, body, headers) == %{"error" => "invalid"})

  defp rows, do: for(table <- [Subject, Network, Enrollment], do: Repo.all(table))

  test "is refused as the name of a network, a person or a subject", ctx do
    new = UUIDv7.generate()
    subject = "/networks/#{ctx.network}/subjects/#{new}"
    slug = Repo.get!(Network, ctx.network).slug
    before = rows()

    refused(ctx, :put, "/networks/#{ctx.network}", %{name: @nul, slug: slug})
    refused(ctx, :put, "/networks/#{new}", %{name: @nul, slug: "a-new-one"})

    for id <- [ctx.person, new] do
      refused(ctx, :put, "/people/#{id}", %{label: @nul})
      refused(ctx, :put, "/people/#{id}", %{label: "Ada", handle: @nul})
    end

    refused(ctx, :put, subject, %{kind: "machine", label: @nul})

    refused(ctx, :put, subject, %{
      kind: "computer",
      label: "sites",
      runner: @nul,
      purpose: "site_runtime"
    })

    assert rows() == before
  end

  test "is refused as what is looked for", ctx do
    network = "/networks/#{ctx.network}"
    refused(ctx, :post, network <> "/links", %{consumer_slug: @nul})

    for query <- [
          %{from: @nul, to: ctx.node, port: 80},
          %{from: ctx.node, to: @nul, port: 80}
        ],
        do: refused(ctx, :get, network <> "/check?" <> URI.encode_query(query))

    for query <- [%{machine: @nul}, %{machine: ctx.node, peer: @nul}],
        do: refused(ctx, :get, network <> "/traffic?" <> URI.encode_query(query))
  end

  test "is refused as the key of a computer's node", ctx do
    site = site_computer!(ctx.credential, ctx.network)
    before = rows()

    refused(ctx, :post, "/networks/#{ctx.network}/computers/#{site.computer}/enrollments", %{
      machine_id: site.machine,
      node_key: @nul
    })

    assert rows() == before
  end

  # The one key serves both, so each leaves it free.
  test "leaves the key free, kept in the call's transaction or claimed before it", ctx do
    site = site_computer!(ctx.credential, ctx.network)
    person = "/people/#{ctx.person}"
    join = "/networks/#{ctx.network}/computers/#{site.computer}/enrollments"
    key = %{"idempotency-key" => "one"}

    refused(ctx, :put, person, %{label: @nul}, key)
    refute Repo.get_by(Key, key: "one")
    refused(ctx, :post, join, %{machine_id: site.machine, node_key: @nul}, key)
    refute Repo.get_by(Key, key: "one")

    ask(ctx, :put, person, 200, %{label: "Ada"}, key)
    assert %Key{response_status: 200} = Repo.get_by(Key, key: "one")
  end

  # No text of a caller's comes as far as a policy's save, the one call that
  # records its answer, so this is an action of the test's.
  test "takes back what its transaction wrote, whatever its key's mode", ctx do
    {:ok, tenant} = Sixnet.Tenants.authenticate(ctx.credential)

    for opts <- [[], [claimed: [:change]], [recorded: [:change]]] do
      changing = fn text ->
        build_conn(:put, "/")
        |> put_private(:phoenix_action, :change)
        |> assign(:tenant, tenant)
        |> assign(:actor, Sixnet.Actor.new("tenant", role: :manage))
        |> put_req_header("idempotency-key", "one")
        |> Map.put(:body_params, %{})
        |> Reply.run(opts, fn conn ->
          {:ok, _written} =
            Repo.transact(fn ->
              {:ok, _tenant, _credential} = Sixnet.Tenants.create("written")
              :ok = Reply.record(conn, {200, %{}})
              {:ok, Repo.query!("SELECT $1::text", [text])}
            end)

          {200, %{}}
        end)
      end

      conn = changing.(@nul)
      assert {conn.status, conn.resp_body} == {422, ~s({"error":"invalid"})}
      refute Repo.get_by(Sixnet.Tenants.Tenant, name: "written")
      refute Repo.get_by(Key, key: "one")

      # The same call, which the key does not know.
      conn = changing.("text")
      assert {conn.status, get_resp_header(conn, "idempotency-replayed")} == {200, []}
      Repo.delete!(Repo.get_by!(Sixnet.Tenants.Tenant, name: "written"))
      Repo.delete!(Repo.get_by!(Key, key: "one"))
    end
  end

  # Of one code point each, and of several.
  test "is not made of what names an actor by keeping the first of it", ctx do
    path = "/networks/#{ctx.network}"
    characters = ["é", "👩\u200D👩\u200D👧", "🇹🇭", "e\u0301"]

    for {name, kept} <- [{"kind", 255}, {"id", 255}, {"display", :all}],
        {character, n} <- Enum.with_index(characters) do
      sent = String.duplicate(character, 200)
      key = "#{name}-#{n}"
      headers = %{"x-sixnet-actor-#{name}" => sent <> character}

      ask(ctx, :get, path, 200, %{}, headers)
      service = "#{path}/nodes/#{ctx.node}/services/#{7000 + n}"
      headers = Map.put(headers, "idempotency-key", key)
      %{"id" => id} = ask(ctx, :put, service, 200, %{kind: "api"}, headers)
      assert %Key{response_status: 200} = Repo.get_by(Key, key: key)

      declared = Repo.get_by!(NodeServiceEvent, node_service_id: id, kind: "declared")
      points = String.codepoints(sent)
      kept = if kept == :all, do: sent, else: points |> Enum.take(kept) |> Enum.join()
      assert declared.actor_principal[name] == kept
      if name == "kind", do: assert(declared.actor_kind == kept)
      if name == "id", do: assert(declared.actor_subject_id == kept)
      assert String.valid?(kept) and String.starts_with?(sent, kept)

      ask(ctx, :delete, "#{path}/services/#{id}", 200)
    end
  end

  test "is answered for its own sake where the database never sees it", ctx do
    nul = URI.encode(@nul, &URI.char_unreserved?/1)
    network = "/networks/#{ctx.network}"

    ask(ctx, :get, "/networks/#{nul}", 404)
    ask(ctx, :get, "#{network}/nodes/#{nul}", 404)
    ask(ctx, :get, "/nodes/#{nul}", 404)
    hosts = %{hosts: [@nul]}

    assert %{"error" => "invalid_host"} =
             ask(ctx, :put, network <> "/exit/allowed-hosts", 422, hosts)

    tags = %{tags: ["tag:" <> @nul]}

    assert %{"error" => "invalid_tag"} =
             ask(ctx, :put, "#{network}/nodes/#{ctx.node}/tags", 422, tags)

    assert %{"services" => []} = ask(ctx, :get, "#{network}/services?kind=#{nul}", 200)
  end

  # A document is read before anything is looked for, and what is kept of it is
  # marked. So it is refused as a policy is, or saved.
  test "in a policy is refused with the key free, or saved with its answer", ctx do
    path = "/networks/#{ctx.network}/policy"
    accept = %{action: "accept", src: ["*"], dst: ["*:*"]}
    test = %{src: "ada@acme.test", deny: ["bob@acme.test:80"]}

    refused = [
      %{groups: %{"group:#{@nul}" => []}},
      %{hosts: %{"h" => @nul}},
      %{acls: [%{accept | dst: ["link:#{@nul}/*:*"]}]},
      %{exports: [%{to: @nul, dst: ["tag:web"], ip: ["*"]}]},
      %{tests: [%{test | src: "link:#{@nul}"}]}
    ]

    saved = [
      %{groups: %{"group:a" => [@nul <> "@acme.test"]}},
      %{tagOwners: %{"tag:web" => [@nul <> "@acme.test"]}},
      %{acls: [%{accept | src: [@nul <> "@acme.test"]}]},
      %{tests: [%{test | src: @nul <> "@acme.test"}]},
      %{tests: [%{test | deny: [@nul <> "@acme.test:80"]}]}
    ]

    save = fn document, status, key ->
      body = %{policy: Jason.encode!(document)}
      ask(ctx, :put, path, status, body, %{"idempotency-key" => key})
    end

    for document <- refused do
      assert %{"error" => "invalid_policy"} = save.(document, 422, "refused")
      refute Repo.get_by(Key, key: "refused")
      assert %{"revision" => 0} = ask(ctx, :get, path, 200)
    end

    for {document, n} <- Enum.with_index(saved, 1) do
      assert %{"revision" => ^n} = answer = save.(document, 200, "saved-#{n}")
      assert save.(document, 200, "saved-#{n}") == answer
    end
  end

  test "is marked in a reason, and left out of a new device's name", ctx do
    network = "/networks/#{ctx.network}"
    ask(ctx, :delete, "#{network}/nodes/#{ctx.node}", 200, %{reason: @nul})
    %NodeGrant{id: id} = Repo.get_by!(NodeGrant, node_id: ctx.node, organization_id: ctx.network)
    ended = Repo.get_by!(NodeGrantEvent, node_grant_id: id, kind: "deactivated")
    assert ended.payload["reason"] =~ "a\uFFFDb"

    join = "#{network}/members/#{ctx.person}/enrollments"
    %{"enrollment" => material} = ask(ctx, :post, join, 201, %{label: @nul})
    %{id: laptop} = register!(material)
    assert %{"name" => "ab." <> _person} = ask(ctx, :get, "/nodes/#{laptop}", 200)
  end

  test "nothing else the database says is taken for it" do
    conn = build_conn() |> Plug.Conn.assign(:actor, Sixnet.Actor.new("tenant", role: :manage))

    unknown = fn _conn -> Repo.query!("SELECT * FROM no_such_table") end
    assert_raise Postgrex.Error, ~r/undefined_table/, fn -> Reply.run(conn, [], unknown) end

    # Of the same class as text it does not hold.
    unread = fn _conn -> Repo.query!("SELECT 'x'::integer") end

    assert_raise Postgrex.Error, ~r/invalid_text_representation/, fn ->
      Reply.run(conn, [], unread)
    end

    # An error with no code of the database's.
    bare = fn _conn -> raise %Postgrex.Error{message: "no"} end
    assert_raise Postgrex.Error, "no", fn -> Reply.run(conn, [], bare) end
  end
end
