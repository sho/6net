defmodule SixnetWeb.Api.TextTest do
  @moduledoc """
  Text with a NUL byte in it, which the database does not hold: 422 `invalid`
  wherever it would be stored or looked for, with nothing changed. Where it
  gets no further than being read, the call is answered as for any other text.
  """

  use SixnetWeb.ConnCase, async: true

  import SixnetWeb.ApiHelpers

  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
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

  test "is refused in what is recorded of the actor, and leaves the key free", ctx do
    place = "/networks/#{ctx.network}/nodes/#{ctx.node}"
    join = "/networks/#{ctx.network}/members/#{ctx.person}/enrollments"
    before = {rows(), Repo.aggregate(NodeGrantEvent, :count)}

    for header <- ~w(kind id display),
        # One whose key is kept in its own transaction, and one that claims it.
        {verb, path, body} <- [
          {:put, place <> "/services/7000", %{kind: "api"}},
          {:post, join, %{label: "laptop"}},
          {:delete, place, %{}}
        ] do
      headers = %{"x-sixnet-actor-#{header}" => @nul, "idempotency-key" => "one"}
      refused(ctx, verb, path, body, headers)
      refute Repo.get_by(Key, key: "one")
    end

    assert {rows(), Repo.aggregate(NodeGrantEvent, :count)} == before
    ask(ctx, :delete, place, 200, %{}, %{"idempotency-key" => "one"})
    assert Repo.get_by(Key, key: "one")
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
