defmodule SixnetWeb.Api.NodeCallsTest do
  use SixnetWeb.ConnCase, async: false

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Node
  alias Sixnet.Repo
  alias Sixnet.Tenants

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

  describe "nodes" do
    setup ctx do
      Req.Test.stub(Sixnet.Overlay.Head.Client, fn
        %{request_path: "/api/v1/preauthkey"} = conn ->
          ordinal = System.unique_integer([:positive, :monotonic])

          Req.Test.json(conn, %{
            "preAuthKey" => %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
          })

        conn ->
          Plug.Conn.send_resp(conn, 200, "{}")
      end)

      gateway = gateway_fixture(platform_scope(overlay_scope_fixture()))
      network = network!(ctx.conn, ctx.credential)
      machine = UUIDv7.generate()

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{network}/subjects/#{machine}", %{
               kind: "machine",
               label: "box"
             })
             |> json_response(200)

      %{network: network, machine: machine, gateway: gateway}
    end

    test "a machine's first enrolment places the gateway and answers the join material", ctx do
      path = "/networks/#{ctx.network}/subjects/#{ctx.machine}/enrollments"
      assert Sixnet.Overlay.gateway_endpoint(ctx.network) == {:error, :no_gateway}

      body = ctx.conn |> call(ctx.credential, :post, path) |> json_response(201)

      assert %{"enrollment" => material, "replaced" => []} = body
      assert {:ok, %{address: address, port: port}} = Sixnet.Overlay.gateway_endpoint(ctx.network)

      assert %{
               "enrollment_id" => _,
               "preauth_key" => key,
               "nonce" => nonce,
               "head_url" => _,
               "expires_at" => _,
               "gateway_addr" => ^address,
               "gateway_port" => ^port,
               "gateway_ca" => "-----BEGIN CERTIFICATE-----" <> _
             } = material

      assert is_binary(key) and is_binary(nonce)
    end

    test "a machine with a live node is refused unless it is to be replaced", ctx do
      scope = Sixnet.Actor.system(:test, network_id: ctx.network)
      {node, _grant} = granted_node_fixture(scope, %{machine_id: ctx.machine})
      path = "/networks/#{ctx.network}/subjects/#{ctx.machine}/enrollments"

      refused = ctx.conn |> call(ctx.credential, :post, path) |> json_response(409)
      assert refused == %{"error" => "machine_has_live_node", "node_ids" => [node.id]}

      body = ctx.conn |> call(ctx.credential, :post, path, %{replace: true}) |> json_response(201)
      assert %{"replaced" => [], "replaces" => replaces} = body
      assert replaces == [node.id]
      # Not by the call: `SixnetWeb.Api.ReplaceNodeTest` has when.
      assert Repo.get!(Node, node.id).status == :active
    end

    test "a member's device is enrolled, and a person who is not a member is not", ctx do
      person = UUIDv7.generate()

      assert ctx.conn
             |> call(ctx.credential, :put, "/people/#{person}", %{})
             |> json_response(200)

      path = "/networks/#{ctx.network}/members/#{person}/enrollments"

      assert ctx.conn
             |> call(ctx.credential, :post, path, %{label: "laptop"})
             |> json_response(404)

      assert ctx.conn
             |> call(ctx.credential, :put, "/networks/#{ctx.network}/members/#{person}")
             |> json_response(200)

      assert ctx.conn |> call(ctx.credential, :post, path, %{}) |> json_response(422)

      body =
        ctx.conn |> call(ctx.credential, :post, path, %{label: "laptop"}) |> json_response(201)

      assert %{"enrollment" => %{"preauth_key" => _}} = body
    end

    test "the nodes of a network are listed, and one is revoked once", ctx do
      scope = Sixnet.Actor.system(:test, network_id: ctx.network)
      {node, _grant} = granted_node_fixture(scope, %{machine_id: ctx.machine})

      listed =
        ctx.conn
        |> call(ctx.credential, :get, "/networks/#{ctx.network}/nodes")
        |> json_response(200)

      assert [%{"node_id" => id, "owner" => %{"kind" => "machine", "id" => machine}}] =
               listed["nodes"]

      assert id == node.id and machine == ctx.machine

      path = "/networks/#{ctx.network}/nodes/#{node.id}"

      assert %{"status" => "revoked"} =
               ctx.conn |> call(ctx.credential, :delete, path) |> json_response(200)

      assert %{"status" => "revoked"} =
               ctx.conn |> call(ctx.credential, :delete, path) |> json_response(200)

      assert ctx.conn
             |> call(ctx.credential, :get, "/networks/#{ctx.network}/nodes")
             |> json_response(200) ==
               %{"nodes" => []}
    end

    test "the platform's gateway is in the network, but no tenant can revoke it", ctx do
      assert ctx.conn
             |> call(
               ctx.credential,
               :post,
               "/networks/#{ctx.network}/subjects/#{ctx.machine}/enrollments"
             )
             |> json_response(201)

      gateway = ctx.gateway.node.id

      assert %{"nodes" => [%{"node_id" => ^gateway}]} =
               ctx.conn
               |> call(ctx.credential, :get, "/networks/#{ctx.network}/nodes")
               |> json_response(200)

      assert ctx.conn
             |> call(ctx.credential, :delete, "/networks/#{ctx.network}/nodes/#{gateway}")
             |> json_response(404)

      assert Repo.get!(Node, gateway).status == :active
    end

    test "another tenant can do none of it", ctx do
      scope = Sixnet.Actor.system(:test, network_id: ctx.network)
      {node, _grant} = granted_node_fixture(scope, %{machine_id: ctx.machine})
      other_network = network!(ctx.conn, ctx.other_credential)
      base = "/networks/#{ctx.network}"

      for {method, path} <- [
            {:post, "#{base}/subjects/#{ctx.machine}/enrollments"},
            {:get, "#{base}/nodes"},
            {:delete, "#{base}/nodes/#{node.id}"},
            {:delete, "/networks/#{other_network}/nodes/#{node.id}"},
            {:post, "/networks/#{other_network}/subjects/#{ctx.machine}/enrollments"}
          ] do
        assert ctx.conn |> call(ctx.other_credential, method, path) |> json_response(404)
      end

      assert Repo.get!(Node, node.id).status != :revoked
    end
  end
end
