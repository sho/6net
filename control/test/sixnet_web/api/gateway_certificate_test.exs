defmodule SixnetWeb.Api.GatewayCertificateTest do
  @moduledoc """
  Which of the addresses a gateway asks for its certificate names: those the
  config channel admits a gateway's node at
  (`Sixnet.Overlay.issue_gateway_cert/1`). The config channel is asked here as
  the gateway asks it, with a signed peer header, and the head's World of the
  gateway's node is read as the head reads it.

  That World is the map the gateway works by: it asks for the addresses in it.
  So each test of a way an address comes or goes ends in `agreed/2`, which says
  that the map and what a certificate names are the same.
  """

  # Not async: which verifier the listener runs is the installation's.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  @moduletag capture_log: true

  import Ecto.Query
  import Sixnet.AccountsFixtures, only: [machine_fixture: 1, system_org_fixture: 0]
  import Sixnet.CertificateAssertions, only: [named_addresses: 1]
  import Sixnet.OverlayFixtures, only: [grant_address_string: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.Ingress.SignedPeer
  alias Sixnet.Overlay.IngressSignature
  alias Sixnet.Overlay.InternalToken
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias SixnetWeb.OverlayRouter

  setup do
    configured = Application.get_env(:sixnet, Ingress, [])
    on_exit(fn -> Application.put_env(:sixnet, Ingress, configured) end)
    Application.put_env(:sixnet, Ingress, Keyword.put(configured, :peer_verifier, SignedPeer))

    %{node: gateway} = platform!()
    credential = credential!()
    [one, two, three] = for _network <- 1..3, do: served!(credential)

    %{
      gateway: gateway,
      gateway_credential: node_credential!(gateway.id),
      credential: credential,
      one: one,
      two: two,
      three: three
    }
  end

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp actor(network), do: Actor.system(:test, network_id: network)

  # A network with the gateway placed and a server in it.
  defp served!(credential) do
    network = network!(credential)
    :ok = place_gateway!(credential, network)
    machine_node!(credential, network)
    run_jobs()
    network
  end

  defp server(network, gateway) do
    Repo.one!(
      from(grant in NodeGrant,
        where: grant.organization_id == ^network and grant.node_id != ^gateway.id
      )
    )
  end

  # Another server's place in the network.
  defp place!(ctx, network) do
    node = machine_node!(ctx.credential, network)
    Repo.get_by!(NodeGrant, organization_id: network, node_id: node)
  end

  # The addresses the head gives the gateway's node.
  defp world(%Node{id: id}),
    do: as_head(:get, "/world/#{Repo.get!(Node, id).head_node_id}")["addresses"]

  # What the gateway's map has is what its certificate names, of every address
  # the gateway has had, and the config channel admits it at each. Answers them.
  defp agreed(ctx, had) do
    map = world(ctx.gateway)
    assert map -- had == []
    assert named(had) == Enum.filter(had, &(&1 in map))

    for address <- had do
      assert {address, match?({200, _}, config(address, ctx.gateway_credential))} ==
               {address, address in map}
    end

    map
  end

  # The gateway is given the place again that it had in the network. Nothing in
  # the product does it for a gateway, so its listener there, which ended with
  # the place, is put back by hand.
  defp place_again!(ctx, network) do
    organization = Repo.get!(Network, network)
    {:ok, _place} = Grants.ensure(actor(network), ctx.gateway, organization, [])
    gateway_listener!(network, :approved)
    render!(ctx.gateway)
  end

  defp render!(node) do
    {:ok, _jobs} = RenderWorker.enqueue([node.id])
    run_jobs()
  end

  defp gateway_listener!(network, status) do
    {1, _} =
      Repo.update_all(
        from(s in NodeService, where: s.organization_id == ^network and s.kind == :gateway),
        set: [status: status]
      )
  end

  # The row alone.
  defp listener!(node, network, kind, status \\ :approved) do
    Repo.insert!(%NodeService{
      node_id: node,
      organization_id: network,
      kind: kind,
      port: 7470,
      status: status
    })
  end

  defp named(addresses) do
    assert {200, %{"certificate_pem" => pem}} = gateway_certificate(addresses)
    named_addresses(pem)
  end

  # The config request of the node that holds this credential, signed as from
  # this address.
  defp config(address, credential) do
    {peer, timestamp, signature} = IngressSignature.mint(address)

    conn =
      :get
      |> Plug.Test.conn("/overlay/self/config")
      |> put_req_header("x-overlay-peer", peer)
      |> put_req_header("x-overlay-peer-ts", to_string(timestamp))
      |> put_req_header("x-overlay-peer-sig", signature)
      |> put_req_header("x-node-capver", "2")
      |> put_req_header("authorization", "Bearer " <> credential)
      |> OverlayRouter.call(OverlayRouter.init([]))

    {conn.status, Jason.decode!(conn.resp_body)["error"]}
  end

  # The close alone. What it queued, the gateway's next map among it, waits.
  defp closes!(ctx, network),
    do: call!(ctx.credential, :put, "/networks/#{network}/closure", 200)

  defp close!(ctx, network) do
    closes!(ctx, network)
    run_jobs()
  end

  defp reopens!(ctx, network),
    do: call!(ctx.credential, :delete, "/networks/#{network}/closure", 200)

  defp end_place!(network, node) do
    place = Repo.get_by!(NodeGrant, organization_id: network, node_id: node)
    {:ok, _ended} = Overlay.deactivate_address(actor(network), place, "taken out by hand")
    run_jobs()
  end

  # An address of this network that no place has had.
  defp never_issued(network) do
    %Postgrex.INET{address: address} =
      Prefix.address(Repo.get!(Network, network).overlay_prefix, 4_000)

    address |> :inet.ntoa() |> to_string()
  end

  test "names every address the head gives the gateway, and the config channel admits it at " <>
         "each one named",
       ctx do
    held = world(ctx.gateway)
    assert length(held) == 4

    assert named(held) == held
    for address <- held, do: assert(config(address, ctx.gateway_credential) == {200, nil})
  end

  # The map here has an address by each way that one comes: the platform's own
  # network, a network's first enrolment, a place given again after it ended, a
  # network that was reopened, and a network made since the last certificate.
  # The request is the gateway's own: its map's addresses in the map's order,
  # in this body and with these headers.
  # `client/v0.3.3`, `65674b6`, `10e505477fe3` and `47ab7b3f` all build it so, and
  # from the same list, by their source.
  test "names every address a gateway asks for while its map is current", ctx do
    end_place!(ctx.two, ctx.gateway.id)
    place_again!(ctx, ctx.two)
    close!(ctx, ctx.three)
    reopens!(ctx, ctx.three)
    run_jobs()
    four = served!(ctx.credential)

    map = world(ctx.gateway)
    networks = [Network.platform_id(), ctx.one, ctx.two, ctx.three, four]
    assert Enum.sort(map) == networks |> Enum.map(&address!(&1, ctx.gateway.id)) |> Enum.sort()

    body = ~s({"addresses":[#{Enum.map_join(map, ",", &~s("#{&1}"))}]})

    conn =
      :post
      |> Plug.Test.conn("/internal/gateway/cert", body)
      |> put_req_header("authorization", "Bearer " <> InternalToken.mint())
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json")
      |> OverlayRouter.call(OverlayRouter.init([]))

    assert conn.status == 200

    assert conn.resp_body |> Jason.decode!() |> Map.fetch!("certificate_pem") |> named_addresses() ==
             map

    assert agreed(ctx, map) == map
  end

  test "names them in the order asked", ctx do
    asked = ctx.gateway |> world() |> Enum.reverse()
    assert named(asked) == asked
  end

  test "leaves out what the gateway does not hold, and issues for the rest", ctx do
    kept = address!(ctx.one, ctx.gateway.id)
    ended = address!(ctx.two, ctx.gateway.id)
    closed = address!(ctx.three, ctx.gateway.id)
    end_place!(ctx.two, ctx.gateway.id)
    close!(ctx, ctx.three)

    others = [
      ended,
      closed,
      never_issued(ctx.one),
      "fd06:6e7:0:ffff:ffff:0:0:1",
      grant_address_string(server(ctx.one, ctx.gateway))
    ]

    assert named([hd(others), kept | tl(others)]) == [kept]

    assert config(kept, ctx.gateway_credential) == {200, nil}

    for address <- others do
      {status, _error} = config(address, ctx.gateway_credential)
      assert status in [401, 403]
    end
  end

  test "leaves out the host of a runner, which is the platform's machine and no gateway", ctx do
    machine = machine_fixture(%{organization: system_org_fixture()})
    platform = actor(Network.platform_id())
    attrs = %{name: "host", machine_id: machine.id, head_node_id: "hn-host"}
    {:ok, host} = Overlay.enroll_node(platform, attrs)
    {:ok, place} = Overlay.grant_address(platform, host, system_org_fixture())
    listener!(host.id, Network.platform_id(), :vmrunner)
    kept = address!(ctx.one, ctx.gateway.id)

    assert named([grant_address_string(place), kept]) == [kept]
  end

  # `Sixnet.Overlay.Services.declare/3` refuses a tenant's node the kind. A row
  # written past it makes no gateway of the node either.
  test "leaves out a tenant's node that has a gateway's listener", ctx do
    place = server(ctx.one, ctx.gateway)
    listener!(place.node_id, ctx.one, :gateway, :removed)
    kept = address!(ctx.one, ctx.gateway.id)

    assert named([grant_address_string(place), kept]) == [kept]
  end

  test "names an address whose listener is not declared yet", ctx do
    network = network!(ctx.credential)

    {:ok, place} =
      Overlay.grant_address(actor(network), ctx.gateway, Repo.get!(Network, network))

    refute Repo.exists?(from(s in NodeService, where: s.organization_id == ^network))
    assert named([grant_address_string(place)]) == [grant_address_string(place)]
  end

  # As the node a move came from is, which runs until it is revoked. This one is
  # on a machine of its own, so its listeners alone say that it was a gateway.
  test "names the addresses of a gateway whose listeners were all removed", ctx do
    held = world(ctx.gateway)

    Repo.update_all(from(s in NodeService, where: s.node_id == ^ctx.gateway.id),
      set: [status: :removed]
    )

    assert named(held) == held
    for address <- held, do: assert(config(address, ctx.gateway_credential) == {200, nil})
  end

  # Nothing gives a gateway such a place. The config channel admits a node at
  # one, and what it admits is what is named.
  test "names an address held through a link, as the config channel admits it", ctx do
    offer = %{consumer_slug: Repo.get!(Network, ctx.two).slug}

    %{"link" => %{"id" => link}, "token" => token} =
      call!(ctx.credential, :post, "/networks/#{ctx.one}/links", 201, offer)

    call!(ctx.credential, :post, "/networks/#{ctx.two}/links/accept", 200, %{token: token})

    {1, _} =
      Repo.update_all(
        from(grant in NodeGrant,
          where: grant.node_id == ^ctx.gateway.id and grant.organization_id == ^ctx.two
        ),
        set: [link_id: link]
      )

    render!(ctx.gateway)
    had = world(ctx.gateway)
    address = address!(ctx.two, ctx.gateway.id)
    assert address in had
    assert agreed(ctx, had) == had

    Repo.update_all(from(grant in NodeGrant, where: grant.link_id == ^link),
      set: [status: :inactive]
    )

    render!(ctx.gateway)
    assert agreed(ctx, had) == had -- [address]
  end

  describe "a request with nothing to name" do
    test "is refused, and nothing is issued", ctx do
      issued = Repo.all(from(key in CAKey, select: key.last_issued_at))
      end_place!(ctx.two, ctx.gateway.id)

      for addresses <- [
            [address!(ctx.two, ctx.gateway.id)],
            [never_issued(ctx.one), grant_address_string(server(ctx.one, ctx.gateway))]
          ] do
        assert gateway_certificate(addresses) == {422, %{"error" => "invalid_address"}}
      end

      assert Repo.all(from(key in CAKey, select: key.last_issued_at)) == issued
    end

    test "is every request of a gateway that is revoked", ctx do
      held = world(ctx.gateway)

      {:ok, _revoked} =
        Nodes.revoke(actor(Network.platform_id()), ctx.gateway, "taken out of service")

      assert gateway_certificate(held) == {422, %{"error" => "invalid_address"}}
    end
  end

  test "one address that is not an overlay address refuses the whole request", ctx do
    kept = address!(ctx.one, ctx.gateway.id)

    for other <- ["2001:db8::1", "10.0.0.1", "not an address"] do
      assert gateway_certificate([kept, other]) == {422, %{"error" => "invalid_address"}}
    end
  end

  # A close and a reopen with no new map between them: the gateway's map has the
  # address throughout, and a certificate asked for while the network was closed
  # does not. The gateway asks again while its map has an address that its
  # certificate does not name, and that request is named the address.
  test "names an address again at the next request after its network is reopened, with the " <>
         "gateway's map the same throughout",
       ctx do
    map = world(ctx.gateway)
    address = address!(ctx.two, ctx.gateway.id)

    closes!(ctx, ctx.two)
    assert world(ctx.gateway) == map
    assert named(map) == map -- [address]

    reopens!(ctx, ctx.two)
    assert world(ctx.gateway) == map
    assert named(map) == map

    run_jobs()
    assert agreed(ctx, map) == map
  end

  describe "a network that is closed" do
    test "is out of the gateway's World and of its next certificate, and back in both once " <>
           "reopened",
         ctx do
      before = world(ctx.gateway)
      closed = address!(ctx.two, ctx.gateway.id)
      assert closed in named(before)

      close!(ctx, ctx.two)

      assert world(ctx.gateway) == before -- [closed]
      assert named(before) == before -- [closed]
      assert config(closed, ctx.gateway_credential) == {401, "organization_closed"}

      call!(ctx.credential, :delete, "/networks/#{ctx.two}/closure", 200)
      run_jobs()

      assert world(ctx.gateway) == before
      assert named(before) == before
      assert config(closed, ctx.gateway_credential) == {200, nil}
    end

    # The gateway's node is not rendered whole while one of its networks has no
    # approved gateway: its World is cut down to what it may still have.
    test "is out of both while another network waits for its gateway", ctx do
      closed = address!(ctx.two, ctx.gateway.id)

      Repo.update_all(
        from(s in NodeService, where: s.organization_id == ^ctx.three and s.kind == :gateway),
        set: [status: :declared]
      )

      close!(ctx, ctx.two)

      refute closed in world(ctx.gateway)
      refute closed in named(world(ctx.gateway) ++ [closed])
    end

    # Nothing is added to a World that cannot be rendered whole. So the address
    # is the gateway's again, and is not in its map until the other network has
    # its gateway.
    test "is in the gateway's map, reopened, once no other network waits for its gateway", ctx do
      before = world(ctx.gateway)
      back = address!(ctx.two, ctx.gateway.id)
      gateway_listener!(ctx.three, :declared)
      close!(ctx, ctx.two)
      reopens!(ctx, ctx.two)
      run_jobs()

      assert world(ctx.gateway) == before -- [back]
      assert named(before) == before

      gateway_listener!(ctx.three, :approved)
      render!(ctx.gateway)
      assert agreed(ctx, before) == before
    end

    test "is out of the next certificate before it is out of the gateway's map", ctx do
      before = world(ctx.gateway)
      closed = address!(ctx.two, ctx.gateway.id)

      closes!(ctx, ctx.two)
      assert world(ctx.gateway) == before
      assert named(before) == before -- [closed]

      run_jobs()
      assert agreed(ctx, before) == before -- [closed]
    end
  end

  test "a place ended by hand is out of the gateway's World and of its next certificate, and " <>
         "back in both once it is given again",
       ctx do
    before = world(ctx.gateway)
    ended = address!(ctx.two, ctx.gateway.id)
    end_place!(ctx.two, ctx.gateway.id)

    assert agreed(ctx, before) == before -- [ended]

    place_again!(ctx, ctx.two)
    assert address!(ctx.two, ctx.gateway.id) == ended
    assert agreed(ctx, before) == before
  end

  # `admissible/1` is `admit/2` for a list. Each address here is refused for
  # another reason, or for none.
  test "a list is admitted as each of its addresses is", ctx do
    lapsed = server(ctx.one, ctx.gateway)
    ended = server(ctx.two, ctx.gateway)
    closed = server(ctx.three, ctx.gateway)
    [revoked, shared] = for _node <- 1..2, do: place!(ctx, ctx.one)

    addresses =
      Enum.map([lapsed, ended, closed, revoked, shared], &grant_address_string/1) ++
        [never_issued(ctx.one) | world(ctx.gateway)]

    Repo.update_all(from(claim in NodeClaim, where: claim.node_id == ^lapsed.node_id),
      set: [expires_at: ~U[2020-01-01 00:00:00.000000Z]]
    )

    # Revoked, and its place not ended; and lapsed in another tenant alone.
    Repo.update_all(from(node in Node, where: node.id == ^revoked.node_id),
      set: [status: :revoked]
    )

    claim = Repo.get_by!(NodeClaim, node_id: shared.node_id)
    {:ok, other, _credential} = Tenants.create("another-tenant")

    Repo.insert!(%NodeClaim{
      id: UUIDv7.generate(),
      node_id: shared.node_id,
      tenant_id: other.id,
      name: "shared",
      machine_id: claim.machine_id,
      claimed_at: claim.claimed_at,
      expires_at: ~U[2020-01-01 00:00:00.000000Z]
    })

    end_place!(ctx.two, ended.node_id)
    close!(ctx, ctx.three)

    singly =
      for address <- addresses do
        {_peer, timestamp, signature} = IngressSignature.mint(address)

        Ingress.admit(%{
          address: address,
          signature: signature,
          timestamp: to_string(timestamp),
          remote_ip: {127, 0, 0, 1}
        })
      end

    refused = for {:error, reason} <- singly, do: reason

    assert Enum.sort(refused) ==
             [
               :claim_expired,
               :organization_closed,
               :organization_closed,
               :unknown_peer,
               :unknown_peer,
               :unknown_peer
             ]

    {:ok, admitted} = Ingress.admissible(addresses)

    assert Enum.map(admitted, &{&1.address, &1.node.id, &1.grant.id}) ==
             for({:ok, peer} <- singly, do: {peer.address, peer.node.id, peer.grant.id})

    assert Ingress.admissible(["2001:db8::1" | addresses]) == {:error, :invalid_peer}
    assert Ingress.admissible([]) == {:ok, []}
  end
end
