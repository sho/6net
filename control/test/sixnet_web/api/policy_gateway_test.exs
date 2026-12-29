defmodule SixnetWeb.Api.PolicyGatewayTest do
  @moduledoc """
  No policy opens anything at an organization's gateway, however it names it.

  The gateway is the platform's machine. `*` and `autogroup:member` have
  always left it out. A rule that named it another way (its address, a range
  it is in, a `hosts` alias, its label, a group or a tag, a handle or
  `autogroup:self` of a person with a claim on its node) opened the ports it
  asked for there, at both ends. Now it opens what else it names and nothing
  at the gateway, from the moment the gateway's listener is declared until it
  is removed.

  Each case is asked through the API (`GET …/check`) and read in the World
  rendered for each end, and the two must agree. The gateway's World is read
  from the store: no tenant is shown it.

  A rule that names the gateway as its *source* is not touched by this: it is a
  rule from the gateway, and `Sixnet.Overlay.KindsBehaviourTest` says what
  such a rule is given.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureIO
  import Sixnet.AccountsFixtures, only: [machine_fixture: 1, system_org_fixture: 0]
  import Sixnet.OverlayFixtures, only: [overlay_scope_fixture: 0, platform_scope: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.NetworkPolicyEvent
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Services
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Release
  alias Sixnet.Repo

  # A port no service is on.
  @door 9999

  setup do
    %{node: gateway} = platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)

    %{
      credential: credential,
      network: network,
      base: "/networks/#{network}",
      gateway: gateway.id,
      node: machine_node!(credential, network),
      stranger: machine_node!(credential, network)
    }
  end

  describe "a rule whose destination names the gateway" do
    for naming <- [:address, :alias, :label] do
      test "by its #{naming} opens nothing at it", ctx do
        {listener, listens} = listener(ctx)
        answer = policy!(ctx, door(ctx, named(ctx, ctx.gateway, unquote(naming))))

        assert asked(ctx, ctx.stranger, ctx.gateway, @door) == "refused, port_not_declared"
        assert at_both_ends(ctx, ctx.stranger, ctx.gateway) == listener
        assert asked(ctx, ctx.stranger, ctx.gateway, listens) == "allowed, platform_default"

        assert [%{"code" => "gateway_destination", "path" => "$.acls[0].dst[0]"}] =
                 answer["warnings"]
      end
    end

    # What a range names beside the gateway it opens as before, and that is
    # no mistake to warn of.
    test "by a range it is in opens nothing at it, and the port at every other node in the range",
         ctx do
      {listener, listens} = listener(ctx)
      answer = policy!(ctx, door(ctx, named(ctx, ctx.gateway, :range)))

      assert asked(ctx, ctx.stranger, ctx.gateway, @door) == "refused, port_not_declared"
      assert at_both_ends(ctx, ctx.stranger, ctx.gateway) == listener
      assert asked(ctx, ctx.stranger, ctx.gateway, listens) == "allowed, platform_default"

      assert asked(ctx, ctx.stranger, ctx.node, @door) == "allowed, acl_policy"
      assert at_both_ends(ctx, ctx.stranger, ctx.node) == {[[@door, @door]], [[@door, @door]]}
      assert answer["warnings"] == []
    end

    test "by a group that holds its label opens nothing at it", ctx do
      {listener, _listens} = listener(ctx)

      answer =
        policy!(ctx, %{
          groups: %{"group:edge" => [label(ctx, ctx.gateway)]},
          acls: [%{action: "accept", proto: "tcp", src: ["*"], dst: ["group:edge:#{@door}"]}]
        })

      assert asked(ctx, ctx.stranger, ctx.gateway, @door) == "refused, port_not_declared"
      assert at_both_ends(ctx, ctx.stranger, ctx.gateway) == listener

      # The first warning is of the group: a device's name in a group is
      # resolved by a rule and is not a member to the check of groups.
      assert [
               %{"code" => "unmatched_selector", "path" => "$.groups.group:edge[0]"},
               %{"code" => "gateway_destination", "path" => "$.acls[0].dst[0]"}
             ] = answer["warnings"]
    end

    # No call of a tenant's puts a tag on the gateway's place: the node is not
    # the tenant's, and it is answered that there is none. A tag is on it only
    # by a write made past the API, as here.
    test "by a tag, which no call of the tenant's gives it, opens nothing at it", ctx do
      {listener, _listens} = listener(ctx)
      tags = %{tags: ["tag:edge"]}

      call!(ctx.credential, :put, "#{ctx.base}/nodes/#{ctx.gateway}/tags", 404, tags)
      call!(ctx.credential, :put, "#{ctx.base}/nodes/#{ctx.node}/tags", 200, tags)

      policy = %{
        tagOwners: %{"tag:edge" => ["*"]},
        acls: [%{action: "accept", proto: "tcp", src: ["*"], dst: ["tag:edge:#{@door}"]}]
      }

      # The tag is one device's, and the rule is a rule to that device.
      assert policy!(ctx, policy)["warnings"] == []
      assert asked(ctx, ctx.stranger, ctx.node, @door) == "allowed, acl_policy"

      {:ok, _grant} =
        Overlay.set_node_tags(
          Actor.system(:test, network_id: ctx.network),
          Repo.get!(Network, ctx.network),
          ctx.gateway,
          ["tag:edge"]
        )

      assert asked(ctx, ctx.stranger, ctx.gateway, @door) == "refused, port_not_declared"
      assert at_both_ends(ctx, ctx.stranger, ctx.gateway) == listener
      assert asked(ctx, ctx.stranger, ctx.node, @door) == "allowed, acl_policy"
      assert policy!(ctx, policy)["warnings"] == []

      # Once the gateway is all that carries it, the rule opens nothing, and
      # the save says so until another device carries the tag again.
      call!(ctx.credential, :put, "#{ctx.base}/nodes/#{ctx.node}/tags", 200, %{tags: []})

      assert [%{"code" => "gateway_destination", "path" => "$.acls[0].dst[0]"}] =
               policy!(ctx, policy)["warnings"]

      assert asked(ctx, ctx.stranger, ctx.node, @door) == "refused, no_grant"
    end

    # A change of release renders nothing. A World that a release before this
    # one stored holds the port a policy of the time drew at the gateway until
    # the World is rendered again, and loses it then, at both ends.
    test "that an earlier release drew is gone from both Worlds at their next render", ctx do
      {listener, _listens} = listener(ctx)
      policy!(ctx, door(ctx, named(ctx, ctx.gateway, :alias)))
      [src, dst] = for node <- [ctx.stranger, ctx.gateway], do: cidr(ctx, node)

      for reader <- [ctx.stranger, ctx.gateway] do
        assert :ok = perform_job(RenderWorker, %{"node_id" => reader})
        %{renderer_version: version, rendered: rendered} = Store.latest_world(reader)

        filters =
          Enum.map(rendered["filters"], fn
            %{"src" => ^src, "dst" => ^dst, "port_ranges" => ranges} = rule ->
              %{rule | "port_ranges" => ranges ++ [[@door, @door]]}

            rule ->
              rule
          end)

        assert filters != rendered["filters"]

        {:ok, _stored} =
          Store.put_world(Repo, reader, version, %{rendered | "filters" => filters})
      end

      assert at_both_ends(ctx, ctx.stranger, ctx.gateway) == listener
    end

    test "in a `grants` rule opens nothing at it either", ctx do
      policy!(ctx, door(ctx, "*"))
      listener = at_both_ends(ctx, ctx.stranger, ctx.gateway)

      answer =
        policy!(ctx, %{
          grants: [%{src: ["*"], dst: [address!(ctx.network, ctx.gateway)], ip: ["tcp:#{@door}"]}]
        })

      assert [%{"code" => "gateway_destination", "path" => "$.grants[0].dst[0]"}] =
               answer["warnings"]

      assert asked(ctx, ctx.stranger, ctx.gateway, @door) == "refused, port_not_declared"
      assert at_both_ends(ctx, ctx.stranger, ctx.gateway) == listener
    end

    # The answer to the write is what it was, but for one more value in the
    # list of warnings it already carried.
    test "is taken as before, and the answer says it opens nothing", ctx do
      plain = policy!(ctx, door(ctx, "*"))
      named = policy!(ctx, door(ctx, named(ctx, ctx.gateway, :alias)))

      assert Enum.sort(Map.keys(named)) ==
               ~w(etag policy revision tests_passed updated_at warnings)

      assert Map.keys(named) == Map.keys(plain)
      assert plain["warnings"] == []

      assert named["warnings"] == [
               %{
                 "code" => "gateway_destination",
                 "path" => "$.acls[0].dst[0]",
                 "message" =>
                   ~s("door" is this organization's gateway; a policy opens nothing at ) <>
                     "the gateway, so this destination opens nothing"
               }
             ]

      # And the same of a policy that is asked about and not written.
      asked = %{policy: Jason.encode!(door(ctx, named(ctx, ctx.gateway, :alias)))}

      assert %{"warnings" => [%{"code" => "gateway_destination"}]} =
               call!(ctx.credential, :post, "#{ctx.base}/policy/validate", 200, asked)
    end

    # A policy's own tests are answered by its rules. One that says the
    # gateway is reached on the port says what is no longer so.
    test "fails the policy's own test that the gateway is reached, and passes one that it is not",
         ctx do
      from = label(ctx, ctx.stranger)
      policy = door(ctx, named(ctx, ctx.gateway, :alias))

      reached = Map.put(policy, :tests, [%{src: from, accept: ["door:#{@door}"]}])
      kept_out = Map.put(policy, :tests, [%{src: from, deny: ["door:#{@door}"]}])

      assert %{"error" => _refused} = policy!(ctx, reached, 422)
      assert %{"tests_passed" => 1} = policy!(ctx, kept_out)
    end
  end

  describe "which node the gateway is" do
    # A gateway is moved by removing its listener from one node and placing
    # one on another. The node that had it keeps its address, and is the
    # platform's machine still: a policy gives it nothing once it is not the
    # gateway (`SixnetWeb.Api.PolicyPlatformMachineTest`), as it opened
    # nothing at it while it was. The node that takes the listener is the
    # gateway from the moment the listener is declared, before it is approved.
    test "a moved gateway: nothing at the old node before its listener is removed or after, " <>
           "and the new one the gateway from its declaration",
         ctx do
      %{network: network, stranger: stranger, gateway: old} = ctx
      organization = Repo.get!(Network, network)
      policy!(ctx, door(ctx, named(ctx, old, :range)))

      # Standing: nothing at the gateway, at either end.
      listener = at_both_ends(ctx, stranger, old)
      assert asked(ctx, stranger, old, @door) == "refused, port_not_declared"
      assert {[[_port, _same]], _there} = listener

      # Its listener is removed, and its place is not: the range names it,
      # and opens nothing at it. The device is told that the platform's path
      # to the listener ended. The network has no gateway, so nothing is
      # rendered until it has one, and only the question can be asked.
      {:ok, _removed} =
        Services.remove(Actor.system(:test), Grants.gateway_service(network), "moved")

      assert Repo.get_by!(NodeGrant, node_id: old, organization_id: network).status == :active
      assert asked(ctx, stranger, old, @door) == "refused, grant_expired"

      # Another of the platform's nodes is given an address here and its
      # listener is declared, and not approved.
      platform = platform_scope(overlay_scope_fixture())
      machine = machine_fixture(%{organization: system_org_fixture()})

      {:ok, new} =
        Overlay.enroll_node(platform, %{
          name: "gateway-moved",
          machine_id: machine.id,
          head_node_id: "hn-gateway-moved"
        })

      {:ok, _grant} = Grants.grant(Actor.system(:test), new, organization)

      {:ok, %NodeService{status: :declared}} =
        Services.declare(platform, new, %{
          organization_id: network,
          kind: :gateway,
          port: 443,
          destination: nil
        })

      assert asked(ctx, stranger, new.id, @door) == "refused, no_grant"
      assert asked(ctx, stranger, old, @door) == "refused, grant_expired"

      # Approved: the network has its gateway, both are rendered, and the
      # Worlds say what the question was answered. The new node is reached at
      # its listener and nowhere else; the old one nowhere.
      {:ok, _placed} = Overlay.place_gateway(platform, new, organization)

      assert asked(ctx, stranger, new.id, @door) == "refused, port_not_declared"
      assert at_both_ends(ctx, stranger, new.id) == listener
      assert asked(ctx, stranger, old, @door) == "refused, grant_expired"
      assert at_both_ends(ctx, stranger, old) == {[], []}
    end

    # The compiler is handed the listener while it is only declared, by every
    # reader that compiles: a rule cannot be kept off a gateway it was not told
    # of.
    test "a gateway whose listener is declared and not approved is left out of `*` too", ctx do
      policy!(ctx, door(ctx, "*"))

      declare!(ctx.network)

      assert asked(ctx, ctx.stranger, ctx.gateway, @door) == "refused, grant_expired"
      assert asked(ctx, ctx.gateway, ctx.stranger, @door) == "refused, no_grant"
      assert asked(ctx, ctx.stranger, ctx.node, @door) == "allowed, acl_policy"

      # The report is of the network as it is rendered, which is with the
      # listener approved: `*` left an approved gateway out before this rule,
      # so it has nothing to say.
      assert Policies.gateway_report() == %{read: 1, organizations: [], unread: []}
    end
  end

  # The gateway's node is the platform's machine's. A claim on it by a person
  # of the tenant is a row only the platform could make, and with one
  # `autogroup:self` counted the gateway among that person's devices: it pairs
  # each device with the others its person has, and does not go through the
  # destinations every other target does.
  describe "`autogroup:self`, where a person of the tenant has a claim on the gateway's node" do
    setup ctx do
      person = member!(ctx.credential, ctx.network)

      Repo.insert!(%NodeClaim{
        id: UUIDv7.generate(),
        node_id: ctx.gateway,
        tenant_id: Repo.get!(Network, ctx.network).tenant_id,
        user_id: person,
        name: "gateway",
        claimed_at: DateTime.utc_now()
      })

      %{person: person, laptop: node!(ctx.network, %{user_id: person})}
    end

    test "as a destination opens nothing at the gateway, is warned of and is in the report",
         ctx do
      {listener, _listens} = listener(ctx)

      saved =
        policy!(ctx, %{
          acls: [%{action: "accept", src: ["autogroup:member"], dst: ["autogroup:self:*"]}]
        })

      assert asked(ctx, ctx.laptop, ctx.gateway, @door) == "refused, port_not_declared"
      assert at_both_ends(ctx, ctx.laptop, ctx.gateway) == listener

      # The person has one device beside the gateway, so the entry reaches
      # the gateway and nothing else.
      assert [
               %{
                 "code" => "gateway_destination",
                 "path" => "$.acls[0].dst[0]",
                 "message" =>
                   ~s("autogroup:self" reaches this organization's gateway and no other device; ) <>
                     "a policy opens nothing at the gateway, so this destination opens nothing"
               }
             ] = saved["warnings"]

      [from, to] = for node <- [ctx.laptop, ctx.gateway], do: cidr(ctx, node)

      assert %{
               organizations: [
                 %{
                   destinations: [
                     %{
                       path: "$.acls[0].dst[0]",
                       selector: "autogroup:self",
                       others: 0,
                       at_gateway: lost
                     }
                   ],
                   sources: [],
                   closed: closed,
                   opened: []
                 }
               ]
             } = Policies.gateway_report()

      assert lost != []
      assert Enum.sort(closed) == Enum.sort(lost)
      assert Enum.all?(lost, &match?({^from, ^to, _proto, {0, 65_535}}, &1))
    end

    # What the entry reaches beside the gateway it opens as before, and that
    # is no mistake to warn of.
    test "as a destination opens the person's other devices to each other as before", ctx do
      {listener, _listens} = listener(ctx)
      second = node!(ctx.network, %{user_id: ctx.person})

      saved =
        policy!(ctx, %{
          acls: [%{action: "accept", src: ["autogroup:member"], dst: ["autogroup:self:*"]}]
        })

      assert saved["warnings"] == []
      assert asked(ctx, ctx.laptop, second, @door) == "allowed, acl_policy"
      assert at_both_ends(ctx, ctx.laptop, second) == {[[0, 65_535]], [[0, 65_535]]}
      assert asked(ctx, second, ctx.gateway, @door) == "refused, port_not_declared"
      assert at_both_ends(ctx, second, ctx.gateway) == listener

      assert %{organizations: [%{destinations: [%{selector: "autogroup:self", others: 2}]}]} =
               Policies.gateway_report()
    end

    # A person's handle names that person's devices, and so the gateway by
    # the same row.
    test "the person's handle as a destination opens nothing at the gateway either", ctx do
      {listener, _listens} = listener(ctx)
      handle = "ada-#{System.unique_integer([:positive])}@example.com"
      call!(ctx.credential, :put, "/people/#{ctx.person}", 200, %{label: "Ada", handle: handle})

      policy!(ctx, %{
        acls: [%{action: "accept", proto: "tcp", src: ["*"], dst: ["#{handle}:#{@door}"]}]
      })

      assert asked(ctx, ctx.stranger, ctx.laptop, @door) == "allowed, acl_policy"
      assert asked(ctx, ctx.stranger, ctx.gateway, @door) == "refused, port_not_declared"
      assert at_both_ends(ctx, ctx.stranger, ctx.gateway) == listener

      assert %{
               organizations: [
                 %{destinations: [%{selector: ^handle, others: 1, at_gateway: lost}]}
               ]
             } = Policies.gateway_report()

      assert length(lost) == 3
    end

    # A rule from `autogroup:self` has never been a rule from the gateway,
    # whoever has a claim on its node.
    test "as a source is not the gateway: nothing is opened from it to the person's device",
         ctx do
      policy!(ctx, door(ctx, "*"))
      before = at_both_ends(ctx, ctx.gateway, ctx.laptop)

      saved =
        policy!(ctx, %{
          acls: [%{action: "accept", src: ["autogroup:self"], dst: ["autogroup:self:*"]}]
        })

      assert asked(ctx, ctx.gateway, ctx.laptop, @door) == "refused, no_grant"
      assert at_both_ends(ctx, ctx.gateway, ctx.laptop) == before
      assert before == {[], []}
      assert [%{"code" => "gateway_destination"}] = saved["warnings"]
    end
  end

  describe "across a link" do
    # The provider cannot export its gateway, and the consumer cannot name it
    # through the link: an export leaves the gateway out as a rule does.
    test "a provider's export that names its gateway exports nothing of it", ctx do
      %{credential: credential, network: consumer} = ctx
      provider = network!(credential)
      place_gateway!(credential, provider)
      db = machine_node!(credential, provider)
      slug = fn network -> Repo.get!(Network, network).slug end

      range =
        Repo.get!(Network, provider).overlay_prefix
        |> then(fn %Postgrex.INET{address: address, netmask: bits} ->
          "#{:inet.ntoa(address)}/#{bits}"
        end)

      call!(credential, :put, "/networks/#{provider}/policy", 200, %{
        policy:
          Jason.encode!(%{
            exports: [%{to: slug.(consumer), dst: [range], ip: ["tcp:#{@door}"]}]
          })
      })

      %{"token" => token} =
        call!(credential, :post, "/networks/#{provider}/links", 201, %{
          consumer_slug: slug.(consumer)
        })

      call!(credential, :post, "/networks/#{consumer}/links/accept", 200, %{token: token})

      policy!(ctx, %{
        grants: [%{src: ["*"], dst: ["link:#{slug.(provider)}/*"], ip: ["tcp:#{@door}"]}]
      })

      # The provider's machine is there by the link, and reached on the port.
      guests =
        Repo.all(
          from(grant in NodeGrant,
            where: grant.organization_id == ^consumer and not is_nil(grant.link_id),
            where: grant.status == :active,
            select: grant.node_id
          )
        )

      assert guests == [db]
      assert asked(ctx, ctx.stranger, db, @door) == "allowed, acl_policy"

      # The gateway is the platform's one node in both networks. Nothing the
      # two policies say opens the port at it, in either.
      assert asked(ctx, ctx.stranger, ctx.gateway, @door) == "refused, port_not_declared"

      for reader <- [ctx.stranger, ctx.gateway] do
        assert :ok = perform_job(RenderWorker, %{"node_id" => reader})

        for network <- [consumer, provider] do
          to = address!(network, ctx.gateway) <> "/128"

          assert [] ==
                   for(
                     %{"dst" => ^to, "port_ranges" => ranges} <-
                       Store.latest_world(reader).rendered["filters"],
                     [first, last] <- ranges,
                     @door in first..last,
                     do: {first, last}
                   )
        end
      end
    end
  end

  describe "the report over stored policies" do
    test "says what each loses at the gateway and which name it as a source, and writes nothing",
         ctx do
      %{network: network, gateway: gateway, node: node, stranger: stranger} = ctx
      [at_gateway, at_node, at_stranger] = for n <- [gateway, node, stranger], do: cidr(ctx, n)

      saved =
        policy!(ctx, %{
          hosts: %{door: address!(network, gateway)},
          acls: [
            %{action: "accept", proto: "tcp", src: ["*"], dst: ["door:#{@door}"]},
            %{action: "accept", proto: "tcp", src: ["door"], dst: ["*:22"]}
          ]
        })

      # The warning is for the destination. A rule from the gateway opens what
      # it says, and draws none.
      assert [%{"code" => "gateway_destination", "path" => "$.acls[0].dst[0]"}] =
               saved["warnings"]

      # Another organization's policy has nothing to do with its gateway.
      quiet = network!(ctx.credential)
      place_gateway!(ctx.credential, quiet)

      call!(ctx.credential, :put, "/networks/#{quiet}/policy", 200, %{
        policy: ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] })
      })

      before = written()
      report = Policies.gateway_report()

      assert report.read == 2

      assert [
               %{
                 network: %Network{id: ^network},
                 destinations: [
                   %{
                     path: "$.acls[0].dst[0]",
                     selector: "door",
                     side: :dst,
                     others: 0,
                     at_gateway: lost
                   }
                 ],
                 sources: [
                   %{path: "$.acls[1].src[0]", selector: "door", side: :src, at_gateway: []}
                 ],
                 closed: closed,
                 opened: []
               }
             ] = report.organizations

      expected =
        Enum.sort([
          {at_node, at_gateway, 6, {@door, @door}},
          {at_stranger, at_gateway, 6, {@door, @door}}
        ])

      assert Enum.sort(lost) == expected
      assert Enum.sort(closed) == expected

      %Network{slug: slug, tenant_id: tenant} = Repo.get!(Network, network)
      # In the order the entry draws them.
      [first, second] = Enum.map(lost, &elem(&1, 0))

      assert capture_io(fn -> Release.policy_gateway_report() end) == """
             network #{network} (#{slug}), tenant #{tenant}, policy revision 1
               loses at the gateway: 2 paths#{kept(ctx)}
                 $.acls[0].dst[0] "door", which names nothing else
                   #{first} -> #{at_gateway} tcp #{@door}
                   #{second} -> #{at_gateway} tcp #{@door}
               names the gateway as a source, which is unchanged: 1 entries
                 $.acls[1].src[0] "door"
             2 policies read: 1 lose a path at the gateway (2 paths), 1 name the gateway as a source
             """

      assert written() == before
    end

    # A closed network renders nothing, so it has nothing to lose.
    test "does not read the policy of a closed network", ctx do
      policy!(ctx, door(ctx, named(ctx, ctx.gateway, :alias)))
      assert %{read: 1, organizations: [_one]} = Policies.gateway_report()

      call!(ctx.credential, :put, "#{ctx.base}/closure", 200)
      assert Policies.gateway_report() == %{read: 0, organizations: [], unread: []}
    end

    # Five of each are shown, and the rest are counted.
    test "shows five entries and five paths of each, and says how many more there are", ctx do
      %{network: network, gateway: gateway} = ctx
      at_gateway = cidr(ctx, gateway)

      # Seven entries name the gateway. The first asks for three ports of it
      # from two nodes, which is six paths; each of the others for two.
      policy!(ctx, %{
        hosts: %{door: address!(network, gateway)},
        acls:
          [%{action: "accept", proto: "tcp", src: ["*"], dst: ["door:7001,7011,7021"]}] ++
            for port <- 7004..7009 do
              %{action: "accept", proto: "tcp", src: ["*"], dst: ["door:#{port}"]}
            end
      })

      assert %{organizations: [%{destinations: entries, closed: closed}]} =
               Policies.gateway_report()

      assert length(entries) == 7
      assert Enum.map(entries, &length(&1.at_gateway)) == [6, 2, 2, 2, 2, 2, 2]
      assert length(closed) == 18

      line = fn {from, ^at_gateway, 6, {port, port}} -> "#{from} -> #{at_gateway} tcp #{port}" end

      shown =
        entries
        |> Enum.take(5)
        |> Enum.with_index()
        |> Enum.flat_map(fn {entry, at} ->
          [~s(    $.acls[#{at}].dst[0] "door", which names nothing else)] ++
            Enum.map(Enum.take(entry.at_gateway, 5), &("      " <> line.(&1))) ++
            if(at == 0, do: ["      and 1 more"], else: [])
        end)

      %Network{slug: slug, tenant_id: tenant} = Repo.get!(Network, network)

      assert capture_io(fn -> Release.policy_gateway_report() end) ==
               Enum.join(
                 [
                   "network #{network} (#{slug}), tenant #{tenant}, policy revision 1",
                   "  loses at the gateway: 18 paths" <> kept(ctx)
                 ] ++
                   shown ++
                   [
                     "    and 2 more",
                     "1 policies read: 1 lose a path at the gateway (18 paths), " <>
                       "0 name the gateway as a source",
                     ""
                   ],
                 "\n"
               )
    end

    test "has nothing to say of a policy that leaves the gateway alone", ctx do
      policy!(ctx, door(ctx, "*"))

      assert Policies.gateway_report() == %{read: 1, organizations: [], unread: []}

      assert capture_io(fn -> Release.policy_gateway_report() end) ==
               "1 policies read: 0 lose a path at the gateway (0 paths), " <>
                 "0 name the gateway as a source\n"
    end

    # A network whose listener is declared has no node rendered until it is
    # approved. What an entry that names the gateway would be given at that
    # first render is listed, and said to be nobody's today. `*` left an
    # approved gateway out before the rule, so nothing is listed for it, and
    # nothing from the gateway.
    test "says of a declared listener that nobody has the paths today, and lists none for `*`",
         ctx do
      %{network: network, gateway: gateway} = ctx
      at_gateway = cidr(ctx, gateway)

      policy!(ctx, %{
        hosts: %{door: address!(network, gateway)},
        acls: [
          %{action: "accept", proto: "tcp", src: ["*"], dst: ["door:#{@door}"]},
          %{action: "accept", src: ["*"], dst: ["*:*"]}
        ]
      })

      declare!(network)

      assert %{
               organizations: [
                 %{
                   listener: %{declared?: true},
                   destinations: [%{path: "$.acls[0].dst[0]", at_gateway: lost}],
                   sources: [],
                   closed: closed,
                   opened: []
                 }
               ]
             } = Policies.gateway_report()

      assert [{first, ^at_gateway, 6, {@door, @door}}, {second, ^at_gateway, 6, {@door, @door}}] =
               lost

      assert Enum.sort(closed) == Enum.sort(lost)

      %Network{slug: slug, tenant_id: tenant} = Repo.get!(Network, network)

      assert capture_io(fn -> Release.policy_gateway_report() end) == """
             network #{network} (#{slug}), tenant #{tenant}, policy revision 1
               the gateway's listener here is declared and not approved: no node in this network is rendered until it is, so nobody has these paths today
               loses at the gateway: 2 paths#{kept(ctx)}
                 $.acls[0].dst[0] "door", which names nothing else
                   #{first} -> #{at_gateway} tcp #{@door}
                   #{second} -> #{at_gateway} tcp #{@door}
             1 policies read: 1 lose a path at the gateway (2 paths), 0 name the gateway as a source
             """
    end

    # A policy is compiled as it is stored, and an earlier release or a hand
    # may have stored one in a shape this compiler does not take. That is one
    # organization's line, and the others are still reported.
    test "prints a stored policy the compiler cannot take as a line of its own, and the rest",
         ctx do
      policy!(ctx, door(ctx, named(ctx, ctx.gateway, :alias)))

      broken = network!(ctx.credential)
      place_gateway!(ctx.credential, broken)

      call!(ctx.credential, :put, "/networks/#{broken}/policy", 200, %{
        policy: ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:22"] } ] })
      })

      # Its destinations as strings, which the parsed form holds as maps.
      Repo.update_all(from(policy in NetworkPolicy, where: policy.organization_id == ^broken),
        set: [
          parsed_policy: %{
            "acls" => [
              %{"action" => "accept", "proto" => "tcp", "src" => ["*"], "dst" => ["*:22"]}
            ]
          }
        ]
      )

      before = written()
      network = ctx.network

      assert %{
               read: 2,
               organizations: [%{network: %Network{id: ^network}, closed: [_one, _two]}],
               unread: [%{network: %Network{id: ^broken} = unread, revision: 1, error: error}]
             } = Policies.gateway_report()

      assert error =~ "no function clause matching"
      refute error =~ "\n"

      lines =
        fn -> Release.policy_gateway_report() end
        |> capture_io()
        |> String.split("\n", trim: true)

      assert Enum.take(lines, -2) == [
               "UNREAD: network #{broken} (#{unread.slug}), tenant #{unread.tenant_id}, " <>
                 "policy revision 1: the compiler could not take it: #{error}",
               "2 policies read: 1 lose a path at the gateway (2 paths), " <>
                 "0 name the gateway as a source, 1 UNREAD"
             ]

      assert hd(lines) =~ "network #{network} "
      assert written() == before
    end

    # A network with no prefix has no address to compile a policy against.
    test "does not read the policy of a network with no prefix", ctx do
      policy!(ctx, door(ctx, named(ctx, ctx.gateway, :alias)))
      assert %{read: 1, organizations: [_one]} = Policies.gateway_report()

      Repo.update_all(from(network in Network, where: network.id == ^ctx.network),
        set: [overlay_prefix: nil]
      )

      assert Policies.gateway_report() == %{read: 0, organizations: [], unread: []}
    end

    # The rule only takes away, so no stored policy makes the report say this:
    # the line that says not to deploy is printed from a report made by hand.
    test "prints a path the rule would open as a FAULT, and counts it", ctx do
      [kept, lost, opened] =
        for port <- [1, 2, 3], do: {cidr(ctx, ctx.node), cidr(ctx, ctx.stranger), 6, {port, port}}

      assert Policies.gateway_difference([kept, lost], [kept, opened]) ==
               %{closed: [lost], opened: [opened]}

      %Network{slug: slug, tenant_id: tenant} = network = Repo.get!(Network, ctx.network)

      report = %{
        read: 1,
        unread: [],
        organizations: [
          %{
            network: network,
            revision: 4,
            listener: nil,
            destinations: [],
            sources: [],
            closed: [],
            opened: [opened]
          }
        ]
      }

      assert Release.policy_gateway_lines(report) == [
               "network #{network.id} (#{slug}), tenant #{tenant}, policy revision 4",
               "  FAULT: the rule would open #{cidr(ctx, ctx.node)} -> " <>
                 "#{cidr(ctx, ctx.stranger)} tcp 3",
               "1 policies read: 0 lose a path at the gateway (0 paths), " <>
                 "0 name the gateway as a source, 1 FAULTS"
             ]
    end
  end

  # ── Asking ────────────────────────────────────────────────────────────────

  # A policy of one rule: every machine to `target` on the door. `door` is an
  # alias for the gateway's address whether the rule uses it or not.
  defp door(ctx, "*"), do: door(ctx, "*:#{@door}")

  defp door(ctx, destination) do
    %{
      hosts: %{door: address!(ctx.network, ctx.gateway)},
      acls: [%{action: "accept", proto: "tcp", src: ["*"], dst: [destination]}]
    }
  end

  # What is open to the gateway under a rule of `*`, which leaves it out: its
  # listener and no more, at both ends. The platform's path, which stands
  # whatever a policy says.
  defp listener(ctx) do
    policy!(ctx, door(ctx, "*"))
    listener = at_both_ends(ctx, ctx.stranger, ctx.gateway)
    assert {[[listens, listens]], [[listens, listens]]} = listener
    assert listens != @door
    {listener, listens}
  end

  # A destination that names `node` on the door.
  defp named(ctx, node, :address), do: "[#{address!(ctx.network, node)}]:#{@door}"
  defp named(_ctx, _node, :alias), do: "door:#{@door}"
  defp named(ctx, node, :label), do: "#{label(ctx, node)}:#{@door}"

  defp named(ctx, _node, :range) do
    %Postgrex.INET{address: address, netmask: bits} =
      Repo.get!(Network, ctx.network).overlay_prefix

    "[#{:inet.ntoa(address)}/#{bits}]:#{@door}"
  end

  defp label(ctx, node),
    do: Repo.get_by!(NodeGrant, node_id: node, organization_id: ctx.network).dns_label

  defp cidr(ctx, node), do: address!(ctx.network, node) <> "/128"

  defp policy!(ctx, policy, status \\ 200) do
    call!(ctx.credential, :put, "#{ctx.base}/policy", status, %{policy: Jason.encode!(policy)})
  end

  # What the tenant is answered when it asks whether `from` reaches `to` on a
  # port.
  defp asked(ctx, from, to, port) do
    path = "#{ctx.base}/check?from=#{from}&to=#{to}&port=#{port}&proto=tcp"

    case call!(ctx.credential, :get, path, 200) do
      %{"allowed" => true, "basis" => basis} -> "allowed, #{basis}"
      %{"allowed" => false, "reason" => reason} -> "refused, #{reason}"
    end
  end

  # The ports each end's World opens from `from` to `to`, each rendered now:
  # `{in the World of from, in the World of to}`.
  defp at_both_ends(ctx, from, to) do
    [src, dst] = for node <- [from, to], do: cidr(ctx, node)

    [here, there] =
      for reader <- [from, to] do
        assert :ok = perform_job(RenderWorker, %{"node_id" => reader})

        for %{"src" => ^src, "dst" => ^dst, "port_ranges" => ranges} <-
              Store.latest_world(reader).rendered["filters"],
            range <- ranges,
            do: range
      end

    {here, there}
  end

  # What the report says of the listener's own port beside what is lost.
  defp kept(ctx) do
    port =
      Repo.one!(
        from(service in NodeService,
          where: service.organization_id == ^ctx.network and service.kind == :gateway,
          where: service.status != :removed,
          select: service.port
        )
      )

    " (port #{port} there stays open: it is the gateway's own listener)"
  end

  defp declare!(network) do
    Repo.update_all(
      from(service in NodeService,
        where: service.organization_id == ^network and service.kind == :gateway
      ),
      set: [status: :declared]
    )
  end

  # Everything a report might have written if it wrote.
  defp written do
    for table <- [NetworkPolicyEvent, WorldRevision, NodeConfigRevision, Oban.Job],
        do: Repo.aggregate(table, :count)
  end
end
