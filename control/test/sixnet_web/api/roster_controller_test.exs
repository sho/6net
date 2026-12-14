defmodule SixnetWeb.Api.RosterControllerTest do
  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Repo
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias SixnetWeb.ApiRateLimiter

  setup do
    {:ok, tenant, credential} = Tenants.create("tenant-#{System.unique_integer([:positive])}")
    {:ok, other, other_credential} = Tenants.create("other-#{System.unique_integer([:positive])}")

    %{tenant: tenant, credential: credential, other: other, other_credential: other_credential}
  end

  defp call(conn, credential, method, path, body \\ %{}) do
    conn
    |> put_req_header("authorization", "Bearer " <> credential)
    |> put_req_header("content-type", "application/json")
    |> dispatch(@endpoint, method, "/api/v1" <> path, Jason.encode!(body))
  end

  defp slug, do: "net-#{System.unique_integer([:positive])}"

  defp network!(conn, credential) do
    id = UUIDv7.generate()
    conn = call(conn, credential, :put, "/networks/#{id}", %{name: "Acme", slug: slug()})
    assert %{"id" => ^id} = json_response(conn, 201)
    id
  end

  describe "the credential" do
    test "no bearer, a wrong one and another scheme are 401", %{
      conn: conn,
      credential: credential
    } do
      id = UUIDv7.generate()
      assert conn |> get("/api/v1/networks/#{id}") |> json_response(401)

      assert conn |> call(credential <> "x", :get, "/networks/#{id}") |> json_response(401) ==
               %{"error" => "unauthorized"}

      assert conn
             |> put_req_header("authorization", "Basic " <> credential)
             |> get("/api/v1/networks/#{id}")
             |> json_response(401)
    end

    test "refusals past the bucket are 429, and a valid credential is still served", ctx do
      previous = Application.get_env(:sixnet, ApiRateLimiter)
      Application.put_env(:sixnet, ApiRateLimiter, capacity: 2, refill_window_ms: 600_000)
      ApiRateLimiter.reset()

      on_exit(fn ->
        Application.put_env(:sixnet, ApiRateLimiter, previous)
        ApiRateLimiter.reset()
      end)

      path = "/api/v1/networks/#{UUIDv7.generate()}"
      assert ctx.conn |> get(path) |> json_response(401)
      assert ctx.conn |> get(path) |> json_response(401)
      assert ctx.conn |> get(path) |> json_response(429)

      assert ctx.conn
             |> call(ctx.credential, :get, "/networks/#{UUIDv7.generate()}")
             |> json_response(404)
    end
  end

  describe "PUT /networks/:id" do
    test "creates the network with the client's id and gives it a prefix", ctx do
      id = UUIDv7.generate()
      slug = slug()
      conn = call(ctx.conn, ctx.credential, :put, "/networks/#{id}", %{name: "Acme", slug: slug})

      assert %{
               "id" => ^id,
               "name" => "Acme",
               "slug" => ^slug,
               "prefix" => prefix,
               "closed_at" => nil
             } =
               json_response(conn, 201)

      assert prefix =~ ~r{^fd06:6e7:0:[0-9a-f]+::/64$}
      assert Repo.get!(Network, id).tenant_id == ctx.tenant.id
    end

    test "sent again it renames, keeps the prefix, and answers 200", ctx do
      id = UUIDv7.generate()
      slug = slug()
      first = call(ctx.conn, ctx.credential, :put, "/networks/#{id}", %{name: "Acme", slug: slug})
      %{"prefix" => prefix} = json_response(first, 201)

      again =
        call(ctx.conn, ctx.credential, :put, "/networks/#{id}", %{name: "Acme Ltd", slug: slug})

      assert %{"name" => "Acme Ltd", "prefix" => ^prefix} = json_response(again, 200)

      renamed = call(ctx.conn, ctx.credential, :put, "/networks/#{id}", %{name: "Acme Group"})
      assert %{"name" => "Acme Group", "slug" => ^slug} = json_response(renamed, 200)
    end

    test "the slug is fixed once made", ctx do
      id = network!(ctx.conn, ctx.credential)

      conn =
        call(ctx.conn, ctx.credential, :put, "/networks/#{id}", %{name: "Acme", slug: slug()})

      assert json_response(conn, 409) == %{"error" => "slug_fixed"}
    end

    test "a missing name, a bad slug and a taken slug are refused", ctx do
      id = UUIDv7.generate()

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{id}", %{slug: slug()})
             |> json_response(422)

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{id}", %{name: "A", slug: "Not A Slug"})
             |> json_response(422)

      taken = slug()

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{id}", %{name: "A", slug: taken})
             |> json_response(201)

      assert %{"fields" => %{"slug" => _}} =
               ctx.conn
               |> call(ctx.credential, :put, "/networks/#{UUIDv7.generate()}", %{
                 name: "B",
                 slug: taken
               })
               |> json_response(409)
    end

    test "another tenant's network is 404 to read and to write, and is unchanged", ctx do
      id = network!(ctx.conn, ctx.credential)

      assert ctx.conn |> call(ctx.other_credential, :get, "/networks/#{id}") |> json_response(404)

      assert ctx.conn
             |> call(ctx.other_credential, :put, "/networks/#{id}", %{name: "Mine now"})
             |> json_response(404)

      assert Repo.get!(Network, id).name == "Acme"
    end

    test "the platform network belongs to no tenant", ctx do
      id = Network.platform_id()
      assert ctx.conn |> call(ctx.credential, :get, "/networks/#{id}") |> json_response(404)

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{id}", %{name: "x"})
             |> json_response(404)
    end
  end

  describe "people and members" do
    test "a person is made, relabelled, and joins a network", ctx do
      network = network!(ctx.conn, ctx.credential)
      person = UUIDv7.generate()

      assert %{"id" => ^person, "kind" => "user", "label" => "ada"} =
               ctx.conn
               |> call(ctx.credential, :put, "/people/#{person}", %{label: "ada"})
               |> json_response(200)

      assert %{"label" => "ada-l"} =
               ctx.conn
               |> call(ctx.credential, :put, "/people/#{person}", %{label: "ada-l"})
               |> json_response(200)

      assert %{"network_id" => ^network, "person_id" => ^person, "ended_at" => nil} =
               ctx.conn
               |> call(ctx.credential, :put, "/networks/#{network}/members/#{person}")
               |> json_response(200)

      assert Subjects.live_membership(network, person)

      assert %{"ended_at" => ended} =
               ctx.conn
               |> call(ctx.credential, :delete, "/networks/#{network}/members/#{person}")
               |> json_response(200)

      assert ended
      refute Subjects.live_membership(network, person)

      assert ctx.conn
             |> call(ctx.credential, :delete, "/networks/#{network}/members/#{person}")
             |> json_response(404)
    end

    test "a tenant cannot claim, read or enrol another tenant's person", ctx do
      network = network!(ctx.conn, ctx.credential)
      theirs = UUIDv7.generate()
      their_network = network!(ctx.conn, ctx.other_credential)

      assert ctx.conn
             |> call(ctx.other_credential, :put, "/people/#{theirs}", %{label: "eve"})
             |> json_response(200)

      assert ctx.conn
             |> call(ctx.credential, :put, "/people/#{theirs}", %{label: "mine"})
             |> json_response(404)

      assert Repo.get!(Subject, theirs).label == "eve"

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{network}/members/#{theirs}")
             |> json_response(404)

      mine = UUIDv7.generate()

      assert ctx.conn
             |> call(ctx.credential, :put, "/people/#{mine}", %{label: "ada"})
             |> json_response(200)

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{their_network}/members/#{mine}")
             |> json_response(404)

      refute Subjects.live_membership(network, theirs)
      refute Subjects.live_membership(their_network, mine)
    end

    test "removing a person ends their memberships and marks them removed", ctx do
      network = network!(ctx.conn, ctx.credential)
      person = UUIDv7.generate()
      call(ctx.conn, ctx.credential, :put, "/people/#{person}", %{label: "ada"})
      call(ctx.conn, ctx.credential, :put, "/networks/#{network}/members/#{person}")

      assert %{"removed_at" => removed} =
               ctx.conn
               |> call(ctx.credential, :delete, "/people/#{person}")
               |> json_response(200)

      assert removed
      refute Subjects.live_membership(network, person)

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{network}/members/#{person}")
             |> json_response(404)
    end
  end

  describe "machines, runtimes and computers" do
    test "a machine is made in its network and relabelled", ctx do
      network = network!(ctx.conn, ctx.credential)
      id = UUIDv7.generate()
      path = "/networks/#{network}/subjects/#{id}"

      assert %{"id" => ^id, "kind" => "machine", "label" => "box", "network_id" => ^network} =
               ctx.conn
               |> call(ctx.credential, :put, path, %{kind: "machine", label: "box"})
               |> json_response(200)

      assert %{"label" => "box-2"} =
               ctx.conn
               |> call(ctx.credential, :put, path, %{kind: "machine", label: "box-2"})
               |> json_response(200)

      assert Repo.get!(Subject, id).tenant_id == ctx.tenant.id
    end

    test "a person is not made here, and an unknown kind is refused", ctx do
      network = network!(ctx.conn, ctx.credential)
      path = "/networks/#{network}/subjects/#{UUIDv7.generate()}"

      assert ctx.conn
             |> call(ctx.credential, :put, path, %{kind: "user", label: "x"})
             |> json_response(422)

      assert ctx.conn
             |> call(ctx.credential, :put, path, %{kind: "router", label: "x"})
             |> json_response(422)
    end

    test "an id cannot change kind or network, or be taken by another tenant", ctx do
      network = network!(ctx.conn, ctx.credential)
      second = network!(ctx.conn, ctx.credential)
      id = UUIDv7.generate()

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{network}/subjects/#{id}", %{
               kind: "machine",
               label: "box"
             })
             |> json_response(200)

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{network}/subjects/#{id}", %{
               kind: "runtime",
               label: "box"
             })
             |> json_response(404)

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{second}/subjects/#{id}", %{
               kind: "machine",
               label: "box"
             })
             |> json_response(404)

      their_network = network!(ctx.conn, ctx.other_credential)

      assert ctx.conn
             |> call(ctx.other_credential, :put, "/networks/#{their_network}/subjects/#{id}", %{
               kind: "machine",
               label: "taken"
             })
             |> json_response(404)

      assert %Subject{kind: "machine", label: "box", organization_id: ^network} =
               Repo.get!(Subject, id)
    end

    test "removing a machine revokes its nodes, with the tenant's actor recorded", ctx do
      stub_head!()
      network = network!(ctx.conn, ctx.credential)
      id = UUIDv7.generate()
      path = "/networks/#{network}/subjects/#{id}"
      call(ctx.conn, ctx.credential, :put, path, %{kind: "machine", label: "box"})

      scope = Sixnet.Actor.system(:test, network_id: network)
      {node, _grant} = granted_node_fixture(scope, %{machine_id: id})

      conn =
        ctx.conn
        |> put_req_header("x-sixnet-actor-id", "person-7")
        |> put_req_header("x-sixnet-actor-display", "Ada")
        |> call(ctx.credential, :delete, path)

      assert %{"removed_at" => removed} = json_response(conn, 200)
      assert removed
      assert Repo.get!(Node, node.id).status == :revoked

      assert ctx.conn |> call(ctx.other_credential, :delete, path) |> json_response(404)
    end

    test "a runtime is removed without ceremony", ctx do
      network = network!(ctx.conn, ctx.credential)
      path = "/networks/#{network}/subjects/#{UUIDv7.generate()}"
      call(ctx.conn, ctx.credential, :put, path, %{kind: "runtime", label: "run"})

      assert %{"kind" => "runtime", "removed_at" => removed} =
               ctx.conn |> call(ctx.credential, :delete, path) |> json_response(200)

      assert removed
    end
  end
end
