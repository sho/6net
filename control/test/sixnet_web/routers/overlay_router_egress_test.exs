defmodule SixnetWeb.OverlayRouterEgressTest do
  @moduledoc """
  The two egress routes (S5) end to end through the pipeline the listener
  actually serves. The relay authenticates like any other credentialled node —
  `SixnetWeb.Plugs.OverlayIngress` attributes the peer address and
  `SixnetWeb.Plugs.OverlayNodeAuth` checks the bearer — so these tests carry
  a real address and credential rather than assigning `:overlay_node` by hand.

  What is asserted here is the surface's own job: which status each answer is
  worth (an admit and a refusal are both a 200 that carries the decision; a
  close is a 204, or a 404 for a fact this relay never wrote), that a body
  missing a required field is a 422 rather than a crash, and that the routes sit
  behind the same auth as the rest of the router.
  """

  use Sixnet.DataCase, async: true

  import Plug.Conn
  import Plug.Test
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.NodeGrant
  alias SixnetWeb.OverlayRouter

  @opts OverlayRouter.init([])

  setup do
    ctx = egress_path_fixture(allowed_hosts: ["*.github.com"])

    {credential, hash} = Credentials.mint()
    {:ok, _node} = Overlay.issue_node_credential(ctx.scope, ctx.relay_node, hash)

    relay_grant = Repo.get_by!(NodeGrant, node_id: ctx.relay_node.id, status: :active)

    Map.merge(ctx, %{
      relay_credential: credential,
      relay_address: grant_address_string(relay_grant)
    })
  end

  defp request(ctx, path, body) do
    :post
    |> conn(path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-overlay-peer", ctx.relay_address)
    |> put_req_header("x-node-capver", "1")
    |> put_req_header("authorization", "Bearer " <> ctx.relay_credential)
    |> OverlayRouter.call(@opts)
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)

  describe "POST /overlay/egress/admit" do
    test "an allowlisted host is a 200 carrying the decision and a fact id", ctx do
      conn =
        request(ctx, "/overlay/egress/admit", %{
          source_address: ctx.case_address,
          host: "api.github.com",
          port: 443
        })

      assert conn.status == 200
      assert %{"decision" => "admit", "fact_id" => fact_id} = body(conn)
      assert is_binary(fact_id)
    end

    test "a refusal is a 200 that names its reason, not an error status", ctx do
      conn =
        request(ctx, "/overlay/egress/admit", %{
          source_address: ctx.case_address,
          host: "example.com",
          port: 443
        })

      assert conn.status == 200
      assert %{"decision" => "refuse", "reason" => "not_allowlisted"} = body(conn)
    end

    test "a body missing a required field is a 422, not a 500", ctx do
      conn = request(ctx, "/overlay/egress/admit", %{host: "api.github.com", port: 443})

      assert conn.status == 422
      assert body(conn)["error"] == "invalid_request"
    end

    # A value that is the right JSON type but outside its column's domain must
    # be refused at the surface with a 422, never reach the insert and 500.
    test "a port beyond the port range is a 422, not a 500", ctx do
      conn =
        request(ctx, "/overlay/egress/admit", %{
          source_address: ctx.case_address,
          host: "api.github.com",
          port: 9_999_999_999
        })

      assert conn.status == 422
      assert body(conn)["error"] == "invalid_request"
    end

    test "port 0 is a 422, not a 500", ctx do
      conn =
        request(ctx, "/overlay/egress/admit", %{
          source_address: ctx.case_address,
          host: "api.github.com",
          port: 0
        })

      assert conn.status == 422
      assert body(conn)["error"] == "invalid_request"
    end

    test "a host longer than 255 codepoints is a 422, not a 500", ctx do
      conn =
        request(ctx, "/overlay/egress/admit", %{
          source_address: ctx.case_address,
          host: String.duplicate("a", 300),
          port: 443
        })

      assert conn.status == 422
      assert body(conn)["error"] == "invalid_request"
    end

    test "a host carrying a NUL byte is a 422, not a 500", ctx do
      conn =
        request(ctx, "/overlay/egress/admit", %{
          source_address: ctx.case_address,
          host: "api.github.com" <> <<0>> <> "evil",
          port: 443
        })

      assert conn.status == 422
      assert body(conn)["error"] == "invalid_request"
    end

    test "a request with no resolvable peer is refused before any work" do
      conn =
        :post
        |> conn(
          "/overlay/egress/admit",
          Jason.encode!(%{
            source_address: "fd06:6e7:0:1::b",
            host: "api.github.com",
            port: 443
          })
        )
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-node-capver", "1")
        |> OverlayRouter.call(@opts)

      assert conn.status == 401
      assert body(conn)["error"] == "no_overlay_peer"
    end

    test "a resolvable peer with no credential is refused by the auth plug", ctx do
      conn =
        :post
        |> conn(
          "/overlay/egress/admit",
          Jason.encode!(%{source_address: ctx.case_address, host: "api.github.com", port: 443})
        )
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-overlay-peer", ctx.relay_address)
        |> put_req_header("x-node-capver", "1")
        |> OverlayRouter.call(@opts)

      assert conn.status == 401
      assert body(conn)["error"] == "no_credential"
    end
  end

  describe "POST /overlay/egress/close" do
    defp admit(ctx) do
      conn =
        request(ctx, "/overlay/egress/admit", %{
          source_address: ctx.case_address,
          host: "api.github.com",
          port: 443
        })

      body(conn)["fact_id"]
    end

    test "records the counts and answers a 204", ctx do
      fact_id = admit(ctx)

      conn =
        request(ctx, "/overlay/egress/close", %{
          fact_id: fact_id,
          bytes_to_host: 10,
          bytes_from_host: 20,
          close_reason: "eof"
        })

      assert conn.status == 204
      assert conn.resp_body == ""
    end

    test "a second report for the same admit is an idempotent 204", ctx do
      fact_id = admit(ctx)

      report = %{fact_id: fact_id, bytes_to_host: 1, bytes_from_host: 1, close_reason: "eof"}

      assert request(ctx, "/overlay/egress/close", report).status == 204
      assert request(ctx, "/overlay/egress/close", report).status == 204
    end

    test "a fact this relay never wrote is a 404", ctx do
      fact_id = admit(ctx)

      other = other_org_relay_fixture()
      {credential, hash} = Credentials.mint()
      {:ok, _node} = Overlay.issue_node_credential(other.scope, other.relay_node, hash)
      other_grant = Repo.get_by!(NodeGrant, node_id: other.relay_node.id, status: :active)

      other_ctx = %{
        relay_credential: credential,
        relay_address: grant_address_string(other_grant)
      }

      conn =
        request(other_ctx, "/overlay/egress/close", %{
          fact_id: fact_id,
          bytes_to_host: 1,
          bytes_from_host: 1,
          close_reason: "eof"
        })

      assert conn.status == 404
    end

    test "a body missing a required field is a 422, not a 500", ctx do
      conn = request(ctx, "/overlay/egress/close", %{fact_id: admit(ctx)})

      assert conn.status == 422
      assert body(conn)["error"] == "invalid_request"
    end

    test "a fact_id that is not a uuid is a 422, not a 500", ctx do
      conn =
        request(ctx, "/overlay/egress/close", %{
          fact_id: "not-a-uuid",
          bytes_to_host: 1,
          bytes_from_host: 1,
          close_reason: "eof"
        })

      assert conn.status == 422
      assert body(conn)["error"] == "invalid_request"
    end

    # Byte counts land in a signed int64 column; a value the wrong size for it
    # must be a 422 at the surface, never a 500 at the insert.
    test "a byte count beyond int64 is a 422, not a 500", ctx do
      conn =
        request(ctx, "/overlay/egress/close", %{
          fact_id: admit(ctx),
          bytes_to_host: 100_000_000_000_000_000_000,
          bytes_from_host: 1,
          close_reason: "eof"
        })

      assert conn.status == 422
      assert body(conn)["error"] == "invalid_request"
    end

    test "a negative byte count is a 422, not a 500", ctx do
      conn =
        request(ctx, "/overlay/egress/close", %{
          fact_id: admit(ctx),
          bytes_to_host: 1,
          bytes_from_host: -1,
          close_reason: "eof"
        })

      assert conn.status == 422
      assert body(conn)["error"] == "invalid_request"
    end

    test "a close_reason longer than 255 codepoints is a 422, not a 500", ctx do
      conn =
        request(ctx, "/overlay/egress/close", %{
          fact_id: admit(ctx),
          bytes_to_host: 1,
          bytes_from_host: 1,
          close_reason: String.duplicate("x", 300)
        })

      assert conn.status == 422
      assert body(conn)["error"] == "invalid_request"
    end
  end
end
