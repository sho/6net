defmodule Sixnet.Overlay.KindsBehaviourTest do
  @moduledoc """
  What each of the nine kinds does, as a tenant and a node meet it.

  The answers here were recorded from the code as it stood before the kinds'
  answers were gathered into `Sixnet.Overlay.Kinds`, when each was a list of
  names or a function clause in the module that asked. They are written out
  below, and the code must still give every one of them.

  Two tables:

    * the door: who may declare a kind, through the API (alone, approved in the
      same call, and with a destination) and in a heartbeat, on a machine's
      node, a person's and a runtime's;
    * the service: once a service of the kind is approved, who has a path to
      it, who may be given one, whether a policy opens it, whether the node may
      hand it to a socket, and whether the gateway may be asked for it.

  `KINDS_PRINT=1 mix test` on this file prints what the code answers now, in
  the form the tables are written in.

  Then a tenth word: a service whose kind has no row in the table, which is
  what a service written by a later release is to this one. It is asked the
  same questions as the nine and must give the closed answer to each.

  Last, a service that is not approved, under a policy that opens every port:
  of the tenth word, whose port is shut in every state a service can be in, and
  of `vmrunner`, whose port is open until it is approved, as it was.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OverlayFixtures, only: [reach_refusal_fixture: 4]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  @kinds ~w(db preview egress api gateway ssh desk vmrunner site_runtime)
  @owners [:machine, :person, :runtime]
  # Each kind where it is found, and `api` a second time: on a person's device
  # it is the one kind both the gateway and the person's other devices reach.
  @services @kinds ++ ["api, on a person's device"]

  # ── The door ──────────────────────────────────────────────────────────────

  # kind => owner => [the API alone, what `Sixnet.Overlay.put_service/5`
  # answered underneath it, the API approving in the same call, the API with a
  # destination, a heartbeat, what `put_service/5` answered underneath the
  # approving call].
  @door %{
    "api" => %{
      machine: [
        "200 declared",
        :declared,
        "200 approved",
        "422 invalid",
        "204 api declared",
        :approved
      ],
      runtime: [
        "200 declared",
        :declared,
        "200 approved",
        "422 invalid",
        "204 api declared",
        :approved
      ],
      person: [
        "200 declared",
        :declared,
        "200 approved",
        "422 invalid",
        "204 api declared",
        :approved
      ]
    },
    "db" => %{
      machine: [
        "200 declared",
        :declared,
        "200 approved",
        "200 declared",
        "204 db declared",
        :approved
      ],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 kind_not_allowed",
        "422 kind_refused",
        :kind_not_allowed_for_owner
      ],
      person: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 kind_not_allowed",
        "422 kind_refused",
        :kind_not_allowed_for_owner
      ]
    },
    "desk" => %{
      machine: [
        "200 declared",
        :declared,
        "200 approved",
        "422 invalid",
        "422 kind_refused",
        :approved
      ],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :kind_not_allowed_for_owner
      ],
      person: [
        "200 declared",
        :declared,
        "200 approved",
        "422 invalid",
        "422 kind_refused",
        :approved
      ]
    },
    "egress" => %{
      machine: [
        "200 declared",
        :declared,
        "200 approved",
        "422 invalid",
        "204 egress declared",
        :approved
      ],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :kind_not_allowed_for_owner
      ],
      person: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :kind_not_allowed_for_owner
      ]
    },
    "gateway" => %{
      machine: [
        "422 kind_not_allowed",
        :gateway_not_platform_owned,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :server_only
      ],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :server_only
      ],
      person: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :server_only
      ]
    },
    "preview" => %{
      machine: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 kind_not_allowed",
        "422 kind_refused",
        :kind_not_allowed_for_owner
      ],
      runtime: [
        "200 declared",
        :declared,
        "200 approved",
        "200 declared",
        "204 preview declared",
        :approved
      ],
      person: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 kind_not_allowed",
        "422 kind_refused",
        :kind_not_allowed_for_owner
      ]
    },
    "site_runtime" => %{
      machine: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :server_only
      ],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :server_only
      ],
      person: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :server_only
      ]
    },
    "ssh" => %{
      machine: [
        "200 declared",
        :declared,
        "200 approved",
        "422 invalid",
        "422 kind_refused",
        :approved
      ],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :kind_not_allowed_for_owner
      ],
      person: [
        "200 declared",
        :declared,
        "200 approved",
        "422 invalid",
        "422 kind_refused",
        :approved
      ]
    },
    "vmrunner" => %{
      machine: [
        "422 kind_not_allowed",
        :server_only,
        "422 kind_not_allowed",
        "422 invalid",
        "204 vmrunner declared",
        :server_only
      ],
      runtime: [
        "422 kind_not_allowed",
        :server_only,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :server_only
      ],
      person: [
        "422 kind_not_allowed",
        :server_only,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused",
        :server_only
      ]
    }
  }

  # ── The service ───────────────────────────────────────────────────────────

  @service %{
    "api" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: nil,
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      by_the_writers_own_door: :active,
      a_path_written_past_every_door: "allowed, explicit",
      a_destination_written_past_every_door: nil,
      withdrawn_then_a_desk_door_on_its_port: "200 declared",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "api, on a person's device" => %{
      paths: [platform_default: :the_gateway, same_owner: :the_owners_other_device],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: nil,
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      by_the_writers_own_door: :active,
      a_path_written_past_every_door: "allowed, explicit",
      a_destination_written_past_every_door: nil,
      withdrawn_then_a_desk_door_on_its_port: "200 declared",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "db" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: "10.0.0.5:5432",
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      by_the_writers_own_door: :active,
      a_path_written_past_every_door: "allowed, explicit",
      a_destination_written_past_every_door: "10.9.9.9:99",
      withdrawn_then_a_desk_door_on_its_port: "200 declared",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "desk" => %{
      paths: [same_owner: :the_owners_other_device],
      from_the_gateway: "refused, no_grant",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: false,
      lease_request: 409,
      destination_shown: nil,
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      by_the_writers_own_door: :active,
      a_path_written_past_every_door: "allowed, explicit",
      a_destination_written_past_every_door: nil,
      withdrawn_then_a_desk_door_on_its_port: "200 declared",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "egress" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: nil,
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      by_the_writers_own_door: :active,
      a_path_written_past_every_door: "allowed, explicit",
      a_destination_written_past_every_door: nil,
      withdrawn_then_a_desk_door_on_its_port: "200 declared",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "gateway" => %{
      paths: [platform_default: :another_node],
      from_the_gateway: "refused, no_grant",
      from_a_peer: "allowed, platform_default",
      forwardable: false,
      in_the_gateways_directory: false,
      lease_request: 404,
      destination_shown: nil,
      a_path_for_a_peer: "200 active",
      an_operators_path: "200 active",
      approved_again: "404 not_found",
      by_the_writers_own_door: :it_holds_one_already,
      a_path_written_past_every_door: "it holds one already: allowed, platform_default",
      a_destination_written_past_every_door: nil,
      withdrawn_then_a_desk_door_on_its_port: "not withdrawn, 404",
      from_a_stranger_under_an_open_policy: "allowed, platform_default"
    },
    "preview" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: "10.0.0.5:3000",
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      by_the_writers_own_door: :active,
      a_path_written_past_every_door: "allowed, explicit",
      a_destination_written_past_every_door: "10.9.9.9:99",
      withdrawn_then_a_desk_door_on_its_port: "422 kind_not_allowed",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "site_runtime" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: true,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: nil,
      a_path_for_a_peer: "409 gateway_only",
      an_operators_path: "409 gateway_only",
      approved_again: "200 approved",
      by_the_writers_own_door: :gateway_only,
      a_path_written_past_every_door: "refused, grant_expired",
      a_destination_written_past_every_door: nil,
      withdrawn_then_a_desk_door_on_its_port: "409 port_taken",
      from_a_stranger_under_an_open_policy: "refused, port_not_declared"
    },
    "ssh" => %{
      paths: [same_owner: :the_owners_other_device],
      from_the_gateway: "refused, no_grant",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: false,
      lease_request: 409,
      destination_shown: nil,
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      by_the_writers_own_door: :active,
      a_path_written_past_every_door: "allowed, explicit",
      a_destination_written_past_every_door: nil,
      withdrawn_then_a_desk_door_on_its_port: "200 declared",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "vmrunner" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: true,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: nil,
      a_path_for_a_peer: "409 gateway_only",
      an_operators_path: "409 gateway_only",
      approved_again: "200 approved",
      by_the_writers_own_door: :gateway_only,
      a_path_written_past_every_door: "refused, grant_expired",
      a_destination_written_past_every_door: nil,
      withdrawn_then_a_desk_door_on_its_port: "409 port_taken",
      from_a_stranger_under_an_open_policy: "refused, port_not_declared"
    }
  }

  setup do
    %{node: gateway} = platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)

    %{credential: credential, network: network, base: "/networks/#{network}", gateway: gateway.id}
  end

  for kind <- @kinds do
    test "the door of #{kind}", ctx do
      kind = unquote(kind)

      answers =
        Map.new(@owners, fn owner ->
          {owner,
           [
             put(ctx, node_of(ctx, owner), 9001, %{kind: kind}),
             within(ctx, node_of(ctx, owner), 9005, kind, []),
             put(ctx, node_of(ctx, owner), 9002, %{kind: kind, approve: true}),
             put(ctx, node_of(ctx, owner), 9003, %{kind: kind, destination: "10.0.0.5:5432"}),
             heartbeat(ctx, node_of(ctx, owner), kind, 9004),
             within(ctx, node_of(ctx, owner), 9006, kind, approve: "approved")
           ]}
        end)

      told(:door, kind, answers)
      assert answers == @door[kind]
    end
  end

  for kind <- @services do
    test "a service of #{kind}, once approved", ctx do
      kind = unquote(kind)
      %{id: id, node: node} = approved(ctx, kind)

      answers = asked_of(ctx, id, node, machine_node!(ctx.credential, ctx.network))
      told(:service, kind, answers)
      assert answers == @service[kind]
    end
  end

  # ── A refused edge into the port of a service ─────────────────────────────

  # A node was refused at the port of an approved service of each kind. Where
  # the node holds a path to it, the edge is open: it is off the list of
  # refusals and its page says so. Where it holds none, the edge is listed.
  # Whoever may allow an edge may allow each of these: a live service on the
  # port takes that from nobody.
  #
  # Recorded as the code answered before a kind with no row was kept out of
  # the open paths and off the Allow, which must move none of the nine.
  @refused %{
    "db" => %{gateway: :open, stranger: :listed},
    "preview" => %{gateway: :open, stranger: :listed},
    "egress" => %{gateway: :open, stranger: :listed},
    "api" => %{gateway: :open, stranger: :listed},
    "gateway" => %{gateway: :listed, stranger: :open},
    "ssh" => %{gateway: :listed, stranger: :listed, sibling: :open},
    "desk" => %{gateway: :listed, stranger: :listed, sibling: :open},
    "vmrunner" => %{gateway: :open, stranger: :listed},
    "site_runtime" => %{gateway: :open, stranger: :listed},
    "api, on a person's device" => %{gateway: :open, stranger: :listed, sibling: :open}
  }

  for kind <- @services do
    test "a refused edge into #{kind}: open to who holds a path, and anybody's to allow", ctx do
      kind = unquote(kind)
      %{id: id, node: node} = approved(ctx, kind)
      %NodeService{port: port} = Repo.get!(NodeService, id)
      as_person = acting(member!(ctx.credential, ctx.network))
      owner = Repo.get!(Node, node).user_id

      siblings =
        if owner,
          do:
            Repo.all(from(n in Node, where: n.user_id == ^owner and n.id != ^node, select: n.id)),
          else: []

      sources =
        [gateway: ctx.gateway, stranger: machine_node!(ctx.credential, ctx.network)] ++
          for(sibling <- siblings, do: {:sibling, sibling})

      place = fn node ->
        NodeGrant
        |> Repo.get_by!(node_id: node, organization_id: ctx.network)
        |> Repo.preload(:organization)
      end

      edges =
        for {name, from} <- sources do
          refusal =
            reach_refusal_fixture(Repo.get!(Node, node), place.(from), place.(node), port: port)

          {name, refusal.id}
        end

      listed =
        for %{"id" => id} <-
              call!(ctx.credential, :get, "#{ctx.base}/refusals", 200, %{}, as_person)["refusals"],
            do: id

      answers =
        Map.new(edges, fn {name, refusal} ->
          path = "#{ctx.base}/refusals/#{refusal}"
          page = call!(ctx.credential, :get, path, 200, %{}, as_person)
          assert page["can_allow"] == true

          case {refusal in listed, page["open"]} do
            {false, %{"until" => nil}} -> {name, :open}
            {true, nil} -> {name, :listed}
          end
        end)

      assert answers == @refused[kind]
    end
  end

  # ── A kind with no row ────────────────────────────────────────────────────

  describe "a service of a kind this release has no row for" do
    # The worst case a later release can leave behind: the service approved,
    # and every sort of path to it already standing. A person's `api` gathers
    # them all: the gateway's, their other device's, and one granted to a peer.
    # Then the later release declares it again as a kind of its own.
    setup ctx do
      %{id: id, node: node} = approved(ctx, "api, on a person's device")
      peer = machine_node!(ctx.credential, ctx.network)

      sibling =
        Repo.one!(from(r in ReachGrant, where: r.basis == :same_owner, select: r.grantee_node_id))

      call!(ctx.credential, :post, "#{ctx.base}/reach", 201, %{
        node_id: peer,
        service_id: id,
        expires_at: in_an_hour()
      })

      for from <- [ctx.gateway, sibling, peer],
          do: assert("allowed, " <> _basis = check(ctx, from, node, id))

      a_later_release_declares(ctx, id, "printer")
      %{id: id, node: node, peer: peer, sibling: sibling}
    end

    test "nobody reaches it, by a path that stands or one asked for", ctx do
      %{id: id, node: node, peer: peer, sibling: sibling} = ctx

      assert check(ctx, sibling, node, id) == "refused, grant_expired"
      answers = asked_of(ctx, id, node, peer)
      told(:service, "printer", answers)

      assert answers == %{
               # The paths are rows still, and none of them renders.
               paths: [
                 explicit: :another_node,
                 platform_default: :the_gateway,
                 same_owner: :the_owners_other_device
               ],
               from_the_gateway: "refused, grant_expired",
               from_a_peer: "refused, grant_expired",
               forwardable: false,
               in_the_gateways_directory: false,
               lease_request: 409,
               destination_shown: nil,
               a_path_for_a_peer: "409 gateway_only",
               an_operators_path: "409 gateway_only",
               approved_again: "200 approved",
               by_the_writers_own_door: :gateway_only,
               a_path_written_past_every_door: "refused, grant_expired",
               from_a_stranger_under_an_open_policy: "refused, port_not_declared",
               a_destination_written_past_every_door: nil,
               withdrawn_then_a_desk_door_on_its_port: "409 port_taken"
             }
    end

    test "a policy that opens every port opens every port of its node but its own", ctx do
      %{id: id, node: node, peer: peer, sibling: sibling} = ctx

      call!(ctx.credential, :put, "#{ctx.base}/policy", 200, %{
        policy: ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] })
      })

      for from <- [ctx.gateway, sibling, peer],
          do: assert("refused, " <> _reason = check(ctx, from, node, id))

      # The port beside it, which nothing declared, is open to the tenant's
      # own nodes by the same policy.
      for from <- [sibling, peer] do
        beside = "#{ctx.base}/check?from=#{from}&to=#{node}&port=9101"
        assert %{"allowed" => true} = call!(ctx.credential, :get, beside, 200)
      end
    end

    test "approved here, it is given no path, and its node's other services are", ctx do
      %{node: node, sibling: sibling, base: base, credential: credential} = ctx

      # A second one on the same device, never approved by the later release.
      id = UUIDv7.generate()

      declared = %{
        "node_id" => node,
        "organization_id" => ctx.network,
        "kind" => "scanner",
        "port" => 9300,
        "destination" => nil,
        "desk_machine_id" => nil
      }

      {:ok, _appended, %NodeService{kind: "scanner", status: :declared}} =
        Ledger.append_now_projected(
          Repo,
          NodeServiceEvent.ledger_spec(),
          id,
          Actor.system(:test, network_id: ctx.network),
          [%{kind: "declared", payload: declared}],
          organization_id: ctx.network
        )

      assert %{"state" => "approved", "kind" => "scanner"} =
               call!(credential, :put, "#{base}/services/#{id}/approval", 200)

      assert paths(ctx, id, node) == []

      for from <- [ctx.gateway, sibling],
          do: assert("refused, " <> _reason = check(ctx, from, node, id))

      # A kind of this release's own, approved beside the two, gets its paths
      # as it would on any device: the gateway's and the owner's other device's.
      %{"id" => beside} =
        call!(credential, :put, "#{base}/nodes/#{node}/services/9400", 200, %{
          kind: "api",
          approve: true
        })

      assert paths(ctx, beside, node) == [
               platform_default: :the_gateway,
               same_owner: :the_owners_other_device
             ]

      assert paths(ctx, id, node) == []

      # And a device of the same person that joins later is given a path to
      # the `api` and to neither of the others.
      later = node!(ctx.network, %{user_id: Repo.get!(Node, node).user_id})
      assert check(ctx, later, node, beside) == "allowed, same_owner"
      assert "refused, " <> _reason = check(ctx, later, node, id)
      assert "refused, " <> _reason = check(ctx, later, node, ctx.id)
      assert paths(ctx, id, node) == []
    end

    test "it is read as the word it was written with, wherever a service is read", ctx do
      %{id: id, node: node, base: base, credential: credential} = ctx

      assert %NodeService{kind: "printer", status: :approved} = Repo.get!(NodeService, id)

      replayed =
        Ledger.replay(NodeServiceEvent.ledger_spec(), id, organization_id: ctx.network)

      assert %{kind: "printer", status: :approved} = replayed
      assert {:ok, %NodeService{kind: "printer"}} = Services.project(Repo, id, ctx.network)

      assert %{"kind" => "printer", "state" => "approved"} =
               call!(credential, :get, "#{base}/services/#{id}", 200)

      listed = fn query ->
        for %{"id" => id, "kind" => kind} <-
              call!(credential, :get, "#{base}/services#{query}", 200)["services"],
            do: {id, kind}
      end

      assert {id, "printer"} in listed.("")
      assert listed.("?kind=printer") == [{id, "printer"}]
      assert {id, "printer"} not in listed.("?kind=api")

      assert Enum.find(config(node)["services"], &(&1["id"] == id))["kind"] == "printer"

      for path <- ["map", "timeline", "health", "nodes/#{node}", "nodes/#{node}/world"],
          do: call!(credential, :get, "#{base}/#{path}", 200)
    end

    test "no client declares it, and its port is not taken for another kind", ctx do
      %{id: id, node: node, base: base, credential: credential} = ctx

      assert put(ctx, node, 9200, %{kind: "printer"}) == "422 invalid"
      assert heartbeat(ctx, node, "printer", 9201) == "422 kind_refused"

      # A live one is left as it is, whatever is declared on its port.
      assert put(ctx, node, 9100, %{kind: "api"}) == "409 port_taken"
      assert %NodeService{kind: "printer", status: :approved} = Repo.get!(NodeService, id)

      # Withdrawn, it is not entered again as another kind, even by the one
      # declaration that may re-kind a withdrawn service.
      call!(credential, :delete, "#{base}/services/#{id}", 200)
      assert put(ctx, node, 9100, %{kind: "api"}) == "409 port_taken"
      assert put(ctx, node, 9100, %{kind: "desk", rekind: true}) == "409 port_taken"
      assert %NodeService{kind: "printer", status: :removed} = Repo.get!(NodeService, id)
    end
  end

  describe "a policy that opens every port, and a service that is on one of them" do
    setup ctx do
      node = machine_node!(ctx.credential, ctx.network)
      stranger = machine_node!(ctx.credential, ctx.network)
      %{node: node, stranger: stranger}
    end

    # A service is declared, approved or removed, and a removed one may be
    # declared again: those are all the states its ledger can leave it in.
    test "of a kind this release has no row for: the port is shut in every state", ctx do
      id = UUIDv7.generate()
      declared = %{kind: "declared", payload: declaration(ctx, "scanner", 9300)}
      approved = %{kind: "approved", payload: %{}}
      removed = %{kind: "removed", payload: %{}}

      # Before there is a policy, nothing opens anything.
      assert a_later_release_writes(ctx, id, [declared]) == {"scanner", :declared}
      assert asked_for(ctx, 9300) == {"refused, no_grant", "refused, no_grant"}

      open_every_port(ctx)

      assert shut_to_everybody(ctx, 9300)

      assert a_later_release_writes(ctx, id, [approved]) == {"scanner", :approved}
      assert shut_to_everybody(ctx, 9300)

      # Removed, there is no service. The port is nobody's, and answers as a
      # port nothing ever declared does, which is what a removed service of
      # the nine leaves behind too (the next test).
      assert a_later_release_writes(ctx, id, [removed]) == {"scanner", :removed}
      assert asked_for(ctx, 9300) == {"allowed, acl_policy", "refused, no_grant"}
      assert asked_for(ctx, 9399) == {"allowed, acl_policy", "refused, no_grant"}

      assert a_later_release_writes(ctx, id, [declared]) == {"scanner", :declared}
      assert shut_to_everybody(ctx, 9300)

      assert a_later_release_writes(ctx, id, [approved]) == {"scanner", :approved}
      assert shut_to_everybody(ctx, 9300)

      # And from removed straight to approved, which no writer does and a
      # ledger may still hold.
      assert a_later_release_writes(ctx, id, [removed, approved]) == {"scanner", :approved}
      assert shut_to_everybody(ctx, 9300)
    end

    # A rule whose source is the gateway is given every port it asks for,
    # the ports kept from everybody else among them: that is how the gateway
    # reaches what is the gateway's alone. A kind with no row is nobody's, the
    # gateway's neither, however the rule names the gateway.
    for naming <- [:address, :prefix, :label] do
      test "of a kind this release has no row for: a rule that names the gateway by its " <>
             "#{naming} does not open the port to it",
           ctx do
        id = UUIDv7.generate()
        declared = %{kind: "declared", payload: declaration(ctx, "scanner", 9300)}

        call!(ctx.credential, :put, "#{ctx.base}/policy", 200, %{
          policy:
            Jason.encode!(%{
              acls: [
                %{
                  action: "accept",
                  src: [named(ctx, ctx.gateway, unquote(naming)), "*"],
                  dst: ["*:*"]
                }
              ]
            })
        })

        assert asked_for(ctx, 9300) == {"allowed, acl_policy", "allowed, acl_policy"}
        assert opened(ctx, ctx.node, ctx.gateway) == [[0, 65_535]]

        # Declared and then approved: shut to the gateway as to everybody,
        # at both ends, and the port beside it as it was.
        for event <- [declared, %{kind: "approved", payload: %{}}] do
          assert {"scanner", _state} = a_later_release_writes(ctx, id, [event])

          assert asked_for(ctx, 9300) ==
                   {"refused, port_not_declared", "refused, port_not_declared"}

          assert asked_for(ctx, 9301) == {"allowed, acl_policy", "allowed, acl_policy"}

          for from <- [ctx.gateway, ctx.stranger] do
            assert opened(ctx, ctx.node, from) == [[0, 9299], [9301, 65_535]]
          end

          assert opened(ctx, ctx.stranger) == [[0, 9299], [9301, 65_535]]

          assert validated(ctx, [accept: 9300], ctx.gateway) == 422
          assert validated(ctx, [deny: 9300], ctx.gateway) == 200
        end

        # Removed, there is no service, and the gateway is let in as it was.
        assert a_later_release_writes(ctx, id, [%{kind: "removed", payload: %{}}]) ==
                 {"scanner", :removed}

        assert asked_for(ctx, 9300) == {"allowed, acl_policy", "allowed, acl_policy"}
        assert opened(ctx, ctx.node, ctx.gateway) == [[0, 65_535]]
      end
    end

    # The compiler is handed `NodeService.read_by_policy/0`. Handing it every
    # declared row, or every row, would answer the same and cost more on every
    # policy read, so what it loads is said here.
    test "what a policy is compiled against: every approved service, and a declared one of a " <>
           "kind this release has no row for",
         ctx do
      %{credential: credential, base: base, node: node} = ctx

      put = fn port, body ->
        call!(credential, :put, "#{base}/nodes/#{node}/services/#{port}", 200, body)
      end

      put.(9100, %{kind: "api", approve: true})
      put.(9101, %{kind: "api"})
      %{"id" => withdrawn} = put.(9102, %{kind: "api"})
      call!(credential, :delete, "#{base}/services/#{withdrawn}", 200)

      scanner = fn port, events ->
        declared = %{kind: "declared", payload: declaration(ctx, "scanner", port)}
        a_later_release_writes(ctx, UUIDv7.generate(), [declared | events])
      end

      assert scanner.(9300, []) == {"scanner", :declared}
      assert scanner.(9301, [%{kind: "removed", payload: %{}}]) == {"scanner", :removed}

      loaded =
        Repo.all(
          from(s in NodeService,
            where: s.node_id == ^node,
            where: ^NodeService.read_by_policy(),
            select: {s.kind, s.status}
          )
        )

      assert Enum.sort(loaded) == [{:api, :approved}, {"scanner", :declared}]
    end

    # A rollback is no event. The Worlds a later release stored for a service
    # of its own kind stay as it wrote them, open, until something renders
    # them again, and nothing does by itself. `Sixnet.Release.rerender/0` is
    # the step that follows a rollback.
    test "of a kind this release has no row for: the Worlds a later release stored are shut " <>
           "by the render that follows a rollback",
         ctx do
      # What the later release left: an approved service the gateway and,
      # under this policy, every machine reaches, and Worlds that say so.
      %{id: id} = declared(ctx, ctx.node, %{kind: "api"})
      open_every_port(ctx)

      everything = [[0, 65_535]]
      assert opened(ctx, ctx.node) == everything
      assert opened(ctx, ctx.stranger) == everything
      assert opened(ctx, ctx.node, ctx.gateway) == [[9100, 9100]]
      assert asked_for(ctx, 9100) == {"allowed, acl_policy", "allowed, platform_default"}

      # The release under it changes, and no event is written: the service is
      # of a kind this one has no row for.
      {1, _} = Repo.update_all(from(s in NodeService, where: s.id == ^id), set: [kind: "printer"])

      # Asked, the port is shut at once.
      assert asked_for(ctx, 9100) == {"refused, port_not_declared", "refused, grant_expired"}

      # Stored, it is open still, and nothing is owed a render.
      assert stored(ctx, ctx.node, ctx.stranger) == everything
      assert stored(ctx, ctx.stranger, ctx.stranger) == everything
      assert stored(ctx, ctx.node, ctx.gateway) == [[9100, 9100]]
      owed = Sixnet.Overlay.Renders.stale_node_ids(slack_seconds: 0)
      refute ctx.node in owed
      refute ctx.stranger in owed

      queued =
        ExUnit.CaptureIO.capture_io(fn -> Sixnet.Release.rerender() end)

      assert queued =~ ~r/queued a render of \d+ active nodes/

      for %{args: args} <- all_enqueued(worker: RenderWorker),
          do: assert(:ok = perform_job(RenderWorker, args))

      around = [[0, 9099], [9101, 65_535]]
      assert stored(ctx, ctx.node, ctx.stranger) == around
      assert stored(ctx, ctx.stranger, ctx.stranger) == around
      assert stored(ctx, ctx.node, ctx.gateway) == []
    end

    # The same rule over the two kinds that are the gateway's alone: the
    # gateway is given their ports by it, declared and approved, as it was
    # before a kind with no row was kept from it.
    test "of vmrunner: a rule that names the gateway opens the port to it, as it did", ctx do
      %{node: node, credential: credential, base: base} = ctx

      call!(credential, :put, "#{base}/policy", 200, %{
        policy:
          Jason.encode!(%{
            acls: [
              %{action: "accept", src: [named(ctx, ctx.gateway, :address), "*"], dst: ["*:*"]}
            ]
          })
      })

      assert heartbeat(ctx, node, "vmrunner", 7470) == "204 vmrunner declared"
      [%{"id" => id}] = call!(credential, :get, "#{base}/services?kind=vmrunner", 200)["services"]
      assert asked_for(ctx, 7470) == {"allowed, acl_policy", "allowed, acl_policy"}
      assert opened(ctx, node, ctx.gateway) == [[0, 65_535]]
      assert validated(ctx, [accept: 7470], ctx.gateway) == 200

      call!(credential, :put, "#{base}/services/#{id}/approval", 200)
      assert asked_for(ctx, 7470) == {"refused, port_not_declared", "allowed, platform_default"}
      assert opened(ctx, node, ctx.gateway) == [[0, 65_535]]
      assert opened(ctx, node, ctx.stranger) == [[0, 7469], [7471, 65_535]]

      # The policy's own test is answered by the rule alone, with no path
      # beside it: the gateway's rule still reaches the runner's door, and
      # another machine's does not.
      assert validated(ctx, [accept: 7470], ctx.gateway) == 200
      assert validated(ctx, [accept: 7470], ctx.stranger) == 422
    end

    # Recorded, not endorsed. Until it is approved, a service of one of the
    # nine closes nothing: a policy that opens every port opens the runner's
    # door to the tenant's other machines, and approval is what shuts it. That
    # is what the code did before the kinds were gathered, and gathering them
    # moves no answer of the nine; whether it should stay is another change.
    test "of vmrunner, declared and not yet approved: the port is a port like any other", ctx do
      %{node: node, credential: credential, base: base} = ctx

      assert heartbeat(ctx, node, "vmrunner", 7470) == "204 vmrunner declared"
      [%{"id" => id}] = call!(credential, :get, "#{base}/services?kind=vmrunner", 200)["services"]
      assert asked_for(ctx, 7470) == {"refused, no_grant", "refused, no_grant"}

      open_every_port(ctx)

      assert asked_for(ctx, 7470) == {"allowed, acl_policy", "refused, no_grant"}
      assert [[0, 65_535]] = opened(ctx, node)
      assert [[0, 65_535]] = opened(ctx, ctx.stranger)
      assert validated(ctx, accept: 7470) == 200

      call!(credential, :put, "#{base}/services/#{id}/approval", 200)
      assert asked_for(ctx, 7470) == {"refused, port_not_declared", "allowed, platform_default"}
      assert [[0, 7469], [7471, 65_535]] = opened(ctx, node)
      assert [[0, 7469], [7471, 65_535]] = opened(ctx, ctx.stranger)
      assert validated(ctx, accept: 7470) == 422

      # Removed, the port is nobody's again, and the gateway's path is a row
      # that leads nowhere.
      call!(credential, :delete, "#{base}/services/#{id}", 200)
      assert asked_for(ctx, 7470) == {"allowed, acl_policy", "refused, grant_expired"}
      assert [[0, 65_535]] = opened(ctx, node)
    end
  end

  # ── Making what is asked about ────────────────────────────────────────────

  defp node_of(ctx, :machine), do: machine_node!(ctx.credential, ctx.network)

  defp node_of(ctx, :person),
    do: node!(ctx.network, %{user_id: member!(ctx.credential, ctx.network)})

  defp node_of(ctx, :runtime) do
    id = UUIDv7.generate()

    call!(ctx.credential, :put, "#{ctx.base}/subjects/#{id}", 200, %{
      kind: "runtime",
      label: "run"
    })

    node!(ctx.network, %{case_runtime_id: id})
  end

  # An approved service of the kind, however that kind comes to be: through the
  # API where a client may declare it, and otherwise by the one door it has.
  defp approved(ctx, kind) when kind in ~w(egress api),
    do: declared(ctx, node_of(ctx, :machine), %{kind: kind})

  defp approved(ctx, "db"),
    do: declared(ctx, node_of(ctx, :machine), %{kind: "db", destination: "10.0.0.5:5432"})

  defp approved(ctx, "preview"),
    do: declared(ctx, node_of(ctx, :runtime), %{kind: "preview", destination: "10.0.0.5:3000"})

  # On a person's device, with a second device of theirs in the network.
  defp approved(ctx, kind) when kind in ["ssh", "desk", "api, on a person's device"] do
    person = member!(ctx.credential, ctx.network)
    node = node!(ctx.network, %{user_id: person})
    _sibling = node!(ctx.network, %{user_id: person})
    declared(ctx, node, %{kind: kind |> String.split(",") |> hd()})
  end

  defp approved(ctx, "gateway") do
    %NodeService{id: id, node_id: node} = Grants.gateway_service(ctx.network)
    %{id: id, node: node}
  end

  defp approved(ctx, "vmrunner") do
    node = node_of(ctx, :machine)
    "204" <> _ = heartbeat(ctx, node, "vmrunner", 7470)

    [%{"id" => id}] =
      call!(ctx.credential, :get, "#{ctx.base}/services?kind=vmrunner", 200)["services"]

    call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)
    %{id: id, node: node}
  end

  defp approved(ctx, "site_runtime") do
    %{node: node} = site_computer!(ctx.credential, ctx.network)
    # It takes neither a node nor a port: the port is the kind's own.
    %{"id" => id, "port" => 7471} = call!(ctx.credential, :put, "#{ctx.base}/site-runtime", 200)
    %{id: id, node: node.id}
  end

  defp declared(ctx, node, body) do
    path = "#{ctx.base}/nodes/#{node}/services/9100"
    %{"id" => id} = call!(ctx.credential, :put, path, 200, Map.put(body, :approve, true))
    %{id: id, node: node}
  end

  # What a later release would have written: the service declared again, as a
  # kind of that release's own, and approved. Appended to the ledger as it
  # would be, since nothing in this release writes such a word.
  defp a_later_release_declares(ctx, id, word) do
    %NodeService{} = service = Repo.get!(NodeService, id)

    declared = %{
      "node_id" => service.node_id,
      "organization_id" => ctx.network,
      "kind" => word,
      "port" => service.port,
      "destination" => nil,
      "desk_machine_id" => nil
    }

    {:ok, _appended, %NodeService{kind: ^word, status: :approved}} =
      Ledger.append_now_projected(
        Repo,
        NodeServiceEvent.ledger_spec(),
        id,
        Actor.system(:test, network_id: ctx.network),
        [%{kind: "declared", payload: declared}, %{kind: "approved", payload: %{}}],
        organization_id: ctx.network
      )

    :ok
  end

  defp declaration(ctx, word, port) do
    %{
      "node_id" => ctx.node,
      "organization_id" => ctx.network,
      "kind" => word,
      "port" => port,
      "destination" => nil,
      "desk_machine_id" => nil
    }
  end

  # Events as a later release would have appended them, and what this one
  # makes of the service afterwards.
  defp a_later_release_writes(ctx, id, events) do
    {:ok, _appended, %NodeService{kind: kind, status: status}} =
      Ledger.append_now_projected(
        Repo,
        NodeServiceEvent.ledger_spec(),
        id,
        Actor.system(:test, network_id: ctx.network),
        events,
        organization_id: ctx.network
      )

    {kind, status}
  end

  defp open_every_port(ctx) do
    call!(ctx.credential, :put, "#{ctx.base}/policy", 200, %{
      policy: ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] })
    })
  end

  # ── Asking ────────────────────────────────────────────────────────────────

  # Under a policy that opens every port, every way there is to find a port of
  # `ctx.node` open: asking, from another of the tenant's machines and from
  # the gateway; the node's own World and the other machine's, which must say
  # the same; and the policy's own tests, which the tenant is answered with
  # when it writes one. The port beside it is open throughout, so it is the
  # port that is shut and not the policy that stopped opening.
  defp shut_to_everybody(ctx, port) do
    assert asked_for(ctx, port) == {"refused, port_not_declared", "refused, no_grant"}
    assert asked_for(ctx, port + 1) == {"allowed, acl_policy", "refused, no_grant"}

    around = [[0, port - 1], [port + 1, 65_535]]
    assert opened(ctx, ctx.node) == around
    assert opened(ctx, ctx.stranger) == around

    assert validated(ctx, accept: port) == 422
    assert validated(ctx, deny: port) == 200
    true
  end

  # What a machine of the tenant's and the gateway are each answered when they
  # ask for a port of `ctx.node`.
  defp asked_for(ctx, port) do
    [from_a_stranger, from_the_gateway] =
      for from <- [ctx.stranger, ctx.gateway] do
        path = "#{ctx.base}/check?from=#{from}&to=#{ctx.node}&port=#{port}"

        case call!(ctx.credential, :get, path, 200) do
          %{"allowed" => true, "basis" => basis} -> "allowed, #{basis}"
          %{"allowed" => false, "reason" => reason} -> "refused, #{reason}"
        end
      end

    {from_a_stranger, from_the_gateway}
  end

  # The ports of `ctx.node` that the World rendered for `reader` opens to
  # `ctx.stranger`.
  defp opened(ctx, reader), do: opened(ctx, reader, ctx.stranger)

  # And to `from`.
  defp opened(ctx, reader, from) do
    assert :ok = perform_job(RenderWorker, %{"node_id" => reader})
    stored(ctx, reader, from)
  end

  # The same, of the World as it is stored: nothing is rendered to answer.
  defp stored(ctx, reader, from) do
    world = call!(ctx.credential, :get, "#{ctx.base}/nodes/#{reader}/world", 200)["world"]
    [src, dst] = Enum.map([from, ctx.node], &"#{address(ctx, &1)}/128")

    for %{"src" => ^src, "dst" => ^dst, "port_ranges" => ranges} <- world["rendered"]["filters"],
        range <- ranges,
        do: range
  end

  # A node as a policy may name it: by its address, by the prefix of the
  # network it is in, by its label.
  defp named(ctx, node, :address), do: address(ctx, node)

  defp named(ctx, _node, :prefix) do
    %Postgrex.INET{address: address, netmask: bits} =
      Repo.get!(Network, ctx.network).overlay_prefix

    "#{:inet.ntoa(address)}/#{bits}"
  end

  defp named(ctx, node, :label),
    do: Repo.get_by!(NodeGrant, node_id: node, organization_id: ctx.network).dns_label

  defp address(ctx, node) do
    NodeGrant
    |> Repo.get_by!(node_id: node, organization_id: ctx.network)
    |> Repo.preload(:organization)
    |> Render.address()
  end

  # What the tenant is answered when it asks whether a policy that opens every
  # port, and tests that the stranger is let into the port or kept out of it,
  # is a good one.
  defp validated(ctx, expected), do: validated(ctx, expected, ctx.stranger)

  # And tests of `source`, which the policy's one rule names beside `*`.
  defp validated(ctx, [{expectation, port}], source) do
    [from, to] = for node <- [source, ctx.node], do: named(ctx, node, :label)

    policy = %{
      acls: [%{action: "accept", src: [from, "*"], dst: ["*:*"]}],
      tests: [%{:src => from, expectation => ["#{to}:#{port}"]}]
    }

    credential = ctx.credential
    path = "#{ctx.base}/policy/validate"
    credential |> call(:post, path, %{policy: Jason.encode!(policy)}, %{}) |> status()
  end

  # `Sixnet.Overlay.grant_reach/2`, the door under the API's: what it
  # answers a path asked for a fresh node.
  defp through_the_writer(ctx, id) do
    asked = %{
      grantee_node_id: machine_node!(ctx.credential, ctx.network),
      service_id: id,
      basis: :explicit,
      basis_ref: nil,
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
    }

    case Overlay.grant_reach(Actor.system(:test, network_id: ctx.network), asked) do
      {:ok, %ReachGrant{status: status}} -> status
      {:error, %Ecto.Changeset{}} -> :it_holds_one_already
      {:error, reason} -> reason
    end
  end

  # A path no door was asked for: its `granted` appended to the ledger, as a
  # writer that skipped every refusal would leave it. Whether it renders is
  # the renderer's own question.
  defp written_directly(ctx, id, node) do
    from = machine_node!(ctx.credential, ctx.network)

    granted = %{
      "grantee_node_id" => from,
      "service_id" => id,
      "organization_id" => ctx.network,
      "basis" => "explicit",
      "basis_ref" => nil,
      "expires_at" => DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()
    }

    appended =
      Ledger.append_now_projected(
        Repo,
        ReachGrantEvent.ledger_spec(),
        UUIDv7.generate(),
        Actor.system(:test, network_id: ctx.network),
        [%{kind: "granted", payload: granted}],
        organization_id: ctx.network
      )

    # Every node holds the platform's path to the gateway from the day it
    # joins, and a node holds one path to a service.
    case appended do
      {:ok, _appended, %ReachGrant{status: :active}} -> check(ctx, from, node, id)
      {:error, %Ecto.Changeset{}} -> "it holds one already: " <> check(ctx, from, node, id)
    end
  end

  # Every question of the service table, asked of one approved service.
  defp asked_of(ctx, id, node, peer) do
    service = "#{ctx.base}/services/#{id}"

    before = %{
      paths: paths(ctx, id, node),
      from_the_gateway: check(ctx, ctx.gateway, node, id),
      from_a_peer: check(ctx, peer, node, id),
      forwardable: forwardable?(node, id),
      in_the_gateways_directory: Enum.any?(config(ctx.gateway)["leasable"], &(&1["id"] == id)),
      lease_request: status(call(ctx.credential, :get, "#{service}/lease-request")),
      destination_shown: call!(ctx.credential, :get, service, 200)["destination"]
    }

    asked = %{
      a_path_for_a_peer:
        answer(
          call(ctx.credential, :post, "#{ctx.base}/reach", %{
            node_id: peer,
            service_id: id,
            expires_at: in_an_hour()
          })
        ),
      an_operators_path:
        answer(
          call(ctx.credential, :post, "#{ctx.base}/reach", %{
            node_id: machine_node!(ctx.credential, ctx.network),
            service_id: id,
            basis: "machine_operator",
            basis_ref: UUIDv7.generate()
          })
        ),
      approved_again: answer(call(ctx.credential, :put, "#{service}/approval")),
      by_the_writers_own_door: through_the_writer(ctx, id),
      a_path_written_past_every_door: written_directly(ctx, id, node)
    }

    # A policy that lets everything reach everything, asked of a third node
    # that was given no path.
    stranger = machine_node!(ctx.credential, ctx.network)

    call!(ctx.credential, :put, "#{ctx.base}/policy", 200, %{
      policy: ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] })
    })

    under_a_policy = %{from_a_stranger_under_an_open_policy: check(ctx, stranger, node, id)}

    # Last, because it leaves the service waiting for approval again: the
    # service declared once more as the kind it is, naming a destination, as
    # a writer that asked no door would leave it. A node's heartbeat is such a
    # writer: it may name one for any kind it may claim.
    %NodeService{kind: kind, port: port} = Repo.get!(NodeService, id)

    declared = %{
      "node_id" => node,
      "organization_id" => ctx.network,
      "kind" => to_string(kind),
      "port" => port,
      "destination" => "10.9.9.9:99",
      "desk_machine_id" => nil
    }

    {:ok, _appended, %NodeService{destination: "10.9.9.9:99"}} =
      Ledger.append_now_projected(
        Repo,
        NodeServiceEvent.ledger_spec(),
        id,
        Actor.system(:test, network_id: ctx.network),
        [%{kind: "declared", payload: declared}],
        organization_id: ctx.network
      )

    written = %{
      a_destination_written_past_every_door:
        call!(ctx.credential, :get, service, 200)["destination"]
    }

    # And withdrawn: whether the one declaration that may turn a withdrawn
    # service into another kind, a Desk door on its port, may turn this one.
    withdrawn = %{
      withdrawn_then_a_desk_door_on_its_port:
        case call(ctx.credential, :delete, service) do
          %{status: 200} -> put(ctx, node, port, %{kind: "desk", rekind: true})
          %{status: status} -> "not withdrawn, #{status}"
        end
    }

    before
    |> Map.merge(asked)
    |> Map.merge(under_a_policy)
    |> Map.merge(written)
    |> Map.merge(withdrawn)
  end

  # What the API's own answer was made from: the two say the same today for
  # every refusal, and the words underneath are kept apart.
  defp within(ctx, node, port, kind, opts) do
    actor = Actor.system(:test, network_id: ctx.network)
    network = Repo.get!(Network, ctx.network)
    attrs = %{kind: String.to_existing_atom(kind), port: port, destination: nil}

    case Overlay.put_service(actor, network, Repo.get!(Node, node), attrs, opts) do
      {:ok, %NodeService{status: status}} -> status
      {:error, reason} -> reason
    end
  end

  defp put(ctx, node, port, body),
    do: answer(call(ctx.credential, :put, "#{ctx.base}/nodes/#{node}/services/#{port}", body))

  # What a heartbeat that advertises the kind is answered, and what it left on
  # the node.
  defp heartbeat(ctx, node, kind, port) do
    body = %{version: "0.4.1", services: [%{kind: kind, port: port}]}
    conn = beat(ctx.network, node, node_credential!(node), body)

    left =
      Repo.all(
        from(s in NodeService,
          where: s.node_id == ^node and s.port == ^port,
          select: {s.kind, s.status}
        )
      )

    case {conn.status, left} do
      {204, [{kind, state}]} -> "204 #{kind} #{state}"
      {204, []} -> "204 nothing declared"
      {status, []} -> "#{status} #{Jason.decode!(conn.resp_body)["error"]}"
    end
  end

  defp answer(%{status: status} = conn) do
    case Jason.decode!(conn.resp_body) do
      %{"error" => error} -> "#{status} #{error}"
      %{"state" => state} -> "#{status} #{state}"
      %{"status" => state} -> "#{status} #{state}"
    end
  end

  defp status(conn), do: conn.status

  # Every live path to the service, by its basis and whose node holds it.
  defp paths(ctx, service, node) do
    owner = Repo.get!(Node, node).user_id

    from(r in ReachGrant,
      join: n in Node,
      on: n.id == r.grantee_node_id,
      where: r.service_id == ^service and r.status == :active,
      select: {r.basis, r.grantee_node_id, n.user_id}
    )
    |> Repo.all()
    |> Enum.map(fn
      {basis, grantee, _owner} when grantee == ctx.gateway -> {basis, :the_gateway}
      {basis, _grantee, ^owner} when not is_nil(owner) -> {basis, :the_owners_other_device}
      {basis, _grantee, _other} -> {basis, :another_node}
    end)
    |> Enum.sort()
  end

  defp check(ctx, from, to, service) do
    port = Repo.get!(NodeService, service).port

    answer =
      call!(ctx.credential, :get, "#{ctx.base}/check?from=#{from}&to=#{to}&port=#{port}", 200)

    case answer do
      %{"allowed" => true, "basis" => basis} -> "allowed, #{basis}"
      %{"allowed" => false, "reason" => reason} -> "refused, #{reason}"
    end
  end

  defp config(node) do
    assert :ok = perform_job(RenderWorker, %{"node_id" => node})

    Repo.one!(
      from(c in NodeConfigRevision,
        where: c.node_id == ^node,
        order_by: [desc: c.revision],
        limit: 1,
        select: c.rendered
      )
    )
  end

  defp forwardable?(node, service) do
    node
    |> config()
    |> Map.fetch!("services")
    |> Enum.find(&(&1["id"] == service))
    |> Map.get("forwardable", false)
  end

  defp told(table, kind, answers) do
    if System.get_env("KINDS_PRINT"),
      do:
        IO.puts("#{table} #{inspect(kind)} => #{inspect(answers, limit: :infinity, width: 100)},")
  end
end
