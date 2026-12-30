defmodule SixnetWeb.Api.PolicyPlatformMachineTest do
  @moduledoc """
  A tenant's policy gives nothing to a machine of the platform's that has a
  place in its network and is not its gateway: nothing at it and nothing from
  it, however a rule names it.

  That machine is the gateway's old node part way through a move. A move takes
  the old node's listener in a network and leaves its place there, with its
  address and its label. `*` leaves it out at both ends, and a rule written
  for the gateway by address or label, which names it, opens nothing.

  Each case is asked through the API (`GET …/check`) and read in the World
  rendered for each end. The old node's World is read from the store: no
  tenant is shown it.

  Which node is such a machine is one fact, read by one query, and handed to
  the compiler by each caller that compiles a policy. The last three groups
  hold that it is the same rule that says which listener is a gateway, that
  no caller compiles without it, and what the report of its cost says.
  """

  # Not async, for the reason `Sixnet.Overlay.NodeLedgerTest` is not.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  # A render of the platform's own node says each time that the platform has
  # no login origin.
  @moduletag capture_log: true

  import Ecto.Query
  import ExUnit.CaptureIO
  import Sixnet.AccountsFixtures, only: [machine_fixture: 1, system_org_fixture: 0]
  import Sixnet.OverlayFixtures, only: [overlay_scope_fixture: 0, platform_scope: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.ClaimExpirySweeper
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicyEvent
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.Policy.Warnings
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Services
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants

  # A port no service is on.
  @door 9999
  @all [[0, 65_535]]
  @listener [[443, 443]]
  @everything ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] })

  # ── The installation ──────────────────────────────────────────────────────

  # A tenant with one network the gateway is placed in, a person in it with a
  # device, and a server.
  defp tenant!(origin) do
    name = "tenant-#{System.unique_integer([:positive])}"
    {:ok, _tenant, credential} = Tenants.create(name, login_origin: origin)
    network = network!(credential)
    :ok = place_gateway!(credential, network)

    tenant = %{
      credential: credential,
      network: network,
      person: member!(credential, network),
      server: machine_node!(credential, network)
    }

    call!(credential, :put, "/networks/#{network}/policy", 200, %{policy: @everything})
    Map.put(tenant, :laptop, join!(tenant))
  end

  setup do
    platform!()
    tenants = %{one: tenant!("https://one.example"), two: tenant!("https://two.example")}
    run_jobs()
    Map.put(tenants, :old, Platform.gateway_node().id)
  end

  defp run_jobs,
    do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp actor(network), do: Actor.system(:test, network_id: network)

  # A device of the tenant's person, joined now.
  defp join!(tenant) do
    path = "/networks/#{tenant.network}/members/#{tenant.person}/enrollments"
    %{"enrollment" => material} = call!(tenant.credential, :post, path, 201, %{label: "laptop"})
    device = register!(material)
    run_jobs()
    device.id
  end

  # The network's gateway listener that is not removed.
  defp listener(network) do
    Repo.one!(
      from(service in NodeService,
        where: service.organization_id == ^network,
        where: service.kind == :gateway and service.status != :removed
      )
    )
  end

  defp remove!(network) do
    {:ok, _removed} = Services.remove(actor(network), listener(network), "moving the gateway")
    run_jobs()
    :ok
  end

  # A move of the gateway to another of the platform's machines, as far as
  # this tenant's network: the platform's own network first, then this one's
  # listener removed and the new node placed here. The old node keeps its
  # place in it. The new node's id.
  defp move!(tenant) do
    platform = platform_scope(overlay_scope_fixture())
    machine = machine_fixture(%{organization: system_org_fixture()})
    node = %{name: "gateway-two", machine_id: machine.id, head_node_id: "hn-gateway-two"}
    {:ok, new} = Overlay.enroll_node(platform, node)

    :ok = remove!(Network.platform_id())

    {:ok, _placed} =
      Overlay.place_gateway(platform, new, Repo.get!(Network, Network.platform_id()))

    :ok = remove!(tenant.network)
    {:ok, _placed} = Overlay.place_gateway(platform, new, Repo.get!(Network, tenant.network))
    run_jobs()

    assert Grants.gateway_service(tenant.network).node_id == new.id
    new.id
  end

  # ── Asking ────────────────────────────────────────────────────────────────

  defp place(tenant, node),
    do: Repo.get_by!(NodeGrant, node_id: node, organization_id: tenant.network)

  defp label(tenant, node), do: place(tenant, node).dns_label
  defp cidr(tenant, node), do: address!(tenant.network, node) <> "/128"

  defp range(tenant) do
    %Postgrex.INET{address: address, netmask: bits} =
      Repo.get!(Network, tenant.network).overlay_prefix

    "#{:inet.ntoa(address)}/#{bits}"
  end

  # A name for `node` in a rule of the tenant's. `was` is an alias for its
  # address in every policy written here with `policy!/2`.
  defp named(tenant, node, :address), do: address!(tenant.network, node)
  defp named(_tenant, _node, :alias), do: "was"
  defp named(tenant, node, :label), do: label(tenant, node)

  # As the destination of an `acls` rule: an address is in brackets there.
  defp at_door(tenant, node, :address), do: "[#{address!(tenant.network, node)}]:#{@door}"
  defp at_door(tenant, node, naming), do: "#{named(tenant, node, naming)}:#{@door}"

  defp policy!(tenant, old, policy) do
    policy = Map.put_new(policy, :hosts, %{was: address!(tenant.network, old)})

    call!(tenant.credential, :put, "/networks/#{tenant.network}/policy", 200, %{
      policy: Jason.encode!(policy)
    })
  end

  defp rule(src, dst), do: %{action: "accept", proto: "tcp", src: [src], dst: [dst]}

  # What the tenant is answered when it asks whether `from` reaches `to` on
  # the door.
  defp asked(tenant, from, to) do
    path = "/networks/#{tenant.network}/check?from=#{from}&to=#{to}&port=#{@door}&proto=tcp"

    case call!(tenant.credential, :get, path, 200) do
      %{"allowed" => true, "basis" => basis} -> "allowed, #{basis}"
      %{"allowed" => false, "reason" => reason} -> "refused, #{reason}"
    end
  end

  # The ports each end's World opens from `from` to `to` in the tenant's
  # network, each rendered now: `{in the World of from, in the World of to}`.
  defp at_both_ends(tenant, from, to) do
    [src, dst] = for node <- [from, to], do: cidr(tenant, node)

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

  # What a node's config lists to lease, rendered now: the network and the
  # kind of each service.
  defp leases_in(node) do
    assert :ok = perform_job(RenderWorker, %{"node_id" => node})
    listed = Store.latest_config(node).rendered["leasable"]
    Enum.sort(for %{"org" => slug, "kind" => kind} <- listed, do: {slug, kind})
  end

  defp slug(network), do: Repo.get!(Network, network).slug

  # The person's claim on a device lapses, or is given an hour more.
  defp claim_until!(tenant, device, :lapsed),
    do: claim_expiry!(tenant, device, %{expires_at: "2020-01-01T00:00:00.000000Z", shorten: true})

  defp claim_until!(tenant, device, :an_hour_from_now),
    do: claim_expiry!(tenant, device, %{expires_at: DateTime.add(DateTime.utc_now(), 1, :hour)})

  defp claim_expiry!(tenant, device, body) do
    %{"claim_lapsed" => lapsed} =
      call!(tenant.credential, :put, "/nodes/#{device}/claim-expiry", 200, body)

    run_jobs()
    lapsed
  end

  # What a report prints, the same line for line with the claim on the
  # tenant's laptop as it was, lapsed, lapsed and recorded so, and renewed.
  defp same_through_a_lapse!(tenant, report) do
    printed = capture_io(report)
    assert claim_until!(tenant, tenant.laptop, :lapsed)
    refute lapse_recorded?(tenant.laptop)
    assert capture_io(report) == printed
    ClaimExpirySweeper.sweep()
    assert lapse_recorded?(tenant.laptop)
    assert capture_io(report) == printed
    refute claim_until!(tenant, tenant.laptop, :an_hour_from_now)
    assert capture_io(report) == printed
    printed
  end

  defp lapse_recorded?(device),
    do: Repo.one!(from(c in NodeClaim, where: c.node_id == ^device, select: c.lapsed_at)) != nil

  @nothing {[], []}
  @the_door {[[@door, @door]], [[@door, @door]]}

  defp codes(answer), do: Enum.map(answer["warnings"], &{&1["code"], &1["path"]})

  # ── The compiler's callers ────────────────────────────────────────────────

  # The functions of the compiler's that read which nodes are the platform's
  # machines.
  @readers ~w(compile count prepare compile_exports naming_the_gateway naming_platform_machines
              naming_the_platforms machines_beside_the_gateway)a

  # Every call of one of them in `lib`, outside the compiler: the module and
  # the function the call is in, and the function called. A function that
  # calls one twice is here twice.
  @calls [
    {Render, :compile_policy_edges, :compile},
    {Policies, :validate, :count},
    {Tester, :run, :prepare},
    {Warnings, :check, :naming_the_platforms},
    {OrgLinks, :compute_provider_exports, :compile_exports},
    {OrgLinks, :exports_of, :compile_exports},
    {Policies, :gateway_report, :compile},
    {Policies, :gateway_report, :compile},
    {Policies, :gateway_report, :naming_the_gateway},
    {Policies, :machine_report, :machines_beside_the_gateway},
    {Policies, :machine_report, :compile},
    {Policies, :machine_report, :compile},
    {Policies, :machine_report, :naming_platform_machines},
    {Policies, :machines_known, :machines_beside_the_gateway},
    {Policies, :naming_the_moved, :naming_the_gateway},
    {Policies, :edges_to, :compile}
  ]

  # The same, read from the source: a call written `Compiler.name(`, or the
  # function captured as `&Compiler.name/n`, on a line that is not a comment.
  defp calls_in_source do
    names = Enum.map_join(@readers, "|", &Atom.to_string/1)
    call = Regex.compile!("(?:Compiler\\.(#{names})\\()|(?:&[\\w.]*Compiler\\.(#{names})/)")

    for file <- Path.wildcard("lib/**/*.ex"),
        not String.ends_with?(file, "overlay/policy/compiler.ex"),
        source = File.read!(file),
        [_whole, module] = Regex.run(~r/^defmodule ([\w.]+) do/m, source),
        {_function, _called} = found <- calls_in(source, call) do
      Tuple.insert_at(found, 0, Module.concat([module]))
    end
  end

  defp calls_in(source, call) do
    {_function, found} =
      for line <- String.split(source, "\n"), reduce: {nil, []} do
        {function, found} ->
          function =
            case Regex.run(~r/^\s+defp? ([a-z_0-9]+[?!]?)/, line) do
              [_whole, name] -> String.to_atom(name)
              nil -> function
            end

          here =
            if String.trim_leading(line) |> String.starts_with?("#") do
              []
            else
              for [_whole | names] <- Regex.scan(call, line),
                  name <- names,
                  name != "",
                  do: {function, String.to_atom(name)}
            end

          {function, found ++ here}
      end

    found
  end

  # What each call of one of those functions was handed as the platform's
  # machines while `through` ran, in the order they were called: `:known`,
  # the machines of the organization; `:none`, an empty set; `:missing`.
  defp handed(through, tenant, known) do
    test = self()
    # A process is not sent the trace of its own calls, so another keeps them.
    tracer = spawn_link(fn -> keep_calls(test, []) end)
    Code.ensure_loaded!(Compiler)

    targets =
      for {name, arity} <- Compiler.__info__(:functions),
          name in @readers,
          do: {Compiler, name, arity}

    for target <- targets, do: assert(:erlang.trace_pattern(target, true, []) == 1)
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      through.()
    after
      :erlang.trace(self(), false, [:call])
      for target <- targets, do: :erlang.trace_pattern(target, false, [])
    end

    delivery = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _pid, ^delivery}
    send(tracer, :calls)
    assert_receive {:calls, calls}

    of_other = Policies.platform_machines([tenant.network | other_networks(tenant)])

    for {name, opts} <- calls do
      fact =
        case opts do
          %{platform_machines: ^known} ->
            :known

          %{platform_machines: set} ->
            cond do
              MapSet.size(set) == 0 -> :none
              set in Map.values(of_other) -> :elsewhere
              true -> :other
            end

          _none ->
            :missing
        end

      {name, fact}
    end
  end

  defp other_networks(tenant) do
    Repo.all(from(network in Network, where: network.id != ^tenant.network, select: network.id))
  end

  defp keep_calls(test, calls) do
    receive do
      {:trace, _pid, :call, {Compiler, name, arguments}} ->
        keep_calls(test, [{name, List.last(arguments)} | calls])

      :calls ->
        send(test, {:calls, Enum.reverse(calls)})
    end
  end

  # A provider's export of its whole range to a network that takes the link.
  # The network that took it.
  defp export!(%{credential: credential, network: provider} = tenant, old) do
    consumer = network!(credential)
    :ok = place_gateway!(credential, consumer)
    slug = fn network -> Repo.get!(Network, network).slug end

    policy!(tenant, old, %{
      exports: [%{to: slug.(consumer), dst: [range(tenant)], ip: ["tcp:#{@door}"]}]
    })

    %{"token" => token} =
      call!(credential, :post, "/networks/#{provider}/links", 201, %{
        consumer_slug: slug.(consumer)
      })

    call!(credential, :post, "/networks/#{consumer}/links/accept", 200, %{token: token})
    run_jobs()
    consumer
  end

  # ── The rule ──────────────────────────────────────────────────────────────

  describe "the node a move took the gateway from, which keeps its place in the network" do
    test "is given nothing by a policy that opens everything to everything, at either end",
         %{one: one, old: old} do
      # While it is the gateway: its own listener's port and no more, which
      # the platform grants, and nothing from it.
      assert at_both_ends(one, one.laptop, old) == {@listener, @listener}
      assert at_both_ends(one, old, one.laptop) == @nothing
      assert asked(one, one.laptop, old) == "refused, port_not_declared"

      new = move!(one)
      assert place(one, old).status == :active

      for device <- [one.laptop, one.server] do
        assert at_both_ends(one, device, old) == @nothing
        assert at_both_ends(one, old, device) == @nothing
        assert asked(one, old, device) == "refused, no_grant"
      end

      # A device that was there before the move had the platform's path to
      # the old node's listener, and is told that it ended. One that joins
      # after never had one.
      assert asked(one, one.laptop, old) == "refused, grant_expired"
      late = join!(one)
      assert asked(one, late, old) == "refused, no_grant"
      assert at_both_ends(one, late, old) == @nothing

      # The gateway the network has now, and the tenant's own nodes, are as
      # they were.
      assert at_both_ends(one, one.laptop, new) == {@listener, @listener}
      assert asked(one, one.laptop, new) == "refused, port_not_declared"
      assert at_both_ends(one, one.laptop, one.server) == {@all, @all}
      assert asked(one, one.laptop, one.server) == "allowed, acl_policy"
    end

    for naming <- [:address, :alias, :label] do
      test "is opened nothing at by a destination that is its #{naming}, and the write says so",
           %{one: one, old: old} do
        move!(one)
        answer = policy!(one, old, %{acls: [rule("*", at_door(one, old, unquote(naming)))]})

        assert at_both_ends(one, one.laptop, old) == @nothing
        assert asked(one, one.laptop, old) == "refused, grant_expired"
        assert codes(answer) == [{"platform_machine_destination", "$.acls[0].dst[0]"}]
      end

      test "is opened nothing from by a source that is its #{naming}, and the write says so",
           %{one: one, old: old} do
        move!(one)

        answer =
          policy!(one, old, %{acls: [rule(named(one, old, unquote(naming)), "*:#{@door}")]})

        assert at_both_ends(one, old, one.laptop) == @nothing
        assert asked(one, old, one.laptop) == "refused, no_grant"
        assert codes(answer) == [{"platform_machine_source", "$.acls[0].src[0]"}]
      end
    end

    test "is told of in these words", %{one: one, old: old} do
      move!(one)

      answer =
        policy!(one, old, %{acls: [rule("*", "was:#{@door}"), rule("was", "*:#{@door}")]})

      machine = ~s("was" is a machine of the platform's that is not this organization's gateway)

      assert answer["warnings"] == [
               %{
                 "code" => "platform_machine_destination",
                 "path" => "$.acls[0].dst[0]",
                 "message" =>
                   machine <> "; a policy opens nothing at it, so this destination opens nothing"
               },
               %{
                 "code" => "platform_machine_source",
                 "path" => "$.acls[1].src[0]",
                 "message" =>
                   machine <> "; a policy opens nothing from it, so this source opens nothing"
               }
             ]
    end

    # The policy is stored once and compiled at every render. A rule from the
    # gateway stands while the node is the gateway, and the same stored rule
    # opens nothing once it is not: nobody writes the policy again.
    test "had what a rule from the gateway gave it, and has nothing by the same stored rule",
         %{one: one, old: old} do
      answer = policy!(one, old, %{acls: [rule(label(one, old), "*:#{@door}")]})
      assert codes(answer) == []
      assert at_both_ends(one, old, one.laptop) == @the_door

      move!(one)
      assert at_both_ends(one, old, one.laptop) == @nothing
    end

    # What a range names beside it is opened as before, and that is no
    # mistake to warn of. The range holds the gateway the network has now
    # too: nothing at it, and a rule from it stands.
    test "in a range with other nodes is given nothing, and the others what the rule says",
         %{one: one, old: old} do
      new = move!(one)
      range = range(one)

      answer =
        policy!(one, old, %{acls: [rule("*", "[#{range}]:#{@door}"), rule(range, "*:#{@door}")]})

      assert codes(answer) == []

      assert at_both_ends(one, one.laptop, old) == @nothing
      assert at_both_ends(one, old, one.laptop) == @nothing
      assert at_both_ends(one, one.laptop, one.server) == @the_door
      assert at_both_ends(one, one.server, one.laptop) == @the_door
      assert at_both_ends(one, one.laptop, new) == {@listener, @listener}
      assert at_both_ends(one, new, one.laptop) == @the_door
    end

    # No call of a tenant's puts a tag on a node that is not its own. One is
    # on the platform's node only by a write made past the API, as here.
    test "carrying a tag is given nothing by a rule to the tag or from it",
         %{one: one, old: old} do
      new = move!(one)
      tags = %{tags: ["tag:edge"]}
      nodes = "/networks/#{one.network}/nodes"

      call!(one.credential, :put, "#{nodes}/#{old}/tags", 404, tags)
      call!(one.credential, :put, "#{nodes}/#{one.server}/tags", 200, tags)

      {:ok, _grant} =
        Overlay.set_node_tags(
          actor(one.network),
          Repo.get!(Network, one.network),
          old,
          ["tag:edge"]
        )

      policy = %{
        tagOwners: %{"tag:edge" => ["*"]},
        acls: [rule("*", "tag:edge:#{@door}"), rule("tag:edge", "*:#{@door}")]
      }

      assert codes(policy!(one, old, policy)) == []
      assert at_both_ends(one, one.laptop, old) == @nothing
      assert at_both_ends(one, old, one.laptop) == @nothing
      assert at_both_ends(one, one.laptop, one.server) == @the_door
      assert at_both_ends(one, one.server, one.laptop) == @the_door

      # Once the old node is all that carries it, each rule opens nothing,
      # and the write says so of each end.
      call!(one.credential, :put, "#{nodes}/#{one.server}/tags", 200, %{tags: []})

      assert codes(policy!(one, old, policy)) == [
               {"platform_machine_destination", "$.acls[0].dst[0]"},
               {"platform_machine_source", "$.acls[1].src[0]"}
             ]

      # With the gateway carrying it too, the destination still opens nothing,
      # at either of them, and is told of both. The source opens what a rule
      # from the gateway opens, and is told of nothing.
      {:ok, _grant} =
        Overlay.set_node_tags(
          actor(one.network),
          Repo.get!(Network, one.network),
          new,
          ["tag:edge"]
        )

      assert Enum.sort(codes(policy!(one, old, policy))) == [
               {"gateway_destination", "$.acls[0].dst[0]"},
               {"platform_machine_destination", "$.acls[0].dst[0]"}
             ]

      assert at_both_ends(one, new, one.laptop) == @the_door
      assert at_both_ends(one, old, one.laptop) == @nothing
    end

    # No door of a tenant's gives a person a claim on the platform's machine.
    # The row is made here, and by it the person's handle, `autogroup:member`
    # and `autogroup:self` would each count the machine among that person's
    # devices.
    test "claimed by a person of the network is none of that person's devices to a rule",
         %{one: one, old: old} do
      move!(one)
      handle = "p#{System.unique_integer([:positive])}@example.com"
      person = %{label: "Person", handle: handle}
      call!(one.credential, :put, "/people/#{one.person}", 200, person)

      Repo.insert!(%NodeClaim{
        id: UUIDv7.generate(),
        node_id: old,
        tenant_id: Repo.get!(Network, one.network).tenant_id,
        user_id: one.person,
        name: "was",
        claimed_at: DateTime.utc_now()
      })

      by_handle = %{acls: [rule(handle, "*:#{@door}")]}
      assert codes(policy!(one, old, by_handle)) == []
      assert at_both_ends(one, one.laptop, one.server) == @the_door
      assert at_both_ends(one, old, one.server) == @nothing

      to_members = %{acls: [rule("*", "autogroup:member:#{@door}")]}
      assert codes(policy!(one, old, to_members)) == []
      assert at_both_ends(one, one.server, one.laptop) == @the_door
      assert at_both_ends(one, one.server, old) == @nothing

      from_members = %{acls: [rule("autogroup:member", "*:#{@door}")]}
      assert codes(policy!(one, old, from_members)) == []
      assert at_both_ends(one, one.laptop, one.server) == @the_door
      assert at_both_ends(one, old, one.server) == @nothing

      # The autogroup does not name the machine, so the report of what the
      # rule takes away has the paths and no entry for them.
      assert [%{sources: [], destinations: [], from_machine: [_ | _]}] =
               Policies.platform_machine_report().organizations

      # The person's own devices to each other: the machine is not one.
      second = join!(one)
      own = %{acls: [rule("autogroup:member", "autogroup:self:#{@door}")]}
      assert codes(policy!(one, old, own)) == []
      assert at_both_ends(one, one.laptop, second) == @the_door
      assert at_both_ends(one, one.laptop, old) == @nothing
      assert at_both_ends(one, old, one.laptop) == @nothing

      # And written with `autogroup:self` at both ends, which is the one
      # source it may be.
      each = %{acls: [rule("autogroup:self", "autogroup:self:#{@door}")]}
      assert codes(policy!(one, old, each)) == []
      assert at_both_ends(one, second, one.laptop) == @the_door
      assert at_both_ends(one, one.laptop, old) == @nothing
      assert at_both_ends(one, old, one.laptop) == @nothing

      # As a source it does not name the machine. As a destination it is
      # whatever its rule would pair a source with, the machine among them.
      assert [%{sources: [], destinations: [%{selector: "autogroup:self", others: 2}]}] =
               Policies.platform_machine_report().organizations
    end

    test "leaves a rule from the gateway the network has now as it was", %{one: one, old: old} do
      new = move!(one)
      answer = policy!(one, old, %{acls: [rule(label(one, new), "*:#{@door}")]})

      assert codes(answer) == []
      assert at_both_ends(one, new, one.laptop) == @the_door
      assert at_both_ends(one, old, one.laptop) == @nothing
    end

    # What the tenant's own reads say of it: it is on the list of nodes with
    # its address, its label and no service, and its World is not the tenant's
    # to read. The tenant's device's World names the gateway, and says nothing
    # of a machine that is not.
    test "is on the tenant's list of nodes as it was, and in no World the tenant reads",
         %{one: one, old: old} do
      nodes = "/networks/#{one.network}/nodes"
      at = address!(one.network, old)

      listed = fn ->
        Enum.find(call!(one.credential, :get, nodes, 200)["nodes"], &(&1["node_id"] == old))
      end

      world = fn ->
        assert :ok = perform_job(RenderWorker, %{"node_id" => one.laptop})
        Jason.encode!(call!(one.credential, :get, "#{nodes}/#{one.laptop}/world", 200))
      end

      names? = fn world -> world =~ ~s("#{at}") or world =~ ~s("#{at}/128") end

      before = listed.()
      assert [%{"kind" => "gateway", "state" => "approved"}] = before["services"]
      assert names?.(world.())

      move!(one)

      assert listed.() == %{before | "services" => []}
      assert call!(one.credential, :get, "#{nodes}/#{old}", 200) == listed.()
      call!(one.credential, :get, "#{nodes}/#{old}/world", 404)
      refute names?.(world.())
    end

    test "is the gateway still of a network the move has not reached, where nothing changes",
         %{one: one, two: two, old: old} do
      policy!(two, old, %{acls: [rule("*", "*:*"), rule(label(two, old), "*:#{@door}")]})
      before = {at_both_ends(two, two.laptop, old), at_both_ends(two, old, two.laptop)}
      assert before == {{@listener, @listener}, @the_door}

      move!(one)

      assert Grants.gateway_service(two.network).node_id == old
      assert {at_both_ends(two, two.laptop, old), at_both_ends(two, old, two.laptop)} == before
      assert asked(two, two.laptop, old) == "refused, port_not_declared"
    end
  end

  # Five callers compile a policy: a render, a write of the policy (with its
  # warnings and its own tests), the tenant's map, `check`, and a provider's
  # exports. The render and `check` are every test above. Here are the others,
  # and that a caller which hands the compiler no fact compiles nothing.
  describe "each caller that compiles a policy knows the machine" do
    # The one connection the map has at the old node is not the policy's: the
    # platform grants every node with a place the gateway's listener.
    test "the tenant's map draws no connection between it and a node of the tenant's",
         %{one: one, old: old} do
      new = move!(one)
      map = call!(one.credential, :get, "/networks/#{one.network}/map", 200)

      drawn =
        for %{"source" => source, "target" => target, "port_ranges" => ranges} <-
              map["connections"],
            do: {source, target, ranges}

      assert {one.laptop, one.server, @all} in drawn
      assert {one.server, one.laptop, @all} in drawn
      assert Enum.filter(drawn, &(old in [elem(&1, 0), elem(&1, 1)])) == [{old, new, @listener}]
    end

    test "a policy's own test that expects to reach it fails the write", %{one: one, old: old} do
      move!(one)
      laptop = label(one, one.laptop)

      validate = fn status, expected ->
        policy = %{
          hosts: %{was: address!(one.network, old)},
          acls: [rule("*", "*:*")],
          tests: [Map.put(%{src: laptop, proto: "tcp"}, expected, ["was:#{@door}"])]
        }

        path = "/networks/#{one.network}/policy/validate"
        call!(one.credential, :post, path, status, %{policy: Jason.encode!(policy)})
      end

      assert %{"valid" => true, "tests_passed" => 1} = validate.(200, :deny)

      assert %{"error" => "invalid_policy", "diagnostics" => [%{"message" => message}]} =
               validate.(422, :accept)

      assert message ==
               "expected #{laptop} -> was:#{@door} (proto 6) to be accepted, but it was denied"
    end

    test "a provider's export leaves it out", %{one: one, old: old} do
      move!(one)
      consumer = export!(one, old)

      guests =
        Repo.all(
          from(grant in NodeGrant,
            where: grant.organization_id == ^consumer and not is_nil(grant.link_id),
            where: grant.status == :active,
            select: grant.node_id
          )
        )

      assert Enum.sort(guests) == Enum.sort([one.laptop, one.server])
      refute Repo.get_by(NodeGrant, node_id: old, organization_id: consumer)
    end

    # A caller added later that forgets the fact is refused by the compiler,
    # and so fails every test that runs it: it does not compile as if there
    # were no such machine.
    test "and one that hands the compiler none is refused", %{one: one} do
      export = %{
        "to" => "consumer",
        "dst" => ["*"],
        "ip" => [%{"proto" => 6, "port_ranges" => [[1, 1]]}]
      }

      policy = %{"acls" => [], "grants" => [], "exports" => [export]}
      none = %{grants: [], services: [], claims: %{}}

      for compile <- [
            fn -> Compiler.compile(policy, none) end,
            fn -> Compiler.count(policy, none) end,
            fn -> Compiler.prepare(policy, none) end,
            fn -> Compiler.compile_exports(policy, "consumer", none) end,
            fn -> Compiler.naming_the_gateway(policy, none) end,
            fn -> Compiler.naming_platform_machines(policy, none) end,
            fn -> Compiler.naming_the_platforms(policy, none) end,
            fn -> Compiler.machines_beside_the_gateway(none) end
          ] do
        assert_raise KeyError, ~r/platform_machines/, compile
      end

      assert Compiler.compile(policy, Map.put(none, :platform_machines, MapSet.new())) == []

      inputs = %{
        reach_grants: [],
        grants: [place(one, one.server) |> Repo.preload(:organization)],
        services: [],
        policies: %{one.network => policy},
        claims: %{},
        links_by_org: %{},
        link_ceilings_by_org: %{},
        now: DateTime.utc_now()
      }

      assert_raise KeyError, fn -> Render.filters_v2_for(inputs) end
      with_fact = Map.put(inputs, :platform_machines, Policies.platform_machines([one.network]))
      assert Render.filters_v2_for(with_fact) == []
    end
  end

  describe "every call in `lib` of the compiler's functions that read the fact" do
    # The compiler refuses a caller that hands it no `:platform_machines`, so a
    # caller that forgot would raise where it runs: a render's job would fail
    # and be retried, and the node keep the World it has. These two tests are
    # so that it is met here first. The first runs every call there is through
    # the door it is behind, with a machine in the network, and looks at what
    # the compiler was handed. The second finds the calls in the source, and
    # fails for one the first does not list.
    test "each is behind a door, and through it hands the machines of the organization",
         %{one: one, old: old} do
      new = move!(one)
      laptop = label(one, one.laptop)
      known = Policies.platform_machines_of(one.network)
      assert known == MapSet.new([old, new])

      written = %{
        acls: [rule("*", "*:*")],
        tests: [%{src: laptop, proto: "tcp", deny: ["was:#{@door}"]}]
      }

      # Each door: the calls it is the way to, what it does, and what the
      # compiler must have been handed while it did.
      once = &(&1 == [compile: :known])

      doors = [
        {"a render", [{Render, :compile_policy_edges, :compile}],
         fn -> assert :ok = perform_job(RenderWorker, %{"node_id" => one.laptop}) end, once},
        {"the map", [{Render, :compile_policy_edges, :compile}],
         fn -> call!(one.credential, :get, "/networks/#{one.network}/map", 200) end, once},
        {"a check", [{Render, :compile_policy_edges, :compile}],
         fn -> asked(one, one.laptop, one.server) end, once},
        # A write runs the policy's own test, for which the network is read
        # once, and counts no edges.
        {"a policy written, with a test of its own",
         [
           {Tester, :run, :prepare},
           {Warnings, :check, :naming_the_platforms}
         ], fn -> policy!(one, old, written) end,
         &(Enum.sort(&1) ==
             [naming_the_platforms: :known, prepare: :known])},
        # Asked whether it would be taken, its edges are counted as well.
        {"a policy validated, with a test of its own",
         [
           {Policies, :validate, :count},
           {Tester, :run, :prepare},
           {Warnings, :check, :naming_the_platforms}
         ],
         fn ->
           body = %{
             policy: Jason.encode!(Map.put(written, :hosts, %{was: address!(one.network, old)}))
           }

           call!(one.credential, :post, "/networks/#{one.network}/policy/validate", 200, body)
         end,
         &(Enum.sort(&1) ==
             [
               count: :known,
               naming_the_platforms: :known,
               prepare: :known
             ])},
        # The export is behind a policy's write and a link taken, and renders
        # follow it, the other network's among them: every call was handed
        # its organization's machines, and one of them compiled the export.
        {"an export", [{OrgLinks, :compute_provider_exports, :compile_exports}],
         fn -> export!(one, old) end,
         &({:compile_exports, :known} in &1 and
             Enum.all?(&1, fn {_called, fact} -> fact in [:known, :elsewhere] end))},
        # What it exports of the devices of a person who has left a network it
        # is linked to.
        {"a device left to a link", [{OrgLinks, :exports_of, :compile_exports}],
         fn ->
           link = Repo.get_by!(OrgLink, provider_org_id: one.network, status: :active)
           consumer = Repo.get!(Network, link.consumer_org_id)
           actor = Actor.system(:test, network_id: consumer.id)
           owner = NodeClaims.live_for(one.laptop, consumer.tenant_id).user_id

           {:ok, :ok} =
             Repo.transact(fn ->
               {:ok, OrgLinks.take_over(actor, [one.laptop], consumer, owner)}
             end)
         end, &(&1 == [compile_exports: :known])},
        # What the policy opens to an address, for the report of the places
        # that change hands.
        {"the edges to an address", [{Policies, :edges_to, :compile}],
         fn ->
           {:ok, _edges} = Policies.edges_to(Repo.get!(Network, one.network), [])
         end, once},
        # Of the gateway alone: it compiles as if there were no such machine,
        # and says so by handing an empty set. Two policies are stored.
        {"the gateway's report",
         [
           {Policies, :gateway_report, :compile},
           {Policies, :gateway_report, :compile},
           {Policies, :gateway_report, :naming_the_gateway}
         ], fn -> Policies.gateway_report() end,
         &(Enum.frequencies(&1) == %{{:compile, :none} => 4, {:naming_the_gateway, :none} => 2})},
        # Each policy compiled with its organization's machines, and once more
        # with none, which is the comparison.
        {"the machine's report",
         [
           {Policies, :machine_report, :machines_beside_the_gateway},
           {Policies, :machine_report, :compile},
           {Policies, :machine_report, :compile},
           {Policies, :machine_report, :naming_platform_machines}
         ], fn -> Policies.platform_machine_report() end,
         &(&1 ==
             for fact <- [:known, :elsewhere],
                 call <- [
                   machines_beside_the_gateway: fact,
                   compile: fact,
                   compile: :none,
                   naming_platform_machines: fact
                 ] do
               call
             end)},
        # As a move would leave each organization: every compilation knows
        # the organization's machines, and what differs is the listener.
        {"the report of a move",
         [
           {Policies, :machine_report, :machines_beside_the_gateway},
           {Policies, :machines_known, :machines_beside_the_gateway},
           {Policies, :machine_report, :compile},
           {Policies, :machine_report, :compile},
           {Policies, :machine_report, :naming_platform_machines},
           {Policies, :naming_the_moved, :naming_the_gateway}
         ], fn -> Policies.platform_machine_report(moved: true) end,
         &(&1 ==
             for fact <- [:known, :elsewhere],
                 call <- [
                   machines_beside_the_gateway: fact,
                   machines_beside_the_gateway: fact,
                   compile: fact,
                   compile: fact,
                   naming_platform_machines: fact,
                   naming_the_gateway: fact
                 ] do
               call
             end)}
      ]

      for {door, _calls, through, as_expected?} <- doors do
        handed = handed(through, one, known)
        assert as_expected?.(handed), "#{door} handed the compiler #{inspect(handed)}"
      end

      behind = Enum.flat_map(doors, fn {_door, calls, _through, _expected} -> calls end)
      assert Enum.sort(Enum.uniq(behind)) == Enum.sort(Enum.uniq(@calls))
    end

    test "there is no other in the source" do
      assert Enum.sort(calls_in_source()) == Enum.sort(@calls)
    end
  end

  describe "a move of the gateway" do
    # Every other test here renders a node itself to read its World. This one
    # runs no render by hand: each act of the move queues the renders, and
    # the queue is what takes the old node's rule out of both ends' Worlds.
    test "queues a render of each node in the network at each act, and the queue takes " <>
           "the old node's rule out of both Worlds",
         %{one: one, old: old} do
      policy!(one, old, %{acls: [rule("was", "*:#{@door}")]})
      run_jobs()

      queued = fn ->
        for job <- all_enqueued(worker: RenderWorker), uniq: true, do: job.args["node_id"]
      end

      # The door from the old node to the server, in each one's stored World.
      stored = fn ->
        [src, dst] = for node <- [old, one.server], do: cidr(one, node)

        for reader <- [old, one.server] do
          for %{"src" => ^src, "dst" => ^dst, "port_ranges" => ranges} <-
                Store.latest_world(reader).rendered["filters"],
              range <- ranges,
              do: range
        end
      end

      assert stored.() == [[[@door, @door]], [[@door, @door]]]

      platform = platform_scope(overlay_scope_fixture())
      machine = machine_fixture(%{organization: system_org_fixture()})
      node = %{name: "gateway-two", machine_id: machine.id, head_node_id: "hn-gateway-two"}
      {:ok, new} = Overlay.enroll_node(platform, node)
      :ok = remove!(Network.platform_id())

      {:ok, _placed} =
        Overlay.place_gateway(platform, new, Repo.get!(Network, Network.platform_id()))

      run_jobs()
      assert queued.() == []
      in_network = [old, one.laptop, one.server]

      # The old node's listener leaves the network. From then it is a machine
      # that is not the gateway. The network waits for a gateway, and a node
      # that waits holds the World it had less what has ended since: the
      # rule from the old node has, and goes from both ends before the new
      # node is placed.
      {:ok, _removed} =
        Services.remove(actor(one.network), listener(one.network), "moving the gateway")

      assert in_network -- queued.() == []
      run_jobs()
      assert Grants.gateway_service(one.network) == nil
      assert stored.() == [[], []]

      {:ok, _placed} = Overlay.place_gateway(platform, new, Repo.get!(Network, one.network))
      assert [new.id | in_network] -- queued.() == []
      run_jobs()
      assert stored.() == [[], []]
    end
  end

  describe "the removal of a network's gateway listener" do
    # No render is run by hand here either: what the removal queues is what
    # takes the gateway's path to a service out of the World of each end. The
    # network has no policy, and a device in it by a link, which holds no path
    # in it: nothing but its place there says that it is owed a render.
    test "queues a render of the old node, of each service's host, and of a device that is " <>
           "there by a link, and the queue takes the gateway's path out of both Worlds",
         %{one: one, old: old} do
      port = 8443
      consumer = export!(one, old)
      host = machine_node!(one.credential, consumer)
      service = "/networks/#{consumer}/nodes/#{host}/services/#{port}"
      call!(one.credential, :put, service, 200, %{kind: "api", approve: true})
      run_jobs()

      guest = Repo.get_by!(NodeGrant, node_id: one.laptop, organization_id: consumer)
      assert guest.link_id != nil and guest.status == :active

      refute Repo.exists?(
               from(path in ReachGrant,
                 join: service in NodeService,
                 on: service.id == path.service_id,
                 where: service.organization_id == ^consumer,
                 where: path.grantee_node_id == ^one.laptop
               )
             )

      [src, dst] = for node <- [old, host], do: address!(consumer, node) <> "/128"

      # Whether the stored World of each end has the path.
      stored = fn ->
        for reader <- [old, host] do
          Enum.any?(Store.latest_world(reader).rendered["filters"], fn filter ->
            filter["src"] == src and filter["dst"] == dst and
              (port in (filter["ports"] || []) or
                 [port, port] in (filter["port_ranges"] || []))
          end)
        end
      end

      assert stored.() == [true, true]
      assert all_enqueued(worker: RenderWorker) == []

      {:ok, _removed} = Services.remove(actor(consumer), listener(consumer), "moving the gateway")

      queued = for job <- all_enqueued(worker: RenderWorker), do: job.args["node_id"]
      assert old in queued
      assert host in queued
      assert one.laptop in queued

      run_jobs()
      assert stored.() == [false, false]
    end
  end

  describe "the gateway's default path to an approved service" do
    # The gateway is given a way to each approved service others may reach,
    # as a path of its own. The path is drawn only for the gateway the network
    # has now, and only the gateway's config lists the service to lease,
    # whoever holds the row.
    test "is the gateway's alone: the node it moved away from has it at neither end, by " <>
           "the check or on the map, with a policy and with none",
         %{one: one, two: two, old: old} do
      port = 8443

      for tenant <- [one, two] do
        service = "/networks/#{tenant.network}/nodes/#{tenant.server}/services/#{port}"

        assert %{"id" => _id} =
                 call!(tenant.credential, :put, service, 200, %{kind: "api", approve: true})
      end

      run_jobs()

      # What each end's World has from `from` to the server's service, what
      # the tenant is told when it asks, and whether the map draws it.
      seen = fn tenant, from ->
        [src, dst] = for node <- [from, tenant.server], do: cidr(tenant, node)

        worlds =
          for reader <- [from, tenant.server] do
            assert :ok = perform_job(RenderWorker, %{"node_id" => reader})
            world = Store.latest_world(reader).rendered

            Enum.any?(world["filters"], fn
              %{"src" => ^src, "dst" => ^dst, "ports" => ports} -> port in ports
              %{"src" => ^src, "dst" => ^dst, "port_ranges" => ranges} -> [port, port] in ranges
              _other -> false
            end)
          end

        check =
          "/networks/#{tenant.network}/check?from=#{from}&to=#{tenant.server}&port=#{port}&proto=tcp"

        told =
          case call!(tenant.credential, :get, check, 200) do
            %{"allowed" => true, "basis" => basis} -> "allowed, #{basis}"
            %{"allowed" => false, "reason" => reason} -> "refused, #{reason}"
          end

        map = call!(tenant.credential, :get, "/networks/#{tenant.network}/map", 200)

        drawn =
          Enum.any?(map["connections"], fn connection ->
            connection["source"] == from and connection["target"] == tenant.server and
              (port in (connection["ports"] || []) or
                 [port, port] in (connection["port_ranges"] || []))
          end)

        {worlds, told, drawn}
      end

      held = {[true, true], "allowed, platform_default", true}
      gone = {[false, false], "refused, grant_expired", false}

      assert seen.(one, old) == held
      assert seen.(two, old) == held
      assert leases_in(old) == Enum.sort(for t <- [one, two], do: {slug(t.network), "api"})
      assert Grants.default_paths_beside_the_gateway() == []

      new = move!(one)

      # The row is as it was, and is the old node's still.
      assert [%{node_id: ^old, service: %NodeService{port: ^port}, from: from, to: to}] =
               Grants.default_paths_beside_the_gateway()

      assert {from, to} == {cidr(one, old), cidr(one, one.server)}

      assert seen.(one, old) == gone
      assert seen.(one, new) == held
      # In the network it is still the gateway of, the old node has its path.
      assert seen.(two, old) == held

      # And the tenant's service is the new gateway's alone to lease. What the
      # old node is told of beside its own network's is what every node has a
      # path to: the listener of the gateway itself.
      platform = slug(Network.platform_id())

      assert leases_in(old) ==
               Enum.sort([
                 {slug(two.network), "api"},
                 {slug(one.network), "gateway"},
                 {platform, "gateway"}
               ])

      assert leases_in(new) == [{slug(one.network), "api"}]

      # The same of a network with no policy, whose World is of the first
      # shape.
      call!(one.credential, :delete, "/networks/#{one.network}/policy", 200)
      run_jobs()
      assert seen.(one, old) == gone
      assert seen.(one, new) == held

      # The report says which paths these are, and counts them.
      network = Repo.get!(Network, one.network)
      printed = capture_io(fn -> Release.policy_platform_machine_report() end)

      assert printed =~
               "network #{network.id} (#{network.slug}), tenant #{network.tenant_id}: the " <>
                 "default path #{from} -> #{to} api #{port} is held by node #{old}, which is " <>
                 "not the gateway here, and is not drawn"

      assert printed =~
               "; 1 default path to a service is held by a node that is not the gateway there"
    end
  end

  describe "a default path held by a node that was never a gateway" do
    # No door writes one: `Sixnet.Overlay.Grants.derive_platform_defaults/3`
    # names the gateway. A row that says otherwise, however it came to be
    # there, is drawn for nobody, and the report lists it.
    test "is drawn at neither end, and the report lists it", %{one: one} do
      port = 8443
      service = "/networks/#{one.network}/nodes/#{one.server}/services/#{port}"
      %{"id" => id} = call!(one.credential, :put, service, 200, %{kind: "api", approve: true})
      run_jobs()

      {:ok, _path} =
        ReachGrants.grant_default(actor(one.network), one.laptop, Repo.get!(NodeService, id))

      run_jobs()
      [src, dst] = for node <- [one.laptop, one.server], do: cidr(one, node)

      for reader <- [one.laptop, one.server] do
        assert :ok = perform_job(RenderWorker, %{"node_id" => reader})

        # The policy's own rule, `*` to every port, is what joins the two.
        refute Enum.any?(Store.latest_world(reader).rendered["filters"], fn filter ->
                 filter["src"] == src and filter["dst"] == dst and
                   filter["port_ranges"] not in [nil, @all]
               end)
      end

      call!(one.credential, :delete, "/networks/#{one.network}/policy", 200)
      run_jobs()

      check =
        "/networks/#{one.network}/check?from=#{one.laptop}&to=#{one.server}&port=#{port}&proto=tcp"

      assert %{"allowed" => false, "reason" => "grant_expired"} =
               call!(one.credential, :get, check, 200)

      laptop = one.laptop

      assert [%{node_id: ^laptop, service: %NodeService{id: ^id}, from: ^src, to: ^dst}] =
               Grants.default_paths_beside_the_gateway()

      printed = capture_io(fn -> Release.policy_platform_machine_report() end)

      assert printed =~
               "the default path #{src} -> #{dst} api #{port} is held by node #{laptop}, which"

      assert printed =~
               "; 1 default path to a service is held by a node that is not the gateway there"

      # A second one, and they are counted as more than one.
      other = "/networks/#{one.network}/nodes/#{one.server}/services/#{port + 1}"
      %{"id" => id} = call!(one.credential, :put, other, 200, %{kind: "api", approve: true})

      {:ok, _path} =
        ReachGrants.grant_default(actor(one.network), one.laptop, Repo.get!(NodeService, id))

      run_jobs()

      assert capture_io(fn -> Release.policy_platform_machine_report() end) =~
               "; 2 default paths to a service are held by a node that is not the gateway there"

      # A lapse of the claim the holder's place stands on takes neither out:
      # they are not drawn after the renewal either.
      printed = same_through_a_lapse!(one, &Release.policy_platform_machine_report/0)
      assert printed =~ "; 2 default paths to a service are held by a node that is not"
    end

    # The same at the other end: the service is on a device whose claim lapses.
    test "is listed while the claim on the service's own node has lapsed",
         %{one: one, old: old} do
      service = "/networks/#{one.network}/nodes/#{one.laptop}/services/8443"
      call!(one.credential, :put, service, 200, %{kind: "api", approve: true})
      run_jobs()
      move!(one)
      assert [%{node_id: ^old}] = Grants.default_paths_beside_the_gateway()

      printed = same_through_a_lapse!(one, &Release.policy_platform_machine_report/0)
      assert printed =~ "#{cidr(one, one.laptop)} api 8443 is held by node #{old}, which"
    end
  end

  describe "a tenant's own kind of service that only the gateway reaches" do
    # Its port is the gateway's alone: a rule from the gateway is given it,
    # and the gateway holds a path of its own to it. The node the gateway
    # moved away from has neither.
    test "is not reached by the node the gateway moved away from, by a rule or by the " <>
           "gateway's path",
         %{one: one, old: old} do
      call!(one.credential, :put, "/service-kinds/printer", 200, %{reach: "gateway"})
      service = "/networks/#{one.network}/nodes/#{one.server}/services/#{@door}"

      assert %{"kind" => "printer"} =
               call!(one.credential, :put, service, 200, %{kind: "printer", approve: true})

      policy!(one, old, %{acls: [rule("was", "*:#{@door}")]})
      run_jobs()

      {here, there} = at_both_ends(one, old, one.server)
      assert [@door, @door] in here and [@door, @door] in there
      assert asked(one, old, one.server) =~ "allowed, "

      new = move!(one)

      assert at_both_ends(one, old, one.server) == @nothing
      assert asked(one, old, one.server) == "refused, grant_expired"

      # The old node holds its path still. The report has nothing of it: only
      # the gateway's path to such a service is ever drawn, by any release.
      %{"id" => id} =
        call!(one.credential, :get, "/networks/#{one.network}/services", 200)["services"]
        |> Enum.find(&(&1["port"] == @door))

      assert Repo.get_by!(ReachGrant, service_id: id, grantee_node_id: old).status == :active
      assert Grants.default_paths_beside_the_gateway() == []

      # The gateway the network has now holds the path, and is not named by
      # the rule: `was` is the old node's address.
      assert asked(one, new, one.server) == "allowed, platform_default"
      {here, there} = at_both_ends(one, new, one.server)
      assert [@door, @door] in here and [@door, @door] in there
    end
  end

  describe "which node is a machine of the platform's" do
    # One query says it (`Sixnet.Overlay.NodeClaims.of_platform_machines/0`),
    # for the policy and for which listener is a network's gateway. Here a
    # node with a place in the network and an approved gateway listener is
    # put through each state, and the two say the same of it in each.
    test "is what makes a gateway listener the network's gateway, through every state here",
         %{one: one, old: old} do
      agree = fn node ->
        machine? = MapSet.member?(Policies.platform_machines_of(one.network), node)
        gateway = Grants.gateway_service(one.network)
        assert machine? == (not is_nil(gateway) and gateway.node_id == node)
        machine?
      end

      assert listener(one.network).status == :approved
      assert agree.(old)

      # Its claim ended, where it is stored.
      claim = from(claim in NodeClaim, where: claim.node_id == ^old)
      Repo.update_all(claim, set: [ended_at: DateTime.utc_now()])
      refute agree.(old)
      Repo.update_all(claim, set: [ended_at: nil])
      assert agree.(old)

      # Its machine no longer the platform's.
      machine =
        from(subject in Subject, where: subject.id in subquery(select(claim, [c], c.machine_id)))

      [home] = Repo.all(select(machine, [subject], subject.organization_id))
      assert home == Network.platform_id()
      Repo.update_all(machine, set: [organization_id: one.network])
      refute agree.(old)
      Repo.update_all(machine, set: [organization_id: home])
      assert agree.(old)

      # The listener on a tenant's own node, which no door lets through.
      Repo.update_all(
        from(service in NodeService, where: service.id == ^listener(one.network).id),
        set: [node_id: one.server]
      )

      refute agree.(one.server)
    end

    # A tenant writes neither half of the fact. The node is not one of its
    # nodes and the machine not one of its subjects, so each door that would
    # end the claim, move the machine, or end or change the place answers
    # that there is no such thing, and the node is the platform's machine in
    # the network as it was.
    test "is not changed by any door of the tenant's", %{one: one, old: old} do
      new = move!(one)
      network = one.network
      claim = Repo.one!(from(claim in NodeClaim, where: claim.node_id == ^old))
      machine = claim.machine_id

      held = fn ->
        {Policies.platform_machines_of(network), Repo.get!(Subject, machine).organization_id,
         Repo.all(from(claim in NodeClaim, where: claim.node_id == ^old)), place(one, old)}
      end

      before = held.()
      assert {MapSet.new([old, new]), Network.platform_id()} == {elem(before, 0), elem(before, 1)}

      doors = [
        {:put, "/networks/#{network}/subjects/#{machine}", %{kind: "machine", label: "box"}},
        {:post, "/networks/#{network}/subjects/#{machine}/enrollments", %{}},
        {:delete, "/networks/#{network}/subjects/#{machine}", %{}},
        {:put, "/networks/#{network}/nodes/#{old}/services/9999", %{kind: "service"}},
        {:put, "/networks/#{network}/nodes/#{old}/tags", %{tags: ["tag:edge"]}},
        {:delete, "/networks/#{network}/nodes/#{old}", %{}},
        {:put, "/nodes/#{old}/claim-expiry",
         %{expires_at: "2020-01-01T00:00:00Z", shorten: true}},
        {:delete, "/nodes/#{old}", %{}},
        {:put, "/networks/#{Network.platform_id()}/subjects/#{UUIDv7.generate()}",
         %{kind: "machine", label: "box"}}
      ]

      for {method, path, body} <- doors do
        assert call!(one.credential, method, path, 404, body) == %{"error" => "not_found"}
        assert held.() == before, "#{method} #{path} changed it"
      end
    end

    test "is every one of them with a place in the network, and none for the platform's own",
         %{one: one, two: two, old: old} do
      home = Network.platform_id()
      networks = [one.network, two.network, home]
      nodes = fn ids -> MapSet.new(ids) end

      assert Policies.platform_machines(networks) ==
               %{one.network => nodes.([old]), two.network => nodes.([old]), home => nodes.([])}

      new = move!(one)

      assert Policies.platform_machines(networks) ==
               %{
                 one.network => nodes.([old, new]),
                 two.network => nodes.([old]),
                 home => nodes.([])
               }

      # A place that has ended is no place.
      {:ok, _ended} = Grants.deactivate(actor(one.network), place(one, old), "moved")
      assert Policies.platform_machines_of(one.network) == nodes.([new])
    end
  end

  describe "the report of what the rule takes away" do
    test "has no entry, and one line, where no move is part done", %{one: one, old: old} do
      policy!(one, old, %{
        acls: [rule("*", "*:*"), rule("*", "was:#{@door}"), rule("was", "*:22")]
      })

      assert Policies.platform_machine_report() == %{read: 2, organizations: [], unread: []}

      assert capture_io(fn -> Release.policy_platform_machine_report() end) ==
               "2 policies read: 0 lose a path at a machine of the platform's that is not " <>
                 "their gateway (0 paths), 0 lose a path from one (0 paths)\n"
    end

    test "lists what is lost at the machine and from it, each under its own heading, " <>
           "and writes nothing",
         %{one: one, old: old} do
      policy!(one, old, %{acls: [rule("*", "was:#{@door}"), rule("was", "*:22")]})
      move!(one)

      [at_old, at_laptop, at_server] =
        for node <- [old, one.laptop, one.server], do: cidr(one, node)

      before = written()
      report = Policies.platform_machine_report()
      network = one.network

      assert %{
               read: 2,
               unread: [],
               organizations: [
                 %{
                   network: %Network{id: ^network},
                   revision: 2,
                   machines: [%{node_id: ^old, cidr: ^at_old, dns_label: label}],
                   destinations: [
                     %{path: "$.acls[0].dst[0]", selector: "was", side: :dst, others: 0}
                   ],
                   sources: [%{path: "$.acls[1].src[0]", selector: "was", side: :src, others: 0}],
                   at_machine: at_machine,
                   from_machine: from_machine,
                   elsewhere: [],
                   opened: []
                 }
               ]
             } = report

      assert Enum.sort(at_machine) ==
               Enum.sort(
                 for from <- [at_laptop, at_server], do: {from, at_old, 6, {@door, @door}}
               )

      assert Enum.sort(from_machine) ==
               Enum.sort(for to <- [at_laptop, at_server], do: {at_old, to, 6, {22, 22}})

      %Network{slug: slug, tenant_id: tenant} = Repo.get!(Network, network)
      [first, second] = Enum.map(at_machine, &elem(&1, 0))
      [third, fourth] = Enum.map(from_machine, &elem(&1, 1))

      assert capture_io(fn -> Release.policy_platform_machine_report() end) == """
             network #{network} (#{slug}), tenant #{tenant}, policy revision 2
               the platform's machine here that is not the gateway: #{label} (#{at_old})
               loses at such a machine: 2 paths
                 $.acls[0].dst[0] "was", which names nothing else
                 #{first} -> #{at_old} tcp #{@door}
                 #{second} -> #{at_old} tcp #{@door}
               loses from such a machine: 2 paths
                 $.acls[1].src[0] "was", which names nothing else
                 #{at_old} -> #{third} tcp 22
                 #{at_old} -> #{fourth} tcp 22
             2 policies read: 1 lose a path at a machine of the platform's that is not their gateway (2 paths), 1 lose a path from one (2 paths)
             """

      assert written() == before
    end

    # `*` names no node, so what it loses has no entry above it.
    test "lists what `*` loses with no entry", %{one: one, old: old} do
      move!(one)

      assert %{
               organizations: [
                 %{destinations: [], sources: [], at_machine: at, from_machine: from} = entry
               ]
             } = Policies.platform_machine_report()

      at_old = cidr(one, old)
      assert at != [] and Enum.all?(at, &(elem(&1, 1) == at_old))
      assert from != [] and Enum.all?(from, &(elem(&1, 0) == at_old and elem(&1, 1) != at_old))
      assert entry.elsewhere == [] and entry.opened == []
    end

    # The other report is of the gateway alone, and says nothing of this.
    test "is not the gateway's report, which has nothing of the machine", %{one: one, old: old} do
      policy!(one, old, %{
        acls: [rule("*", "*:*"), rule("*", "was:#{@door}"), rule("was", "*:22")]
      })

      move!(one)

      assert [_one] = Policies.platform_machine_report().organizations
      assert Policies.gateway_report().organizations == []
    end

    # The rule only takes away, and only at such a machine or from one, so no
    # stored policy makes the report say either: the lines that say not to
    # deploy are printed from a report made by hand.
    test "prints a path the rule would open, or close elsewhere, as a FAULT, and counts both",
         %{one: one} do
      [opened, closed] =
        for port <- [1, 2], do: {cidr(one, one.laptop), cidr(one, one.server), 6, {port, port}}

      %Network{slug: slug, tenant_id: tenant} = network = Repo.get!(Network, one.network)

      report = %{
        read: 1,
        unread: [],
        organizations: [
          %{
            network: network,
            revision: 4,
            machines: [],
            destinations: [],
            sources: [],
            at_machine: [],
            from_machine: [],
            elsewhere: [closed],
            opened: [opened]
          }
        ]
      }

      path = "#{cidr(one, one.laptop)} -> #{cidr(one, one.server)} tcp"

      assert Release.policy_platform_machine_lines(report) == [
               "network #{network.id} (#{slug}), tenant #{tenant}, policy revision 4",
               "  FAULT: the rule would close #{path} 2, which is neither at such a machine " <>
                 "nor from one",
               "  FAULT: the rule would open #{path} 1",
               "1 policies read: 0 lose a path at a machine of the platform's that is not " <>
                 "their gateway (0 paths), 0 lose a path from one (0 paths), 2 FAULTS"
             ]
    end
  end

  # What a deploy or a move ends does not come back at a renewal, so the reports
  # of it read a lapsed device as there. A check of the same policy does not.
  describe "a device whose claim has lapsed" do
    setup %{one: one, old: old} do
      laptop = label(one, one.laptop)
      policy = %{acls: [rule(laptop, "was:#{@door}"), rule("was", "#{laptop}:22")]}
      policy!(one, old, policy)
      [at_old, at_laptop] = for node <- [old, one.laptop], do: cidr(one, node)

      %{
        to_old: "#{at_laptop} -> #{at_old} tcp #{@door}",
        from_old: "#{at_old} -> #{at_laptop} tcp 22"
      }
    end

    test "is in the gateway's report, with the path the rule took from it", ctx do
      printed = same_through_a_lapse!(ctx.one, &Release.policy_gateway_report/0)
      assert printed =~ "loses at the gateway: 1 paths"
      assert printed =~ ctx.to_old
    end

    test "is in the report of a move, with the path the move would take from it", ctx do
      printed = same_through_a_lapse!(ctx.one, &Release.gateway_move_report/0)
      assert printed =~ "would lose from the gateway's node: 1 paths"
      assert printed =~ ctx.from_old
    end

    test "is in the machine's report, with the paths the rule took from it at both ends", ctx do
      move!(ctx.one)
      printed = same_through_a_lapse!(ctx.one, &Release.policy_platform_machine_report/0)
      assert printed =~ "loses at such a machine: 1 paths"
      assert printed =~ ctx.to_old
      assert printed =~ "loses from such a machine: 1 paths"
      assert printed =~ ctx.from_old
    end

    # Its place has ended, and no renewal brings that back.
    test "is in no report once it is removed from the network", %{one: one} = ctx do
      reports = fn ->
        capture_io(fn ->
          Release.policy_gateway_report()
          Release.gateway_move_report()
          Release.policy_platform_machine_report()
        end)
      end

      assert claim_until!(one, one.laptop, :lapsed)
      assert reports.() =~ ctx.to_old
      assert reports.() =~ ctx.from_old

      call!(one.credential, :delete, "/networks/#{one.network}/nodes/#{one.laptop}", 200)
      refute reports.() =~ cidr(one, one.laptop)

      move!(one)
      refute reports.() =~ cidr(one, one.laptop)
    end

    test "is in none of what a check of the policy counts", %{one: one} do
      path = "/networks/#{one.network}/policy"
      %{"policy" => policy} = call!(one.credential, :get, path, 200)

      counted = fn ->
        body = %{policy: policy}
        call!(one.credential, :post, path <> "/validate", 200, body)["compiled_rules"]
      end

      assert counted.() == 1
      assert claim_until!(one, one.laptop, :lapsed)
      assert counted.() == 0
      refute claim_until!(one, one.laptop, :an_hour_from_now)
      assert counted.() == 1
    end
  end

  describe "the report of what a move of the gateway would take away" do
    # Asked before the move. No policy opens anything at the gateway, so a
    # move takes nothing there: an entry that names it as a destination opens
    # nothing before or after, and is listed because it goes on naming the old
    # node. What a move takes is what a rule from the gateway gave the node.
    test "says before the move what the move then takes, and writes nothing",
         %{one: one, old: old} do
      policy!(one, old, %{acls: [rule("*", "was:#{@door}"), rule("was", "*:#{@door}")]})

      [at_old, at_laptop, at_server] =
        for node <- [old, one.laptop, one.server], do: cidr(one, node)

      network = one.network
      before = written()

      # No move is part done, so the rule's own report has nothing to say.
      assert Policies.platform_machine_report() == %{read: 2, organizations: [], unread: []}

      assert %{
               read: 2,
               unread: [],
               organizations: [
                 %{
                   network: %Network{id: ^network},
                   revision: 2,
                   machines: [%{node_id: ^old, cidr: ^at_old, dns_label: label}],
                   destinations: [
                     %{path: "$.acls[0].dst[0]", selector: "was", side: :dst, others: 0}
                   ],
                   sources: [%{path: "$.acls[1].src[0]", selector: "was", side: :src, others: 0}],
                   at_machine: [],
                   from_machine: from,
                   elsewhere: [],
                   opened: []
                 }
               ]
             } = Policies.platform_machine_report(moved: true)

      assert Enum.sort(from) ==
               Enum.sort(for to <- [at_laptop, at_server], do: {at_old, to, 6, {@door, @door}})

      %Network{slug: slug, tenant_id: tenant} = Repo.get!(Network, network)
      [first, second] = Enum.map(from, &elem(&1, 1))

      assert capture_io(fn -> Release.gateway_move_report() end) == """
             network #{network} (#{slug}), tenant #{tenant}, policy revision 2
               the gateway's node here: #{label} (#{at_old})
               would lose at the gateway's node: 0 paths
                 $.acls[0].dst[0] "was", which names nothing else
               would lose from the gateway's node: 2 paths
                 $.acls[1].src[0] "was", which names nothing else
                 #{at_old} -> #{first} tcp #{@door}
                 #{at_old} -> #{second} tcp #{@door}
             2 policies read: 0 would lose a path at their gateway's node if the gateway moved from it (0 paths), 1 would lose a path from it (2 paths)
             """

      assert written() == before

      # The move takes what was listed, and the report has nothing more to
      # say of the network: the gateway it has now is named by no entry.
      for to <- [one.laptop, one.server] do
        assert at_both_ends(one, old, to) == @the_door
      end

      move!(one)

      for to <- [one.laptop, one.server] do
        assert at_both_ends(one, old, to) == @nothing
      end

      assert Policies.platform_machine_report(moved: true).organizations == []
    end

    # An earlier move's old node is a machine already, and has nothing more to
    # lose: the report is of the gateway the network has now, and of the
    # entries that name that.
    test "where an earlier move left its old node, is of the gateway the network has now",
         %{one: one, old: old} do
      new = move!(one)
      policy!(one, old, %{acls: [rule("was", "*:#{@door}"), rule(label(one, new), "*:22")]})
      at_new = cidr(one, new)

      assert %{
               organizations: [
                 %{
                   machines: [%{node_id: ^new, cidr: ^at_new}],
                   destinations: [],
                   sources: [%{path: "$.acls[1].src[0]", others: 0}],
                   at_machine: [],
                   from_machine: from,
                   elsewhere: [],
                   opened: []
                 }
               ]
             } = Policies.platform_machine_report(moved: true)

      assert Enum.sort(from) ==
               Enum.sort(
                 for to <- [one.laptop, one.server], do: {at_new, cidr(one, to), 6, {22, 22}}
               )
    end

    # A network whose listener is declared and not approved has no node
    # rendered until it is approved, and is rendered then with the rule from
    # its gateway: that is what a move would take. One with no listener has
    # no gateway to move.
    test "is of a network as it is next rendered, and says nothing of one with no gateway",
         %{one: one, two: two, old: old} do
      network = one.network

      # The server's door is the gateway's alone: a service of a kind the
      # tenant defined that only the gateway reaches. A rule from the gateway
      # is given such a port once the listener is approved, and as the
      # listener is stored below, declared, it is not: the path to the server
      # is there only in the network as it is next rendered.
      call!(one.credential, :put, "/service-kinds/printer", 200, %{reach: "gateway"})
      service = "/networks/#{network}/nodes/#{one.server}/services/#{@door}"

      assert %{"kind" => "printer"} =
               call!(one.credential, :put, service, 200, %{kind: "printer", approve: true})

      for tenant <- [one, two] do
        policy!(tenant, old, %{acls: [rule("was", "*:#{@door}")]})
      end

      Repo.update_all(
        from(service in NodeService,
          where: service.organization_id == ^one.network and service.kind == :gateway
        ),
        set: [status: :declared]
      )

      :ok = remove!(two.network)

      [at_old, at_server] = for node <- [old, one.server], do: cidr(one, node)

      assert %{
               read: 2,
               organizations: [
                 %{network: %Network{id: ^network}, from_machine: [_one, _two] = from}
               ]
             } = Policies.platform_machine_report(moved: true)

      assert {at_old, at_server, 6, {@door, @door}} in from
    end

    # A move only takes away, and only from the gateway's node, so no stored
    # policy makes the report say otherwise: the lines are printed from a
    # report made by hand.
    test "prints a path the move would open, or close elsewhere, as a FAULT", %{one: one} do
      [opened, closed] =
        for port <- [1, 2], do: {cidr(one, one.laptop), cidr(one, one.server), 6, {port, port}}

      %Network{slug: slug, tenant_id: tenant} = network = Repo.get!(Network, one.network)

      report = %{
        read: 1,
        unread: [],
        organizations: [
          %{
            network: network,
            revision: 4,
            machines: [],
            destinations: [],
            sources: [],
            at_machine: [],
            from_machine: [],
            elsewhere: [closed],
            opened: [opened]
          }
        ]
      }

      path = "#{cidr(one, one.laptop)} -> #{cidr(one, one.server)} tcp"

      assert Release.policy_platform_machine_lines(report, [], true) == [
               "network #{network.id} (#{slug}), tenant #{tenant}, policy revision 4",
               "  FAULT: the move would close #{path} 2, which is neither at the gateway's " <>
                 "node nor from it",
               "  FAULT: the move would open #{path} 1",
               "1 policies read: 0 would lose a path at their gateway's node if the gateway " <>
                 "moved from it (0 paths), 0 would lose a path from it (0 paths), 2 FAULTS"
             ]
    end
  end

  # Everything a report might have written if it wrote.
  defp written do
    for table <- [NetworkPolicyEvent, WorldRevision, NodeConfigRevision, Oban.Job],
        do: Repo.aggregate(table, :count)
  end
end
