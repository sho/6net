defmodule SixnetWeb.Api.SiteRuntimeTest do
  @moduledoc "A network's dedicated Sites computer, over the control API."

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Gateway.LeaseToken
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Repo
  alias SixnetWeb.OverlayRouter

  setup do
    platform!()
    tenant!()
  end

  defp tenant! do
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    base = "/networks/#{network}"
    %{credential: credential, network: network, base: base, path: base <> "/site-runtime"}
  end

  defp events, do: Repo.aggregate(NodeServiceEvent, :count)

  describe "PUT and GET /networks/:id/site-runtime" do
    test "answer starting until the computer has joined, then its service", ctx do
      assert call!(ctx.credential, :put, ctx.path, 409) == %{"error" => "starting"}
      assert call!(ctx.credential, :get, ctx.path, 409) == %{"error" => "starting"}

      %{node: %{id: node}} = site_computer!(ctx.credential, ctx.network)
      assert call!(ctx.credential, :get, ctx.path, 409) == %{"error" => "starting"}

      assert %{
               "id" => id,
               "node_id" => ^node,
               "kind" => "site_runtime",
               "port" => 7471,
               "destination" => nil,
               "state" => "approved"
             } = placed = call!(ctx.credential, :put, ctx.path, 200)

      before = events()
      assert call!(ctx.credential, :put, ctx.path, 200) == placed
      assert events() == before
      assert call!(ctx.credential, :get, ctx.path, 200) == placed
      assert call!(ctx.credential, :get, "#{ctx.base}/services/#{id}", 200) == placed
    end

    test "take nothing from the caller but the network", ctx do
      %{node: %{id: node}} = site_computer!(ctx.credential, ctx.network)
      other = machine_node!(ctx.credential, ctx.network)
      body = %{node_id: other, port: 80, kind: "api", destination: "elsewhere:443"}

      assert %{"node_id" => ^node, "port" => 7471, "destination" => nil} =
               call!(ctx.credential, :put, ctx.path, 200, body)
    end

    test "record who asked", ctx do
      site_computer!(ctx.credential, ctx.network)
      person = member!(ctx.credential, ctx.network)
      %{"id" => id} = call!(ctx.credential, :put, ctx.path, 200, %{}, acting(person))

      assert [{"user", ^person}, {"user", ^person}] =
               NodeServiceEvent
               |> Repo.all_by(node_service_id: id)
               |> Enum.map(&{&1.actor_kind, &1.actor_subject_id})
    end

    test "under a key, a refusal leaves it free and the answer is then kept", ctx do
      keyed = fn -> call(ctx.credential, :put, ctx.path, %{}, %{"idempotency-key" => "sites"}) end
      assert json_response(keyed.(), 409) == %{"error" => "starting"}

      site_computer!(ctx.credential, ctx.network)
      first = keyed.()
      assert %{"kind" => "site_runtime"} = json_response(first, 200)

      before = events()
      repeat = keyed.()
      assert get_resp_header(repeat, "idempotency-replayed") == ["true"]
      assert repeat.resp_body == first.resp_body
      assert events() == before
    end

    test "are refused while the network is closed", ctx do
      site_computer!(ctx.credential, ctx.network)
      call!(ctx.credential, :put, ctx.path, 200)
      call!(ctx.credential, :put, "#{ctx.base}/closure", 200)

      for verb <- [:put, :get],
          do: assert(%{"error" => "network_closed"} = call!(ctx.credential, verb, ctx.path, 409))

      call!(ctx.credential, :delete, "#{ctx.base}/closure", 200)
      call!(ctx.credential, :get, ctx.path, 200)
    end

    test "one the tenant removed stays removed until there is a new computer", ctx do
      %{computer: computer} = site_computer!(ctx.credential, ctx.network)
      %{"id" => id} = call!(ctx.credential, :put, ctx.path, 200)
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)

      assert %{"error" => "service_removed"} = call!(ctx.credential, :put, ctx.path, 409)

      call!(ctx.credential, :delete, "#{ctx.base}/subjects/#{computer}", 200)
      site_computer!(ctx.credential, ctx.network)
      assert %{"id" => new} = call!(ctx.credential, :put, ctx.path, 200)
      assert new != id
    end

    test "another tenant can neither place it nor read it", ctx do
      stranger = tenant!()
      site_computer!(ctx.credential, ctx.network)
      not_found = %{"error" => "not_found"}

      for verb <- [:put, :get],
          do: assert(call!(stranger.credential, verb, ctx.path, 404) == not_found)

      assert Repo.all_by(NodeService, kind: :site_runtime) == []
      %{"id" => id} = call!(ctx.credential, :put, ctx.path, 200)

      for base <- [ctx.base, stranger.base],
          path <- ["/services/#{id}", "/services/#{id}/lease-request"],
          do: assert(call!(stranger.credential, :get, base <> path, 404) == not_found)

      # The stranger's own network is no nearer to having one.
      assert %{"error" => "starting"} = call!(stranger.credential, :put, stranger.path, 409)
    end
  end

  describe "a lease request" do
    setup ctx do
      guest = site_computer!(ctx.credential, ctx.network)
      %{"id" => id} = call!(ctx.credential, :put, ctx.path, 200)
      %{guest: guest, id: id, lease: "#{ctx.base}/services/#{id}/lease-request"}
    end

    test "carries a bearer the gateway takes for it", %{id: id} = ctx do
      assert %{"node_service_id" => ^id, "bearer" => bearer, "url" => "http://gateway.test/lease"} =
               call!(ctx.credential, :get, ctx.lease, 200)

      assert LeaseToken.verify(bearer, id) == {:ok, :lease}
    end

    test "is refused for a computer that is removed, whatever its service is", ctx do
      # Marked and no more: removing it ends the service too.
      mark_removed!(ctx.guest.computer)

      assert Repo.get!(NodeService, ctx.id).status == :approved
      assert %{"error" => "not_leasable"} = call!(ctx.credential, :get, ctx.lease, 409)
      assert %{"error" => "starting"} = call!(ctx.credential, :get, ctx.path, 409)
    end

    test "is refused once the computer is removed, and its service with it", ctx do
      call!(ctx.credential, :delete, "#{ctx.base}/subjects/#{ctx.guest.computer}", 200)

      assert Repo.get!(NodeService, ctx.id).status == :removed
      assert %{"error" => "not_leasable"} = call!(ctx.credential, :get, ctx.lease, 409)
      assert %{"error" => "starting"} = call!(ctx.credential, :get, ctx.path, 409)
    end

    test "is refused once the service is removed", ctx do
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{ctx.id}", 200)
      assert %{"error" => "not_leasable"} = call!(ctx.credential, :get, ctx.lease, 409)
    end
  end

  describe "no other call" do
    setup ctx do
      %{guest: site_computer!(ctx.credential, ctx.network)}
    end

    test "declares the kind, before it is placed or after", ctx do
      port = &"#{ctx.base}/nodes/#{ctx.guest.node.id}/services/#{&1}"
      body = %{kind: "site_runtime"}

      for at <- [7471, 80] do
        assert %{"error" => "kind_not_allowed"} =
                 call!(ctx.credential, :put, port.(at), 422, body)
      end

      %{"id" => id} = call!(ctx.credential, :put, ctx.path, 200)

      for body <- [body, %{kind: "api"}] do
        assert %{"error" => "port_taken", "kind" => "site_runtime"} =
                 call!(ctx.credential, :put, port.(7471), 409, body)
      end

      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)

      assert %{"error" => "port_taken", "kind" => "site_runtime"} =
               call!(ctx.credential, :put, port.(7471), 409, body)

      assert %{"error" => "service_removed"} =
               call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 409)
    end

    test "opens a path to it", ctx do
      %{"id" => id} = call!(ctx.credential, :put, ctx.path, 200)
      from = machine_node!(ctx.credential, ctx.network)
      body = %{node_id: from, service_id: id, expires_at: in_an_hour()}

      assert %{"error" => "gateway_only"} =
               call!(ctx.credential, :post, "#{ctx.base}/reach", 409, body)

      place = fn node ->
        NodeGrant
        |> Repo.get_by!(node_id: node, organization_id: ctx.network)
        |> Repo.preload(:organization)
      end

      to = ctx.guest.node
      refusal = reach_refusal_fixture(to, place.(from), place.(to.id), port: 7471)
      allow = %{kind: "api", reach: "this_machine", expires_at: in_an_hour()}
      person = member!(ctx.credential, ctx.network)

      assert %{"error" => "port_taken", "kind" => "site_runtime"} =
               call!(
                 ctx.credential,
                 :post,
                 "#{ctx.base}/refusals/#{refusal.id}/allow",
                 409,
                 allow,
                 acting(person)
               )

      query = URI.encode_query(%{from: from, to: to.id, port: 7471})

      assert %{"allowed" => false} =
               call!(ctx.credential, :get, "#{ctx.base}/check?#{query}", 200)
    end

    test "nor the node's own heartbeat", ctx do
      actor = Actor.system(:test, network_id: ctx.network)
      {credential, hash} = Credentials.mint()
      {:ok, _node} = Overlay.issue_node_credential(actor, ctx.guest.node, hash)
      body = %{version: "0.1.0", services: [%{kind: "site_runtime", port: 7471}]}

      conn =
        Plug.Test.conn(:post, "/overlay/self/presence", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-overlay-peer", grant_address_string(ctx.guest.grant))
        |> put_req_header("x-node-capver", "2")
        |> put_req_header("authorization", "Bearer " <> credential)
        |> OverlayRouter.call(OverlayRouter.init([]))

      assert conn.status == 422
      assert %{"error" => "kind_refused"} = Jason.decode!(conn.resp_body)
      assert Repo.all_by(NodeService, node_id: ctx.guest.node.id) == []
    end
  end

  describe "a subject's purpose" do
    setup ctx do
      %{subject: "#{ctx.base}/subjects/#{UUIDv7.generate()}"}
    end

    test "is a computer's, kept when it is relabelled and fixed once made", ctx do
      put = &call!(ctx.credential, :put, ctx.subject, &1, &2)
      made = %{kind: "computer", label: "sites", purpose: "site_runtime"}

      assert %{"purpose" => "site_runtime"} = put.(200, made)

      assert %{"purpose" => "site_runtime", "label" => "renamed"} =
               put.(200, %{kind: "computer", label: "renamed"})

      plain = "#{ctx.base}/subjects/#{UUIDv7.generate()}"
      computer = %{kind: "computer", label: "plain"}
      assert %{"purpose" => nil} = call!(ctx.credential, :put, plain, 200, computer)

      changed = %{made | label: "changed"}
      assert call!(ctx.credential, :put, plain, 409, changed) == %{"error" => "purpose_fixed"}

      # The refusal left its label alone too.
      assert %Sixnet.Subjects.Subject{label: "plain", purpose: nil} =
               Repo.get!(Sixnet.Subjects.Subject, Path.basename(plain))
    end

    test "is refused on anything else, and when it is not one there is", ctx do
      for {kind, purpose} <- [
            {"machine", "site_runtime"},
            {"runtime", "site_runtime"},
            {"computer", "gateway"},
            {"computer", 7}
          ] do
        body = %{kind: kind, label: "box", purpose: purpose}

        assert %{"error" => "invalid", "fields" => %{"purpose" => _}} =
                 call!(ctx.credential, :put, ctx.subject, 422, body)
      end
    end
  end
end
