defmodule SixnetWeb.Api.SharedDeviceTest do
  @moduledoc """
  One device in two tenants (`POST /overlay/enroll/attach`): over HTTP as each
  tenant, as the device and as the head, with the jobs run by hand.

  Neither tenant is special. `one` enrolled the laptop and `two` attached it,
  and every test that could care which is which is run both ways.
  """

  # Not async, for the reason `Sixnet.Overlay.NodeLedgerTest` is not: these
  # revoke nodes that have keys.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureIO, only: [capture_io: 1]
  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.LinkSweepWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias SixnetWeb.OverlayRouter

  setup do
    # The installation's own, which is what the platform's gateway is given.
    previous = Application.get_env(:sixnet, :login_origin)
    Application.put_env(:sixnet, :login_origin, "https://installation.example")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:sixnet, :login_origin, previous),
        else: Application.delete_env(:sixnet, :login_origin)
    end)

    %{node: gateway} = platform!()
    watch_head()
    one = tenant!("https://one.example")
    two = tenant!("https://two.example")
    laptop = join_laptop!(one)
    %{one: one, two: two, laptop: laptop, gateway: gateway.id}
  end

  ## Two tenants and a laptop

  # A tenant with two networks, a person in both, and a server of its own in
  # the first.
  defp tenant!(origin) do
    {:ok, tenant, credential} =
      Tenants.create("tenant-#{System.unique_integer([:positive])}", login_origin: origin)

    [first, second] = [network!(credential), network!(credential)]
    person = member!(credential, first)
    call!(credential, :put, "/networks/#{second}/members/#{person}", 200)
    server = machine_node!(credential, first)

    %{
      id: tenant.id,
      origin: origin,
      credential: credential,
      networks: [first, second],
      person: person,
      server: server
    }
  end

  defp mint!(tenant, person \\ nil, label \\ "laptop") do
    path = "/networks/#{hd(tenant.networks)}/members/#{person || tenant.person}/enrollments"
    %{"enrollment" => material} = call!(tenant.credential, :post, path, 201, %{label: label})
    material
  end

  defp join_laptop!(tenant) do
    material = mint!(tenant, nil, "first laptop")
    laptop = register!(material)
    run_jobs()

    assert {200, %{"node_credential" => credential}} =
             as_device(Map.put(laptop, :credential, nil), :post, "/overlay/enroll/exchange", %{
               enrollment_id: material["enrollment_id"],
               nonce: material["nonce"]
             })

    Map.merge(laptop, %{credential: credential, material: material})
  end

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  # Every call the control plane makes to the head is sent to the test.
  defp watch_head do
    test = self()

    Req.Test.stub(Sixnet.Overlay.Head.Client, fn conn ->
      send(test, {:head, conn.method, conn.request_path, conn.query_string})

      if conn.method == "POST" and conn.request_path == "/api/v1/preauthkey" do
        ordinal = System.unique_integer([:positive, :monotonic])
        key = %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
        Req.Test.json(conn, %{"preAuthKey" => key})
      else
        Plug.Conn.send_resp(conn, 200, "{}")
      end
    end)
  end

  defp head_calls(calls \\ []) do
    receive do
      {:head, method, path, query} -> head_calls([{method, path, query} | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end

  # One call from the device, as the gateway forwards it.
  defp as_device(laptop, method, path, body) do
    grant =
      Repo.one!(
        from(g in NodeGrant,
          where: g.node_id == ^laptop.id,
          order_by: [asc: g.status != :active, asc: g.inserted_at],
          limit: 1
        )
      )

    conn =
      Plug.Test.conn(method, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header(
        "x-overlay-peer",
        grant |> Repo.preload(:organization) |> grant_address_string()
      )
      |> put_req_header("x-node-capver", "2")

    conn =
      if laptop.credential,
        do: put_req_header(conn, "authorization", "Bearer " <> laptop.credential),
        else: conn

    conn = OverlayRouter.call(conn, OverlayRouter.init([]))
    {conn.status, if(conn.resp_body != "", do: Jason.decode!(conn.resp_body))}
  end

  defp attach(laptop, material),
    do:
      as_device(
        laptop,
        :post,
        "/overlay/enroll/attach",
        Map.take(material, ~w(enrollment_id nonce))
      )

  defp attach!(ctx) do
    material = mint!(ctx.two, nil, "work laptop")
    assert {200, _attached} = attach(ctx.laptop, material)
    run_jobs()
    material
  end

  ## What each sees

  defp read(tenant, path, status \\ 200),
    do: call!(tenant.credential, :get, "/networks/#{hd(tenant.networks)}" <> path, status)

  defp addresses(tenant, laptop) do
    for network <- tenant.networks,
        %{"nodes" => nodes} = call!(tenant.credential, :get, "/networks/#{network}/nodes", 200),
        %{"node_id" => id, "address" => "fd06:" <> _ = address} <- nodes,
        id == laptop.id,
        do: address
  end

  defp head_world(laptop), do: as_head(:get, "/world/#{laptop.head_node_id}")

  defp prefix(tenant, network) do
    %{"prefix" => prefix} = call!(tenant.credential, :get, "/networks/#{network}", 200)
    written_before(prefix)
  end

  # What every address in an organization's /80 starts with, as it is written.
  # Organizations share a /64, so the first one of a /64, whose fifth hextet is
  # zero, is told from the others by the `::` that zero is written as.
  defp written_before(prefix) do
    start = String.trim_trailing(prefix, "::/80")
    if length(String.split(start, ":")) == 5, do: start <> ":", else: start <> "::"
  end

  # Everything that names a tenant or something of its: what must not be in an
  # answer to another.
  defp marks(tenant) do
    networks =
      for network <- tenant.networks do
        %{"slug" => slug} = call!(tenant.credential, :get, "/networks/#{network}", 200)
        [network, slug, prefix(tenant, network)]
      end

    claims = Repo.all(from(c in NodeClaim, where: c.tenant_id == ^tenant.id, select: c.id))
    List.flatten([networks, claims, tenant.id, tenant.person, tenant.server, tenant.origin])
  end

  defp refute_leaks(answer, marks) do
    text = if is_binary(answer), do: answer, else: Jason.encode!(answer)

    for mark <- marks do
      refute text =~ ~r/#{Regex.escape(mark)}(?![0-9])/, "it names #{mark}: #{text}"
    end
  end

  defp live_claims(laptop) do
    Repo.all(
      from(c in NodeClaim,
        where: c.node_id == ^laptop.id and is_nil(c.ended_at),
        order_by: c.claimed_at,
        select: c.tenant_id
      )
    )
  end

  defp status(laptop), do: Repo.get!(Node, laptop.id).status

  defp events(laptop),
    do: Repo.aggregate(from(e in NodeEvent, where: e.node_id == ^laptop.id), :count)

  defp revoke!(tenant, laptop, network \\ nil) do
    path = "/networks/#{network || hd(tenant.networks)}/nodes/#{laptop.id}"
    call!(tenant.credential, :delete, path, 200)
  end

  describe "a device brings a second tenant's enrolment" do
    test "and keeps one key and one credential, with the addresses of both", ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      before = addresses(one, laptop)
      assert length(before) == 2
      key = Repo.one!(from(k in NodeKey, where: k.node_id == ^laptop.id))
      node = Repo.get!(Node, laptop.id)
      nodes = Repo.aggregate(Node, :count)
      material = mint!(two, nil, "work laptop")
      [network, _other] = two.networks
      _minting = head_calls()

      assert attach(laptop, material) ==
               {200, %{"node_id" => laptop.id, "network_id" => network}}

      # The head hears one thing: the key nobody will register with is void.
      %{preauth_key_id: spent} = enrollment = Repo.get!(Enrollment, material["enrollment_id"])
      assert head_calls() == [{"DELETE", "/api/v1/preauthkey", "id=#{spent}"}]
      assert {enrollment.state, enrollment.node_id} == {:exchanged, laptop.id}

      run_jobs()
      assert addresses(one, laptop) == before
      assert [_, _] = added = addresses(two, laptop)
      assert Enum.sort(head_world(laptop)["addresses"]) == Enum.sort(before ++ added)

      assert Repo.aggregate(Node, :count) == nodes

      assert Repo.one!(from(k in NodeKey, where: k.node_id == ^laptop.id)).node_key ==
               key.node_key

      now = Repo.get!(Node, laptop.id)
      assert now.node_credential_hash == node.node_credential_hash
      assert now.head_node_id == node.head_node_id
      assert {204, nil} = as_device(laptop, :post, "/overlay/self/presence", %{version: "1.0.0"})
    end

    test "and each tenant has it as its own", ctx do
      attach!(ctx)

      for {tenant, name} <- [{ctx.one, "first-laptop"}, {ctx.two, "work-laptop"}] do
        node = read(tenant, "/nodes/#{ctx.laptop.id}")
        assert %{"name" => called, "status" => "active"} = node
        assert String.starts_with?(called, name)
        assert Jason.encode!(node) =~ tenant.person
      end
    end

    # A tenant that judges a device by when it joined must not take one it was
    # given today for one that joined when the other tenant enrolled it.
    test "and each tenant is told when it came to have it, not when the other did", ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      when_one = registered_at(one, laptop)
      assert when_one == claimed_at(one, laptop)

      # The node's id says when it first registered, and only the tenant that
      # enrolled it then may read its own time as that. The id and the claim
      # each read the clock for themselves, so the two can be a moment apart
      # in either order.
      {:ok, <<ms::48, _rest::bits>>} = Ecto.UUID.dump(laptop.id)
      first = DateTime.from_unix!(ms, :millisecond)
      assert DateTime.diff(when_one, first, :millisecond) in -1_000..5_000

      Process.sleep(5)
      attach!(ctx)
      when_two = registered_at(two, laptop)
      assert when_two == claimed_at(two, laptop)
      assert DateTime.compare(when_two, when_one) == :gt
      assert registered_at(one, laptop) == when_one

      for tenant <- [one, two],
          %{"nodes" => nodes} = read(tenant, "/nodes"),
          %{"node_id" => id} = node <- nodes do
        assert Map.has_key?(node, "registered_at")
        # The gateway is in the network, and is nobody's there to date.
        assert is_nil(node["registered_at"]) == (id == ctx.gateway)
      end

      # Let go of and given again, it is as new as the giving.
      revoke!(two, laptop)
      Process.sleep(5)
      attach!(ctx)
      assert DateTime.compare(registered_at(two, laptop), when_two) == :gt
      assert registered_at(one, laptop) == when_one
    end

    # A tenant that lets a device go by the enrolment that gave it lets go of
    # that claim alone, so it has to be told which enrolment that was.
    test "and each tenant is told the enrolment that made its claim, and no other's", ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      first = claim_enrollment(one, laptop)
      assert is_binary(first)
      assert read(one, "/nodes/#{laptop.id}")["enrollment_id"] == first

      material = mint!(two)
      assert {200, _answer} = attach(laptop, material)
      run_jobs()
      assert read(two, "/nodes/#{laptop.id}")["enrollment_id"] == material["enrollment_id"]
      assert read(one, "/nodes/#{laptop.id}")["enrollment_id"] == first

      for tenant <- [one, two],
          %{"nodes" => nodes} = read(tenant, "/nodes"),
          %{"node_id" => id} = node <- nodes do
        assert Map.has_key?(node, "enrollment_id")
        # Nobody enrolled the gateway, so no enrolment names its place there.
        if id == ctx.gateway, do: assert(is_nil(node["enrollment_id"]))
        if id == laptop.id, do: assert(is_binary(node["enrollment_id"]))
      end

      # Let go of and given again, it is the enrolment of the giving: taking
      # the old one back then ends nothing.
      revoke!(two, laptop)
      again = mint!(two)
      assert {200, _answer} = attach(laptop, again)
      run_jobs()
      assert read(two, "/nodes/#{laptop.id}")["enrollment_id"] == again["enrollment_id"]

      assert %{"status" => "revoked"} =
               call!(two.credential, :delete, "/enrollments/#{material["enrollment_id"]}", 200)

      assert read(two, "/nodes/#{laptop.id}")["enrollment_id"] == again["enrollment_id"]

      assert %{"status" => "revoked"} =
               call!(two.credential, :delete, "/enrollments/#{again["enrollment_id"]}", 200)

      read(two, "/nodes/#{laptop.id}", 404)
      assert read(one, "/nodes/#{laptop.id}")["enrollment_id"] == first
    end

    defp claim_enrollment(tenant, laptop) do
      Repo.one!(
        from(c in NodeClaim,
          where: c.node_id == ^laptop.id and c.tenant_id == ^tenant.id and is_nil(c.ended_at),
          select: c.enrollment_id
        )
      )
    end

    defp registered_at(tenant, laptop) do
      %{"registered_at" => at} = read(tenant, "/nodes/#{laptop.id}")
      {:ok, at, 0} = DateTime.from_iso8601(at)
      at
    end

    defp claimed_at(tenant, laptop) do
      Repo.one!(
        from(c in NodeClaim,
          where: c.node_id == ^laptop.id and c.tenant_id == ^tenant.id and is_nil(c.ended_at),
          select: c.claimed_at
        )
      )
    end

    test "again after a lost answer, with the same answer and no change", ctx do
      material = mint!(ctx.two)
      assert {200, answer} = attach(ctx.laptop, material)
      events = events(ctx.laptop)
      _first = head_calls()

      assert {200, ^answer} = attach(ctx.laptop, material)
      run_jobs()
      assert {200, ^answer} = attach(ctx.laptop, material)
      assert events(ctx.laptop) == events
      assert live_claims(ctx.laptop) == [ctx.one.id, ctx.two.id]
      assert head_calls() == []
    end

    test "for a machine as well as for a person", ctx do
      [network, _other] = ctx.two.networks
      machine = machine!(ctx.two.credential, network)

      %{"enrollment" => material} =
        call!(
          ctx.two.credential,
          :post,
          "/networks/#{network}/subjects/#{machine}/enrollments",
          201
        )

      assert {200, %{"network_id" => ^network}} = attach(ctx.laptop, material)
      run_jobs()
      assert [_one] = addresses(ctx.two, ctx.laptop)
      assert Jason.encode!(read(ctx.two, "/nodes/#{ctx.laptop.id}")) =~ machine
    end

    test "and the third tenant's after that", ctx do
      attach!(ctx)
      three = tenant!("https://three.example")
      attach!(%{ctx | two: three})
      assert live_claims(ctx.laptop) == [ctx.one.id, ctx.two.id, three.id]
      assert length(head_world(ctx.laptop)["addresses"]) == 6
    end
  end

  describe "refused, and nothing changes:" do
    defp assert_refused(ctx, laptop, material, {status, error}) do
      claims = Repo.aggregate(NodeClaim, :count)
      events = events(laptop)

      capture_log(fn ->
        assert {^status, %{"error" => ^error}} = attach(laptop, material)
      end)

      run_jobs()
      assert Repo.aggregate(NodeClaim, :count) == claims
      assert events(laptop) == events
      assert addresses(ctx.two, laptop) == []
    end

    test "a wrong nonce, no such enrolment, and a body that is neither", ctx do
      material = mint!(ctx.two)
      wrong = %{material | "nonce" => mint!(ctx.two)["nonce"]}
      assert_refused(ctx, ctx.laptop, wrong, {403, "refused"})

      unknown = %{material | "enrollment_id" => UUIDv7.generate()}
      assert_refused(ctx, ctx.laptop, unknown, {403, "refused"})

      for body <- [%{}, %{"nonce" => "x"}, %{"enrollment_id" => "x", "nonce" => "y"}],
          do: assert({422, %{"error" => "invalid_request"}} = attach(ctx.laptop, body))
    end

    test "the nonce without the device's credential, or with another's", ctx do
      material = mint!(ctx.two)
      other = join_laptop!(ctx.one)

      for credential <- [nil, "wrong", other.credential] do
        capture_log(fn ->
          assert {401, _error} = attach(%{ctx.laptop | credential: credential}, material)
        end)
      end

      assert live_claims(ctx.laptop) == [ctx.one.id]
      assert Repo.get!(Enrollment, material["enrollment_id"]).state == :issued
    end

    test "an enrolment that has expired", ctx do
      material = mint!(ctx.two)
      past = DateTime.add(DateTime.utc_now(), -60)

      Repo.update_all(
        from(e in Enrollment, where: e.id == ^material["enrollment_id"]),
        set: [preauth_expires_at: past]
      )

      assert_refused(ctx, ctx.laptop, material, {403, "refused"})
    end

    test "one whose person has left, or been removed", ctx do
      [network, other] = ctx.two.networks
      left = mint!(ctx.two)

      for id <- [network, other],
          do: call!(ctx.two.credential, :delete, "/networks/#{id}/members/#{ctx.two.person}", 200)

      assert_refused(ctx, ctx.laptop, left, {403, "refused"})

      person = member!(ctx.two.credential, network)
      removed = mint!(ctx.two, person)
      call!(ctx.two.credential, :delete, "/people/#{person}", 200)
      assert_refused(ctx, ctx.laptop, removed, {403, "refused"})
    end

    test "one whose network has closed", ctx do
      [network, _other] = ctx.two.networks
      material = mint!(ctx.two)
      call!(ctx.two.credential, :put, "/networks/#{network}/closure", 200)
      assert_refused(ctx, ctx.laptop, material, {409, "organization_closed"})

      # The refusal spent nothing: it is the same enrolment when it opens.
      call!(ctx.two.credential, :delete, "/networks/#{network}/closure", 200)
      assert {200, _attached} = attach(ctx.laptop, material)
    end

    test "the tenant's own device again, for its owner or for somebody else", ctx do
      [network, _other] = ctx.one.networks
      somebody = member!(ctx.one.credential, network)

      for person <- [ctx.one.person, somebody] do
        material = mint!(ctx.one, person)
        assert_refused(ctx, ctx.laptop, material, {409, "already_claimed"})
      end

      # And the same once the second tenant has it.
      attach!(ctx)
      somebody = member!(ctx.two.credential, hd(ctx.two.networks))

      assert {409, %{"error" => "already_claimed"}} =
               attach(ctx.laptop, mint!(ctx.two, somebody))

      assert live_claims(ctx.laptop) == [ctx.one.id, ctx.two.id]
    end

    test "a nonce another device has used, which is told on", ctx do
      registered = mint!(ctx.two)
      register!(registered)
      run_jobs()
      assert_refused(ctx, ctx.laptop, registered, {403, "compromised"})
      assert Repo.get!(Enrollment, registered["enrollment_id"]).state == :compromised

      attached = mint!(ctx.two)
      assert {200, _} = attach(ctx.laptop, attached)
      thief = join_laptop!(ctx.one)
      capture_log(fn -> assert {403, %{"error" => "compromised"}} = attach(thief, attached) end)
      assert live_claims(thief) == [ctx.one.id]

      # The enrolment was spent already, so the event is the record of it.
      assert Repo.exists?(
               from(e in EnrollmentEvent,
                 where: e.enrollment_id == ^attached["enrollment_id"] and e.kind == "compromised"
               )
             )
    end

    test "a revoked device, at the door and under the lock", ctx do
      material = mint!(ctx.two)
      held = Repo.get!(Node, ctx.laptop.id)
      revoke!(ctx.one, ctx.laptop)

      capture_log(fn ->
        assert {status, _} = attach(ctx.laptop, material)
        assert status in [401, 403]
      end)

      # One that had passed the door when the revocation landed.
      request = %{enrollment_id: material["enrollment_id"], nonce: material["nonce"]}
      assert {:error, :refused} = Overlay.attach_node(held, request)
      assert live_claims(ctx.laptop) == []
      assert status(ctx.laptop) == :revoked
      assert Repo.get!(Enrollment, material["enrollment_id"]).state == :issued
    end

    test "an enrolment of the platform's, or of a computer's machine", ctx do
      computer = machine!(ctx.two.credential, hd(ctx.two.networks))
      Repo.update_all(from(s in Subject, where: s.id == ^computer), set: [computer_id: computer])
      gateway = Repo.get!(Node, ctx.gateway).machine_id

      for {network, machine} <- [
            {Network.platform_id(), gateway},
            {hd(ctx.two.networks), computer}
          ] do
        actor = Actor.system(:test, network_id: network)
        owner = %{machine_id: machine, nonce_hash: Credentials.hash(machine)}
        {:ok, minted} = Overlay.mint_enrollment(actor, owner)
        until = DateTime.add(DateTime.utc_now(), 600)
        {:ok, _issued} = Overlay.issue_enrollment(actor, minted, "pak-#{minted.id}", until)

        material = %{"enrollment_id" => minted.id, "nonce" => machine}
        assert_refused(ctx, ctx.laptop, material, {403, "refused"})
        assert Repo.get!(Enrollment, minted.id).state == :issued
      end

      assert live_claims(ctx.laptop) == [ctx.one.id]
    end

    test "the platform's gateway", ctx do
      material = mint!(ctx.two)
      request = %{enrollment_id: material["enrollment_id"], nonce: material["nonce"]}
      gateway = Repo.get!(Node, ctx.gateway)
      assert {:error, :refused} = Overlay.attach_node(gateway, request)
    end
  end

  describe "a device asks what an enrolment is for" do
    defp describe_it(laptop, material),
      do:
        as_device(
          laptop,
          :post,
          "/overlay/enroll/describe",
          Map.take(material, ~w(enrollment_id nonce))
        )

    test "and is told the network, in the control plane's words, and uses nothing", ctx do
      material = mint!(ctx.two)
      network = Repo.get!(Network, hd(ctx.two.networks))
      claims = Repo.aggregate(NodeClaim, :count)
      events = events(ctx.laptop)
      recorded = Repo.aggregate(EnrollmentEvent, :count)
      _ = head_calls()

      # Her own network first, then the other she belongs to, by name.
      [home, other] = for id <- ctx.two.networks, do: Repo.get!(Network, id)

      answer = %{
        "enrollment_id" => material["enrollment_id"],
        "network_id" => network.id,
        "network_name" => network.name,
        "network_slug" => network.slug,
        "person" => true,
        "networks" => [
          %{"id" => home.id, "name" => home.name, "slug" => home.slug},
          %{"id" => other.id, "name" => other.name, "slug" => other.slug}
        ]
      }

      # Tests log from `warning` up, and this is written at `info`.
      Logger.put_module_level(Sixnet.Overlay.EnrollmentFlow, :info)
      on_exit(fn -> Logger.delete_module_level(Sixnet.Overlay.EnrollmentFlow) end)

      log =
        capture_log([level: :info], fn ->
          assert {200, ^answer} = describe_it(ctx.laptop, material)
          assert {200, ^answer} = describe_it(ctx.laptop, material)
        end)

      Logger.delete_module_level(Sixnet.Overlay.EnrollmentFlow)

      # Each answer is on record, with who asked, and nothing secret.
      assert log =~ "overlay describe answered"
      assert log =~ material["enrollment_id"]
      assert log =~ ctx.laptop.id
      refute log =~ material["nonce"]
      run_jobs()

      # Nothing came of asking, twice.
      assert Repo.aggregate(NodeClaim, :count) == claims
      assert events(ctx.laptop) == events
      assert Repo.aggregate(EnrollmentEvent, :count) == recorded
      assert head_calls() == []
      assert live_claims(ctx.laptop) == [ctx.one.id]
      assert addresses(ctx.two, ctx.laptop) == []
      assert Repo.get!(Enrollment, material["enrollment_id"]).state == :issued

      # And the enrolment is as good as it was.
      assert {200, %{"network_id" => joined}} = attach(ctx.laptop, material)
      assert joined == network.id
    end

    # What it is told is what presenting the enrolment then does: an address
    # in each network named, and in no other.
    test "and is told every network the enrolment would put it in", ctx do
      material = mint!(ctx.two)
      assert {200, %{"networks" => named, "person" => true}} = describe_it(ctx.laptop, material)

      assert {200, _attached} = attach(ctx.laptop, material)
      run_jobs()

      granted =
        for network <- ctx.two.networks,
            %{"nodes" => nodes} =
              call!(ctx.two.credential, :get, "/networks/#{network}/nodes", 200),
            Enum.any?(nodes, &(&1["node_id"] == ctx.laptop.id and is_binary(&1["address"]))),
            do: network

      assert length(granted) == 2
      assert Enum.sort(Enum.map(named, & &1["id"])) == Enum.sort(granted)
      assert hd(named)["id"] == hd(ctx.two.networks)

      # Nothing of the tenant it is in already, nor the platform's own.
      refute Enum.any?(named, &(&1["id"] in ctx.one.networks))
      refute Enum.any?(named, &(&1["id"] == Network.platform_id()))
    end

    # One she joins later reaches the device too, which is why the answer
    # says the enrolment is a person's.
    test "and a network its person joins before it is presented is named as well", ctx do
      material = mint!(ctx.two)
      third = network!(ctx.two.credential)
      call!(ctx.two.credential, :put, "/networks/#{third}/members/#{ctx.two.person}", 200)

      assert {200, %{"networks" => named}} = describe_it(ctx.laptop, material)
      assert third in Enum.map(named, & &1["id"])
      assert length(named) == 3
    end

    test "and is told nothing without the nonce, or about no enrolment", ctx do
      material = mint!(ctx.two)
      wrong = %{material | "nonce" => mint!(ctx.two)["nonce"]}
      unknown = %{material | "enrollment_id" => UUIDv7.generate()}

      for body <- [wrong, unknown] do
        capture_log(fn ->
          assert {403, %{"error" => "refused"} = refusal} = describe_it(ctx.laptop, body)
          assert map_size(refusal) == 1
        end)
      end

      for body <- [%{}, %{"nonce" => "x"}, %{"enrollment_id" => "x", "nonce" => "y"}],
          do: assert({422, %{"error" => "invalid_request"}} = describe_it(ctx.laptop, body))

      assert Repo.get!(Enrollment, material["enrollment_id"]).state == :issued
    end

    test "and not with the nonce alone, or as another device, or once revoked", ctx do
      material = mint!(ctx.two)
      other = join_laptop!(ctx.one)

      for credential <- [nil, "wrong", other.credential] do
        capture_log(fn ->
          assert {401, _error} = describe_it(%{ctx.laptop | credential: credential}, material)
        end)
      end

      revoke!(ctx.one, ctx.laptop)

      capture_log(fn ->
        assert {status, body} = describe_it(ctx.laptop, material)
        assert status in [401, 403]
        refute is_map(body) and Map.has_key?(body, "network_name")
      end)
    end

    # An enrolment's string outlives its use. It is not a lasting key to what
    # its person belongs to: once the attach could not take it, asking about
    # it is answered as asking about nothing is, and writes nothing.
    defp refuse_described(laptop, material) do
      unknown = %{material | "enrollment_id" => UUIDv7.generate()}
      events = Repo.aggregate(EnrollmentEvent, :count)
      state = Repo.get!(Enrollment, material["enrollment_id"]).state

      capture_log(fn ->
        assert {403, refusal} = describe_it(laptop, material)
        assert {403, ^refusal} = describe_it(laptop, unknown)
        assert refusal == %{"error" => "refused"}
      end)

      assert Repo.aggregate(EnrollmentEvent, :count) == events
      assert Repo.get!(Enrollment, material["enrollment_id"]).state == state
    end

    test "and is told nothing of one another device has used, which is not told on", ctx do
      material = attach!(ctx)
      other = join_laptop!(ctx.one)

      # Her person has joined another network since it was used.
      third = network!(ctx.two.credential)
      call!(ctx.two.credential, :put, "/networks/#{third}/members/#{ctx.two.person}", 200)

      # Asking is not presenting: the enrolment stands until it is presented.
      refuse_described(other, material)
      refute Repo.get!(Enrollment, material["enrollment_id"]).state == :compromised

      capture_log(fn ->
        assert {403, %{"error" => "compromised"}} = attach(other, material)
      end)
    end

    test "nor of one it used itself, or one a device joined with", ctx do
      refuse_described(ctx.laptop, attach!(ctx))

      registered = mint!(ctx.two)
      register!(registered)
      run_jobs()
      refuse_described(ctx.laptop, registered)
    end

    test "nor of one that has expired", ctx do
      material = mint!(ctx.two)
      assert {200, _described} = describe_it(ctx.laptop, material)

      Repo.update_all(
        from(e in Enrollment, where: e.id == ^material["enrollment_id"]),
        set: [preauth_expires_at: DateTime.add(DateTime.utc_now(), -1)]
      )

      refuse_described(ctx.laptop, material)
    end

    # For a person's and a machine's alike, as the attach answers them.
    test "and that the network is closed, while it is, and the same as before once it reopens",
         ctx do
      [network, _other] = ctx.two.networks
      machine = machine!(ctx.two.credential, network)
      path = "/networks/#{network}/subjects/#{machine}/enrollments"
      %{"enrollment" => machines} = call!(ctx.two.credential, :post, path, 201, %{})
      persons = mint!(ctx.two)
      spent = attach!(ctx)
      other = join_laptop!(ctx.one)

      described =
        for material <- [persons, machines] do
          assert {200, answer} = describe_it(other, material)
          assert answer["network_id"] == network
          answer
        end

      assert Enum.map(described, & &1["person"]) == [true, false]
      recorded = Repo.aggregate(EnrollmentEvent, :count)
      call!(ctx.two.credential, :put, "/networks/#{network}/closure", 200)

      for material <- [persons, machines] do
        # With one key: neither the network's name nor its person's others.
        assert {409, refusal} = describe_it(other, material)
        assert refusal == %{"error" => "organization_closed"}
        assert {409, ^refusal} = attach(other, material)

        # Only for whoever has the nonce.
        capture_log(fn ->
          assert {403, %{"error" => "refused"}} =
                   describe_it(other, %{material | "nonce" => "wrong"})
        end)
      end

      # One that can be presented by nobody is refused as it is in an open one.
      refuse_described(other, spent)
      assert Repo.aggregate(EnrollmentEvent, :count) == recorded

      call!(ctx.two.credential, :delete, "/networks/#{network}/closure", 200)

      assert for(material <- [persons, machines], do: describe_it(other, material)) ==
               Enum.map(described, &{200, &1})

      assert {200, %{"network_id" => ^network}} = attach(other, persons)
    end

    test "nor of the platform's, or of a computer's machine's", ctx do
      computer = machine!(ctx.two.credential, hd(ctx.two.networks))
      Repo.update_all(from(s in Subject, where: s.id == ^computer), set: [computer_id: computer])
      gateway = Repo.get!(Node, ctx.gateway).machine_id

      for {network, machine} <- [
            {Network.platform_id(), gateway},
            {hd(ctx.two.networks), computer}
          ] do
        actor = Actor.system(:test, network_id: network)
        owner = %{machine_id: machine, nonce_hash: Credentials.hash(machine)}
        {:ok, minted} = Overlay.mint_enrollment(actor, owner)
        until = DateTime.add(DateTime.utc_now(), 600)
        {:ok, _issued} = Overlay.issue_enrollment(actor, minted, "pak-#{minted.id}", until)

        refuse_described(ctx.laptop, %{"enrollment_id" => minted.id, "nonce" => machine})
      end
    end
  end

  test "an attached enrolment's key no longer joins anything", ctx do
    material = attach!(ctx)
    "hskey-auth-" <> ordinal = material["preauth_key"]
    nodes = Repo.aggregate(Node, :count)

    conn =
      build_conn()
      |> put_req_header(
        "authorization",
        "Bearer " <> Application.get_env(:sixnet, Sixnet.Overlay)[:head_shared_secret]
      )
      |> put_req_header("content-type", "application/json")

    capture_log(fn ->
      conn =
        post(
          conn,
          "/overlay/head/register",
          Jason.encode!(%{
            preauth_key_id: "pak-" <> ordinal,
            node_key: "nodekey:thief",
            machine_key: "mkey:thief",
            head_node_id: "hn-thief"
          })
        )

      assert conn.status in [403, 409, 410]
    end)

    assert Repo.aggregate(Node, :count) == nodes
    refute Repo.get_by(Node, head_node_id: "hn-thief")
  end

  describe "neither tenant is shown the other" do
    # Paths in both, so that there are filters, services and refusals to hide.
    setup ctx do
      attach!(ctx)

      for tenant <- [ctx.one, ctx.two] do
        [network, _other] = tenant.networks
        service = service!(tenant.credential, network, ctx.laptop.id, 8080)

        call!(tenant.credential, :post, "/networks/#{network}/reach", 201, %{
          node_id: tenant.server,
          service_id: service,
          expires_at: in_an_hour()
        })

        place = fn node ->
          NodeGrant
          |> Repo.get_by!(node_id: node, organization_id: network)
          |> Repo.preload(:organization)
        end

        reach_refusal_fixture(
          Repo.get!(Node, ctx.laptop.id),
          place.(tenant.server),
          place.(ctx.laptop.id),
          port: 22
        )
      end

      run_jobs()

      # The device reports its connections to both tenants' peers in one go.
      peers =
        for tenant <- [ctx.one, ctx.two],
            %{"address" => address} <- [read(tenant, "/nodes/#{tenant.server}")],
            do: %{address: address, path: :direct, via: "192.0.2.7:41641"}

      presence_fixture(Repo.get!(Node, ctx.laptop.id), %{
        network_report_version: 1,
        peer_paths: peers,
        addresses: head_world(ctx.laptop)["addresses"]
      })

      :ok
    end

    defp both_ways(ctx), do: [{ctx.one, ctx.two}, {ctx.two, ctx.one}]

    test "in any read of any of its networks", ctx do
      %{laptop: laptop} = ctx

      for {tenant, other} <- both_ways(ctx) do
        marks = marks(other)

        for network <- tenant.networks,
            path <- [
              "",
              "/nodes",
              "/nodes/#{laptop.id}",
              "/nodes/#{laptop.id}/world",
              "/services",
              "/services?node_id=#{laptop.id}",
              "/reach",
              "/refusals",
              "/exits",
              "/map",
              "/health",
              "/traffic?machine=#{laptop.id}&window=1h&top=5",
              "/check?from=#{tenant.server}&to=#{laptop.id}&port=8080",
              "/check?from=#{laptop.id}&to=#{other.server}&port=8080"
            ] do
          answer =
            call(
              tenant.credential,
              :get,
              "/networks/#{network}#{path}",
              %{},
              acting(tenant.person)
            )

          # The last names the other's server in the question.
          asked = if path =~ other.server, do: [other.server], else: []
          assert answer.status == 200, path <> answer.resp_body
          refute_leaks(answer.resp_body, marks -- asked)
        end
      end
    end

    test "in its world, which is whole all the same", ctx do
      %{laptop: laptop} = ctx
      whole = head_world(laptop)

      for {tenant, _other} <- both_ways(ctx) do
        %{
          "world" => %{"rendered" => world, "renderer_version" => version},
          "config" => %{"rendered" => config}
        } = read(tenant, "/nodes/#{laptop.id}/world")

        prefixes = Enum.map(tenant.networks, &prefix(tenant, &1))
        ours = fn address -> Enum.any?(prefixes, &String.starts_with?(address, &1)) end

        assert Enum.sort(world["addresses"]) == Enum.sort(addresses(tenant, laptop))

        # Its own rules, each as the head has it. They are read in the one
        # shape, of ranges, whichever the World was written in: that follows
        # whether any network the device is in has a policy, the other
        # tenant's among them.
        ranged = Sixnet.Overlay.Render.ranged(whole)
        assert world["filters"] == Enum.filter(ranged["filters"], &ours.(&1["src"]))
        assert Enum.any?(world["filters"], &([8080, 8080] in &1["port_ranges"]))
        assert Enum.any?(whole["filters"], &(8080 in &1["ports"]))
        # And under the version that shape is, where it is said beside the
        # World as in it.
        assert {version, world["renderer_version"]} == {2, 2}
        assert Enum.sort(Enum.map(config["grants"], & &1["org_id"])) == Enum.sort(tenant.networks)
        assert [%{"port" => 8080}] = config["services"]
      end

      assert length(whole["addresses"]) == 4
    end

    test "in the gateway each of its places names, which is its own network's", ctx do
      %{laptop: laptop} = ctx

      gateway_in = fn network ->
        %{node_id: gateway} = Sixnet.Overlay.Grants.gateway_service(network)

        NodeGrant
        |> Repo.get_by!(node_id: gateway, organization_id: network)
        |> Repo.preload(:organization)
        |> Sixnet.Overlay.Render.address()
      end

      # The device's own document names a gateway on each of its four places,
      # each network's own, and no two the same.
      assert {200, whole} = as_device(laptop, :get, "/overlay/self/config", %{})
      named = Map.new(whole["grants"], &{&1["org_id"], &1["gateway_address"]})

      assert named == Map.new(ctx.one.networks ++ ctx.two.networks, &{&1, gateway_in.(&1)})
      assert named |> Map.values() |> Enum.uniq() |> length() == 4
      assert whole["gateway"]["address"] in Map.values(named)

      for {tenant, other} <- both_ways(ctx) do
        %{"config" => %{"rendered" => config}} = read(tenant, "/nodes/#{laptop.id}/world")

        # Its own networks' gateways, on its own places.
        assert Map.new(config["grants"], &{&1["org_id"], &1["gateway_address"]}) ==
                 Map.take(named, tenant.networks)

        # And nowhere in what it is shown, the address of a gateway of the
        # other's: not on a place, and not as the one gateway of the document.
        for network <- other.networks do
          refute_leaks(config, [named[network]])
        end
      end
    end

    # A node is written no config while a network it has a place of its own
    # in has no gateway, so no document a node holds has a place of its own
    # without `gateway_address`. A network whose gateway has gone is named
    # as it was last written, as `gateway` is, until there is one again.
    test "in the gateway a place names while the other tenant's network waits for one", ctx do
      %{laptop: laptop, one: one, two: two} = ctx

      document = fn ->
        assert {200, whole} = as_device(laptop, :get, "/overlay/self/config", %{})
        whole
      end

      named = fn config -> Map.new(config["grants"], &{&1["org_id"], &1["gateway_address"]}) end
      outcome = fn -> Repo.get!(Sixnet.Overlay.RenderMark, laptop.id).outcome end

      gateway! = fn tenant, status ->
        Repo.update_all(
          from(service in NodeService,
            where: service.organization_id in ^tenant.networks and service.kind == :gateway
          ),
          set: [status: status]
        )

        for network <- tenant.networks,
            do: {:ok, _jobs} = Sixnet.Overlay.RenderWorker.enqueue_organization(network)

        run_jobs()
      end

      whole = document.()
      assert outcome.() == :rendered

      assert whole |> named.() |> Map.keys() |> Enum.sort() ==
               Enum.sort(one.networks ++ two.networks)

      assert Enum.all?(whole["grants"], &is_binary(&1["gateway_address"]))

      # The second tenant's gateways go. The device waits and is written no
      # config: every place names a gateway still, where it was.
      gateway!.(two, :declared)
      assert outcome.() == :awaiting_gateway
      assert document.() == whole

      # The first tenant is shown its own two, and no address of the other's
      # gateways, gone or not.
      %{"config" => %{"rendered" => config}} = read(one, "/nodes/#{laptop.id}/world")
      assert named.(config) == Map.take(named.(whole), one.networks)
      refute_leaks(config, for(network <- two.networks, do: named.(whole)[network]))

      # They come back where they were. The render gives the device's World
      # the way those gateways have to its services again, which went with
      # them, and finds nothing to write in the config: the document is the
      # one the device held throughout.
      gateway!.(two, :approved)
      assert outcome.() == :rendered
      assert document.() == whole
    end

    test "in any revision of it, before the attach and since", ctx do
      %{laptop: laptop, one: one, two: two} = ctx
      [marks_one, marks_two] = [marks(one), marks(two)]
      %{"world" => %{"revision" => latest}} = read(one, "/nodes/#{laptop.id}/world")
      assert latest > 1

      for revision <- 1..latest,
          {tenant, marks} <- [{one, marks_two}, {two, marks_one}] do
        conn =
          call(
            tenant.credential,
            :get,
            "/networks/#{hd(tenant.networks)}/nodes/#{laptop.id}/world?revision=#{revision}"
          )

        # A revision the world has and the config does not is not found.
        assert conn.status in [200, 404]
        refute_leaks(conn.resp_body, marks)
      end
    end

    test "in its events", ctx do
      for {tenant, other} <- both_ways(ctx) do
        %{"events" => events} = call!(tenant.credential, :get, "/events?after=0&limit=500", 200)
        assert Enum.any?(events, &(Jason.encode!(&1) =~ ctx.laptop.id))
        refute_leaks(events, marks(other))
      end
    end

    test "by what one does being announced to the other", ctx do
      for {tenant, other} <- both_ways(ctx) do
        feed = fn -> call!(other.credential, :get, "/events?after=0&limit=500", 200)["events"] end
        before = feed.()
        revoke!(tenant, ctx.laptop)
        run_jobs()
        assert feed.() == before
        attach(ctx.laptop, mint!(tenant))
        run_jobs()
        assert feed.() == before
      end
    end

    test "in the other's networks, which are still not there", ctx do
      for {tenant, other} <- both_ways(ctx), network <- other.networks do
        for path <- ["", "/nodes", "/nodes/#{ctx.laptop.id}", "/nodes/#{ctx.laptop.id}/world"],
            do: call!(tenant.credential, :get, "/networks/#{network}#{path}", 404)

        call!(tenant.credential, :delete, "/networks/#{network}/nodes/#{ctx.laptop.id}", 404)
      end

      assert live_claims(ctx.laptop) == [ctx.one.id, ctx.two.id]
    end

    test "and no path joins one's networks to the other's", ctx do
      for %{"src" => src, "dst" => dst} <- head_world(ctx.laptop)["filters"] do
        net = &(&1 |> String.split(":") |> Enum.take(4))
        assert net.(src) == net.(dst)
      end
    end

    test "nor may one decide about what is the other's", ctx do
      for {tenant, other} <- both_ways(ctx) do
        [theirs] =
          Repo.all(
            from(s in NodeService,
              where: s.organization_id == ^hd(other.networks) and s.node_id == ^ctx.laptop.id
            )
          )

        [path] =
          Repo.all(
            from(r in ReachGrant,
              where: r.organization_id == ^hd(other.networks) and r.basis == :explicit
            )
          )

        base = "/networks/#{hd(tenant.networks)}"
        call!(tenant.credential, :delete, "#{base}/services/#{theirs.id}", 404)
        call!(tenant.credential, :delete, "#{base}/reach/#{path.id}", 404)
      end
    end
  end

  describe "ending one tenant's" do
    setup ctx do
      attach!(ctx)

      for tenant <- [ctx.one, ctx.two],
          do: service!(tenant.credential, hd(tenant.networks), ctx.laptop.id, 8080)

      run_jobs()
      _earlier = head_calls()
      :ok
    end

    # `gone` has let go and `kept` has lost nothing.
    defp assert_only(ctx, kept, gone, before) do
      run_jobs()
      %{laptop: laptop} = ctx
      assert live_claims(laptop) == [kept.id]
      assert status(laptop) == :active
      assert addresses(kept, laptop) == before
      assert addresses(gone, laptop) == []
      assert Enum.sort(head_world(laptop)["addresses"]) == Enum.sort(before)

      services =
        &for %{"state" => state, "node_id" => id} <- read(&1, "/services")["services"],
             id == laptop.id,
             do: state

      assert services.(kept) == ["approved"]
      assert services.(gone) in [[], ["removed"]]

      read(gone, "/nodes/#{laptop.id}", 404)
      read(gone, "/nodes/#{laptop.id}/world", 404)
      assert %{"status" => "active"} = read(kept, "/nodes/#{laptop.id}")

      # The head keeps the node, and the device its key and its credential.
      refute Enum.any?(head_calls(), &match?({"DELETE", "/api/v1/node" <> _, _}, &1))
      assert [%{active_until: nil}] = Repo.all(from(k in NodeKey, where: k.node_id == ^laptop.id))
      assert {204, nil} = as_device(laptop, :post, "/overlay/self/presence", %{version: "1.0.0"})
    end

    defp assert_gone(ctx) do
      run_jobs()
      assert live_claims(ctx.laptop) == []
      assert status(ctx.laptop) == :revoked

      refute Repo.exists?(
               from(g in NodeGrant, where: g.node_id == ^ctx.laptop.id and g.status == :active)
             )

      assert [%{active_until: %DateTime{}}] =
               Repo.all(from(k in NodeKey, where: k.node_id == ^ctx.laptop.id))

      assert Enum.any?(head_calls(), &match?({"DELETE", "/api/v1/node/" <> _, _}, &1))
    end

    test "by its revoke leaves the other's, whichever it is, and the last ends the node", ctx do
      for {gone, kept} <- [{ctx.one, ctx.two}, {ctx.two, ctx.one}] do
        before = addresses(kept, ctx.laptop)
        assert %{"status" => "revoked"} = answer = revoke!(gone, ctx.laptop)
        refute_leaks(answer, marks(kept))
        assert_only(ctx, kept, gone, before)

        # Asking again is the same answer, and does nothing to the other.
        events = events(ctx.laptop)
        assert %{"status" => "revoked"} = revoke!(gone, ctx.laptop)
        assert events(ctx.laptop) == events

        # Put back, for the other way round.
        assert {200, _} = attach(ctx.laptop, mint!(gone))
        run_jobs()
        assert length(addresses(gone, ctx.laptop)) == 2
        service!(gone.credential, hd(gone.networks), ctx.laptop.id, 8080)
      end

      revoke!(ctx.one, ctx.laptop)
      revoke!(ctx.two, ctx.laptop)
      assert_gone(ctx)

      for tenant <- [ctx.one, ctx.two],
          do: assert(%{"status" => "revoked"} = revoke!(tenant, ctx.laptop))
    end

    test "by ending its person's last membership", ctx do
      before = addresses(ctx.one, ctx.laptop)
      [first, second] = ctx.two.networks
      leave = &call!(&1.credential, :delete, "/networks/#{&2}/members/#{&1.person}", 200)

      leave.(ctx.two, second)
      run_jobs()
      assert [_one_left] = addresses(ctx.two, ctx.laptop)
      assert live_claims(ctx.laptop) == [ctx.one.id, ctx.two.id]
      assert addresses(ctx.one, ctx.laptop) == before

      leave.(ctx.two, first)
      assert_only(ctx, ctx.one, ctx.two, before)

      for network <- ctx.one.networks, do: leave.(ctx.one, network)
      assert_gone(ctx)
    end

    test "by removing its person", ctx do
      before = addresses(ctx.two, ctx.laptop)
      call!(ctx.one.credential, :delete, "/people/#{ctx.one.person}", 200)
      assert_only(ctx, ctx.two, ctx.one, before)
      call!(ctx.two.credential, :delete, "/people/#{ctx.two.person}", 200)
      assert_gone(ctx)
    end

    test "by the device's own word ends both", ctx do
      body = %{node_id: ctx.laptop.id, credential: ctx.laptop.credential}

      assert build_conn()
             |> put_req_header("content-type", "application/json")
             |> post("/overlay/self/revoke", Jason.encode!(body))
             |> json_response(200) == %{"status" => "revoked"}

      assert_gone(ctx)
    end
  end

  test "removing a tenant's machine ends that tenant's claim", ctx do
    [network, _other] = ctx.two.networks
    machine = machine!(ctx.two.credential, network)
    path = "/networks/#{network}/subjects/#{machine}"
    %{"enrollment" => material} = call!(ctx.two.credential, :post, path <> "/enrollments", 201)
    assert {200, _} = attach(ctx.laptop, material)
    run_jobs()

    call!(ctx.two.credential, :delete, path, 200)
    run_jobs()
    assert live_claims(ctx.laptop) == [ctx.one.id]
    assert status(ctx.laptop) == :active
    assert length(addresses(ctx.one, ctx.laptop)) == 2
  end

  describe "a tag is the claim's it was set under:" do
    setup ctx do
      attach!(ctx)
      for tenant <- [ctx.one, ctx.two], do: tag!(tenant, ctx.laptop, ["tag:db"])
      :ok
    end

    defp tag!(tenant, laptop, tags) do
      for network <- tenant.networks do
        path = "/networks/#{network}/nodes/#{laptop.id}/tags"
        assert %{"tags" => ^tags} = call!(tenant.credential, :put, path, 200, %{tags: tags})
      end
    end

    # In every network of the tenant's the device is in, and every answer that
    # carries them.
    defp tags(tenant, laptop) do
      get = &call!(tenant.credential, :get, "/networks/#{&1}#{&2}", 200)

      for network <- tenant.networks do
        find = fn entries -> Enum.find(entries, &(&1["node_id"] == laptop.id)) end

        if listed = find.(get.(network, "/nodes")["nodes"]) do
          assert get.(network, "/nodes/#{laptop.id}")["tags"] == listed["tags"]
          assert find.(get.(network, "/map")["machines"])["tags"] == listed["tags"]
          listed["tags"]
        end
      end
    end

    # What the tenant's timeline tells of the laptop's place in its first
    # network, oldest first.
    defp place_events(tenant, laptop) do
      tenant
      |> read("/timeline?limit=200&node_id=#{laptop.id}")
      |> Map.fetch!("events")
      |> Enum.filter(&(&1["ledger"] == "node_grant_events"))
      |> Enum.map(& &1["type"])
      |> Enum.reverse()
    end

    # The second tenant's enrolment of the laptop for another of its people,
    # who is in both of its networks.
    defp for_another_person(ctx) do
      [first, second] = ctx.two.networks
      person = member!(ctx.two.credential, first)
      call!(ctx.two.credential, :put, "/networks/#{second}/members/#{person}", 200)
      mint!(ctx.two, person)
    end

    test "a new owner's claim starts with none, at the address it had", ctx do
      before = addresses(ctx.two, ctx.laptop)
      material = for_another_person(ctx)
      revoke!(ctx.two, ctx.laptop)
      run_jobs()
      assert tags(ctx.two, ctx.laptop) == [nil, nil]

      assert {200, _attached} = attach(ctx.laptop, material)
      run_jobs()
      assert addresses(ctx.two, ctx.laptop) == before
      assert tags(ctx.two, ctx.laptop) == [[], []]

      assert place_events(ctx.two, ctx.laptop) ==
               ~w(granted tags_set deactivated tags_set reactivated)

      # The other tenant's claim is as it was, and so are its tags.
      assert tags(ctx.one, ctx.laptop) == [["tag:db"], ["tag:db"]]
    end

    test "so does the same person's next claim, and what it is given then is kept", ctx do
      revoke!(ctx.two, ctx.laptop)
      attach!(ctx)
      assert tags(ctx.two, ctx.laptop) == [[], []]

      tag!(ctx.two, ctx.laptop, ["tag:web"])
      run_jobs()
      assert tags(ctx.two, ctx.laptop) == [["tag:web"], ["tag:web"]]
    end

    test "a place that had none is brought back with nothing said of tags", ctx do
      tag!(ctx.two, ctx.laptop, [])
      revoke!(ctx.two, ctx.laptop)
      attach!(ctx)

      assert place_events(ctx.two, ctx.laptop) ==
               ~w(granted tags_set tags_set deactivated reactivated)
    end

    test "and a machine's", ctx do
      [network, _other] = ctx.two.networks
      machine = machine!(ctx.two.credential, network)
      path = "/networks/#{network}/subjects/#{machine}/enrollments"
      %{"enrollment" => material} = call!(ctx.two.credential, :post, path, 201)
      revoke!(ctx.two, ctx.laptop)
      run_jobs()

      assert {200, _attached} = attach(ctx.laptop, material)
      run_jobs()
      assert tags(ctx.two, ctx.laptop) == [[], nil]
    end

    test "a place whose membership ended before the device was let go has none either", ctx do
      [_first, second] = ctx.two.networks
      member = "/networks/#{second}/members/#{ctx.two.person}"
      call!(ctx.two.credential, :delete, member, 200)
      run_jobs()
      revoke!(ctx.two, ctx.laptop)
      call!(ctx.two.credential, :put, member, 200)
      attach!(ctx)
      assert tags(ctx.two, ctx.laptop) == [[], []]
    end

    test "a membership that ends and returns under one claim keeps them", ctx do
      [_first, second] = ctx.two.networks
      member = "/networks/#{second}/members/#{ctx.two.person}"
      call!(ctx.two.credential, :delete, member, 200)
      run_jobs()
      assert tags(ctx.two, ctx.laptop) == [["tag:db"], nil]

      call!(ctx.two.credential, :put, member, 200)
      run_jobs()
      assert tags(ctx.two, ctx.laptop) == [["tag:db"], ["tag:db"]]
    end

    test "so does one tagged since the device was claimed again", ctx do
      revoke!(ctx.two, ctx.laptop)
      attach!(ctx)
      tag!(ctx.two, ctx.laptop, ["tag:web"])
      leave_and_return!(ctx.two)
      assert tags(ctx.two, ctx.laptop) == [["tag:web"], ["tag:web"]]
    end

    test "and one the other tenant has claimed since: the claim is the tenant's own", ctx do
      revoke!(ctx.one, ctx.laptop)
      run_jobs()
      assert {200, _attached} = attach(ctx.laptop, mint!(ctx.one))
      run_jobs()
      claimed = &NodeClaims.live_for(ctx.laptop.id, &1.id).claimed_at
      assert DateTime.after?(claimed.(ctx.one), claimed.(ctx.two))

      leave_and_return!(ctx.two)
      assert tags(ctx.two, ctx.laptop) == [["tag:db"], ["tag:db"]]
      assert tags(ctx.one, ctx.laptop) == [[], []]
    end

    test "a claim that lapses and is renewed keeps them", ctx do
      expire = &call!(ctx.two.credential, :put, "/nodes/#{ctx.laptop.id}/claim-expiry", 200, &1)
      past = DateTime.utc_now() |> DateTime.add(-5) |> DateTime.to_iso8601()
      expire.(%{expires_at: past, shorten: true})
      run_jobs()
      expire.(%{expires_at: nil})
      run_jobs()
      assert tags(ctx.two, ctx.laptop) == [["tag:db"], ["tag:db"]]

      # And the place that ends and returns after it.
      leave_and_return!(ctx.two)
      assert tags(ctx.two, ctx.laptop) == [["tag:db"], ["tag:db"]]
    end

    test "a network that closes and reopens keeps them, under one claim", ctx do
      [first, second] = ctx.two.networks
      network = fn -> Repo.get!(Network, second) end

      {:ok, _closed} = Overlay.close_network(network.())
      run_jobs()
      {:ok, _open} = Overlay.reopen_network(network.())
      run_jobs()
      assert tags(ctx.two, ctx.laptop) == [["tag:db"], ["tag:db"]]

      # Let go and claimed again while it is closed, it has none when it opens.
      {:ok, _closed} = Overlay.close_network(network.())
      run_jobs()
      revoke!(ctx.two, ctx.laptop, first)
      attach!(ctx)
      {:ok, _open} = Overlay.reopen_network(network.())
      run_jobs()
      assert tags(ctx.two, ctx.laptop) == [[], []]
    end

    # Its owner leaves the tenant's second network and comes back.
    defp leave_and_return!(tenant) do
      [_first, second] = tenant.networks

      for method <- [:delete, :put] do
        call!(tenant.credential, method, "/networks/#{second}/members/#{tenant.person}", 200)
        run_jobs()
      end
    end

    test "every tag goes, and the paths that open again are the return's", ctx do
      tag!(ctx.two, ctx.laptop, ["tag:db", "tag:web"])
      revoke!(ctx.two, ctx.laptop)
      attach!(ctx)
      assert tags(ctx.two, ctx.laptop) == [[], []]

      place =
        Repo.get_by!(NodeGrant, node_id: ctx.laptop.id, organization_id: hd(ctx.two.networks))

      [cleared, returned] =
        Repo.all(
          from(e in NodeGrantEvent, where: e.node_grant_id == ^place.id, order_by: [desc: e.seq])
        )
        |> Enum.take(2)
        |> Enum.reverse()

      assert %{kind: "tags_set", payload: %{"tags" => []}} = cleared
      assert %{kind: "reactivated"} = returned

      caused =
        &Repo.aggregate(from(e in ReachGrantEvent, where: e.causation_id == ^&1.id), :count)

      assert caused.(returned) > 0
      assert caused.(cleared) == 0
    end

    test "tags set before the present claim go whenever the place ended", ctx do
      %{two: two, laptop: laptop} = ctx
      [network, second] = two.networks

      text = """
      {
        "tagOwners": {"tag:db": ["*"]},
        "acls": [{"action": "accept", "src": ["*"], "dst": ["tag:db:5432"]}]
      }
      """

      call!(two.credential, :put, "/networks/#{network}/policy", 200, %{policy: text})
      run_jobs()

      # The newest World each end of the rule has stored.
      opens? = fn ->
        for id <- [laptop.id, two.server] do
          Repo.one!(
            from(w in WorldRevision,
              where: w.node_id == ^id,
              order_by: [desc: w.revision],
              limit: 1
            )
          ).rendered["filters"]
          |> Jason.encode!()
          |> String.contains?("5432")
        end
      end

      assert opens?.() == [true, true]

      # Tagged, let go and claimed again, and back with its tags. Its owner
      # leaves the network under the claim there is now, so the place's end is
      # the later of the two, and comes back.
      tagged_earlier!(two, laptop, ["tag:db"])
      member = "/networks/#{network}/members/#{two.person}"
      call!(two.credential, :delete, member, 200)
      run_jobs()
      assert report() =~ "0 places of 0 devices carry"

      call!(two.credential, :put, member, 200)
      run_jobs()
      assert tags(two, laptop) == [[], ["tag:db"]]
      assert opens?.() == [false, false]
      assert report() =~ "0 places of 0 devices carry"

      # In the other network it was tagged under the claim there is now.
      assert Repo.get_by!(NodeGrant, node_id: laptop.id, organization_id: second).tags ==
               ["tag:db"]
    end

    test "a policy's rule for the tag no longer matches the device", ctx do
      %{two: two, laptop: laptop} = ctx
      [network, _other] = two.networks

      text = """
      {
        "tagOwners": {"tag:db": ["*"]},
        "acls": [{"action": "accept", "src": ["*"], "dst": ["tag:db:5432", "*:80"]}]
      }
      """

      call!(two.credential, :put, "/networks/#{network}/policy", 200, %{policy: text})

      allowed? = fn port ->
        query = URI.encode_query(from: two.server, to: laptop.id, port: port)
        read(two, "/check?" <> query)["allowed"]
      end

      assert {allowed?.(5432), allowed?.(80)} == {true, true}
      revoke!(two, laptop)
      attach!(ctx)
      assert {allowed?.(5432), allowed?.(80)} == {false, true}
    end
  end

  test "an export by tag offers a device for as long as the claim the tag was set under", ctx do
    %{two: two, laptop: laptop} = ctx
    [provider, consumer] = two.networks
    # In the provider and not in the consumer: it is there by the link alone.
    person = member!(two.credential, provider)
    join = fn -> assert {200, _attached} = attach(laptop, mint!(two, person)) end
    tag = &call!(two.credential, :put, "/networks/#{provider}/nodes/#{&1}/tags", 200, &2)

    # The writers' second steps and the minute's pass, by hand: a drained
    # queue would end the place the link gives.
    in_consumer = fn ->
      assert :ok = perform_job(LinkSweepWorker, %{})

      for %{"node_id" => id} <-
            call!(two.credential, :get, "/networks/#{consumer}/nodes", 200)["nodes"],
          id in [laptop.id, two.server],
          do: id
    end

    join.()
    run_jobs()
    %{"slug" => slug} = call!(two.credential, :get, "/networks/#{consumer}", 200)

    policy = """
    {
      "tagOwners": {"tag:db": ["*"]},
      "exports": [{"to": "#{slug}", "dst": ["tag:db"], "ip": ["tcp:5432"]}]
    }
    """

    call!(two.credential, :put, "/networks/#{provider}/policy", 200, %{policy: policy})
    offer = %{consumer_slug: slug}
    %{"token" => token} = call!(two.credential, :post, "/networks/#{provider}/links", 201, offer)
    call!(two.credential, :post, "/networks/#{consumer}/links/accept", 200, %{token: token})

    # The server's claim is one claim throughout, and so is its export.
    for id <- [laptop.id, two.server], do: tag.(id, %{tags: ["tag:db"]})
    assert Enum.sort(in_consumer.()) == Enum.sort([laptop.id, two.server])

    revoke!(two, laptop)
    assert in_consumer.() == [two.server]

    join.()
    assert {:ok, %{ensured: [_placed]}} = UserGrants.reconcile(person)
    assert read(two, "/nodes/#{laptop.id}")["tags"] == []
    assert in_consumer.() == [two.server]

    tag.(laptop.id, %{tags: ["tag:db"]})
    assert Enum.sort(in_consumer.()) == Enum.sort([laptop.id, two.server])
  end

  describe "the report of tags set before the present claim" do
    setup ctx do
      attach!(ctx)
      for tenant <- [ctx.one, ctx.two], do: tag!(tenant, ctx.laptop, ["tag:db", "tag:web"])
      revoke!(ctx.two, ctx.laptop)
      attach!(ctx)
      :ok
    end

    defp report, do: capture_io(fn -> Release.earlier_claim_tags_report() end)

    # A device's place in one of the tenant's networks, the first unless said,
    # as it is when it was tagged and ended before the claim the tenant has on
    # the device now, and came back under it with its tags.
    defp tagged_earlier!(tenant, %{id: node_id}, tags, network \\ nil) do
      network = network || hd(tenant.networks)
      place = Repo.get_by!(NodeGrant, node_id: node_id, organization_id: network)
      claim = NodeClaims.live_for(node_id, tenant.id)
      before = &DateTime.add(claim.claimed_at, -&1, :second)

      events = [
        %{kind: "tags_set", payload: %{"tags" => tags}, occurred_at: before.(2)},
        %{kind: "deactivated", payload: %{"reason" => "let go"}, occurred_at: before.(1)},
        %{kind: "reactivated", payload: %{}}
      ]

      {:ok, _events, %NodeGrant{tags: ^tags} = place} =
        Ledger.append_now_projected(
          Repo,
          NodeGrantEvent.ledger_spec(),
          place.id,
          Actor.system(:test),
          events,
          organization_id: network
        )

      {place, claim}
    end

    test "is one line where there is none", ctx do
      assert tags(ctx.one, ctx.laptop) == [["tag:db", "tag:web"], ["tag:db", "tag:web"]]
      tag!(ctx.two, ctx.laptop, ["tag:db"])

      assert report() ==
               "0 places of 0 devices carry tags set before their present claim, in 0 networks\n"
    end

    test "names the network, the device, its tags and the claim, and writes nothing", ctx do
      {place, claim} = tagged_earlier!(ctx.two, ctx.laptop, ["tag:db", "tag:web"])
      [network, _other] = ctx.two.networks
      %{"slug" => slug} = read(ctx.two, "")

      written = fn ->
        for table <- [NodeGrantEvent, NodeEvent, Oban.Job], do: Repo.aggregate(table, :count)
      end

      before = written.()

      assert report() == """
             network #{network} (#{slug}), tenant #{ctx.two.id}
               #{place.dns_label} (node #{ctx.laptop.id}), claimed again \
             #{DateTime.to_iso8601(claim.claimed_at)}: tag:db, tag:web
             1 places of 1 devices carry tags set before their present claim, in 1 networks
             """

      assert written.() == before
      assert Repo.reload!(place) == place
    end

    test "no longer lists a device whose tags are set again, to the same list or to none", ctx do
      for tags <- [["tag:db"], []] do
        tagged_earlier!(ctx.two, ctx.laptop, ["tag:db"])
        assert report() =~ "1 places of 1 devices carry"
        tag!(ctx.two, ctx.laptop, tags)
        assert report() =~ "0 places of 0 devices carry"
      end
    end

    test "counts places, devices and networks each as what they are", ctx do
      [first, second] = ctx.two.networks

      for network <- [first, second],
          do: tagged_earlier!(ctx.two, ctx.laptop, ["tag:db"], network)

      tagged_earlier!(ctx.two, %{id: ctx.two.server}, ["tag:db"], first)

      assert report() =~
               "\n3 places of 2 devices carry tags set before their present claim, in 2 networks\n"
    end

    test "nor one whose place has ended, which has none when it returns", ctx do
      tagged_earlier!(ctx.two, ctx.laptop, ["tag:db"])
      member = "/networks/#{hd(ctx.two.networks)}/members/#{ctx.two.person}"
      call!(ctx.two.credential, :delete, member, 200)
      run_jobs()
      assert ctx.two.id in live_claims(ctx.laptop)
      assert report() =~ "0 places of 0 devices carry"
    end

    test "nor one that has been let go", ctx do
      tagged_earlier!(ctx.two, ctx.laptop, ["tag:db"])
      revoke!(ctx.two, ctx.laptop)
      assert report() =~ "0 places of 0 devices carry"
    end
  end

  describe "a device both have, by its own id:" do
    setup ctx do
      attach!(ctx)
      body = %{version: "1.0.0", capver: 1, home_derp: "900"}
      assert {204, nil} = as_device(ctx.laptop, :post, "/overlay/self/presence", body)
      :ok
    end

    defp ask(tenant, method, path, status, body \\ %{}),
      do: call!(tenant.credential, method, path, status, body)

    defp verify(tenant, laptop, status) do
      path = "/nodes/#{laptop.id}/verify-credential"
      ask(tenant, :post, path, status, %{credential: laptop.credential})
    end

    test "each reads it, and checks its credential, as its own alone", ctx do
      for {tenant, other} <- both_ways(ctx) do
        node = ask(tenant, :get, "/nodes/#{ctx.laptop.id}", 200)
        assert %{"status" => "active", "owner" => %{"kind" => "user", "id" => owner}} = node
        assert owner == tenant.person
        assert node["network_ids"] == Enum.sort(tenant.networks)
        assert node["presence"]["connector_version"] == "1.0.0"

        verified = verify(tenant, ctx.laptop, 200)
        same = ~w(name owner network_ids control_closed)
        assert Map.take(verified, same) == Map.take(node, same)

        for answer <- [
              node,
              verified,
              read(tenant, "/nodes"),
              read(tenant, "/timeline?limit=200")
            ],
            do: refute_leaks(answer, marks(other))
      end
    end

    defp verify_released(tenant, laptop, status) do
      path = "/nodes/#{laptop.id}/verify-released"
      ask(tenant, :post, path, status, %{credential: laptop.credential})
    end

    defp expire!(tenant, laptop, at) do
      body = %{expires_at: DateTime.to_iso8601(at), shorten: true}
      ask(tenant, :put, "/nodes/#{laptop.id}/claim-expiry", 200, body)
      run_jobs()
    end

    test "each is told whether it is released of its own claim alone", ctx do
      refused = %{"error" => "invalid_credential"}
      released = %{"node_id" => ctx.laptop.id, "released" => true}

      for {tenant, other} <- both_ways(ctx) do
        for each <- [tenant, other], do: assert(verify_released(each, ctx.laptop, 401) == refused)

        ask(tenant, :delete, "/nodes/#{ctx.laptop.id}", 200)
        run_jobs()
        assert verify_released(tenant, ctx.laptop, 200) == released
        assert verify(tenant, ctx.laptop, 401) == refused
        assert verify_released(other, ctx.laptop, 401) == refused
        assert %{"ok" => true} = verify(other, ctx.laptop, 200)

        # Claimed again, it is the tenant's, whatever ended before.
        attach!(%{ctx | two: tenant})
        assert verify_released(tenant, ctx.laptop, 401) == refused
        assert %{"ok" => true} = verify(tenant, ctx.laptop, 200)
      end
    end

    test "one that let it go is told the same whatever the other's claim does", ctx do
      for {tenant, other} <- both_ways(ctx) do
        laptop = join_laptop!(tenant)
        attach!(%{ctx | two: other, laptop: laptop})
        wrong = %{laptop | credential: laptop.credential <> "x"}
        marks = marks(other)
        ask(tenant, :delete, "/nodes/#{laptop.id}", 200)
        run_jobs()

        told = fn ->
          yes = verify_released(tenant, laptop, 200)
          refute_leaks(yes, marks)
          {yes, verify_released(tenant, wrong, 401)}
        end

        before = told.()

        # The other's claim lapses, is renewed and ends. Until it ends the
        # other is refused, and no lapse of it is anybody's yes.
        expire!(other, laptop, DateTime.add(DateTime.utc_now(), -60))
        assert verify(other, laptop, 200)["claim_lapsed"]
        assert told.() == before
        verify_released(other, laptop, 401)

        expire!(other, laptop, DateTime.add(DateTime.utc_now(), 3600))
        assert told.() == before
        verify_released(other, laptop, 401)

        ask(other, :delete, "/nodes/#{laptop.id}", 200)
        run_jobs()
        assert status(laptop) == :revoked
        assert told.() == before
        assert verify_released(other, laptop, 200) == elem(before, 0)
      end
    end

    test "closed to one is not closed to the other, nor the other way", ctx do
      for network <- ctx.one.networks,
          do: ask(ctx.one, :put, "/networks/#{network}/closure", 200)

      for {tenant, closed} <- [{ctx.one, true}, {ctx.two, false}] do
        assert ask(tenant, :get, "/nodes/#{ctx.laptop.id}", 200)["control_closed"] == closed
        assert verify(tenant, ctx.laptop, 200)["control_closed"] == closed
      end

      # It is still served, for the one that is open.
      refute Overlay.node_control_closed?(Repo.get!(Node, ctx.laptop.id))
    end

    test "an address of it is found by the tenant whose network it is in", ctx do
      for {tenant, other} <- both_ways(ctx), address <- addresses(tenant, ctx.laptop) do
        path = "/resolve?" <> URI.encode_query(address: address)
        found = ask(tenant, :get, path, 200)
        assert found["node_id"] == ctx.laptop.id
        assert found["network_id"] in tenant.networks
        refute_leaks(found, marks(other))
        assert ask(other, :get, path, 404) == %{"error" => "not_found"}
      end
    end

    test "each has its own enrolment of it", ctx do
      path = "/enrollments/#{ctx.laptop.material["enrollment_id"]}"
      assert %{"node_id" => node, "status" => "exchanged"} = ask(ctx.one, :get, path, 200)
      assert node == ctx.laptop.id
      ask(ctx.two, :get, path, 404)
    end

    test "a beat is in both feeds, each with its own networks", ctx do
      cursor = fn tenant ->
        Stream.iterate(0, &ask(tenant, :get, "/events?limit=500&after=#{&1}", 200)["cursor"])
        |> Enum.at(3)
      end

      before = Map.new([ctx.one, ctx.two], &{&1.id, cursor.(&1)})
      body = %{version: "1.0.1", capver: 1}
      assert {204, nil} = as_device(ctx.laptop, :post, "/overlay/self/presence", body)

      for tenant <- [ctx.one, ctx.two] do
        %{"events" => events} = ask(tenant, :get, "/events?after=#{before[tenant.id]}", 200)
        assert Enum.all?(events, &(&1["resource"] == "presence"))
        assert Enum.sort(Enum.map(events, & &1["network_id"])) == Enum.sort(tenant.networks)
      end
    end

    test "letting it go is one tenant's alone, and tells it nothing of the other", ctx do
      path = "/nodes/#{ctx.laptop.id}"
      before = addresses(ctx.one, ctx.laptop)

      for _twice <- 1..2 do
        assert %{"status" => "revoked"} = answer = ask(ctx.two, :delete, path, 200)
        refute_leaks(answer, marks(ctx.one))
        run_jobs()
        assert live_claims(ctx.laptop) == [ctx.one.id]
        assert status(ctx.laptop) == :active
        assert addresses(ctx.one, ctx.laptop) == before
        assert addresses(ctx.two, ctx.laptop) == []
      end

      # It goes on reporting, for the tenant that still has it.
      body = %{version: "1.0.2", capver: 1}
      assert {204, nil} = as_device(ctx.laptop, :post, "/overlay/self/presence", body)
      assert %{"status" => "active"} = ask(ctx.one, :get, path, 200)
      assert %{"ok" => true} = verify(ctx.one, ctx.laptop, 200)

      told = fn ->
        for address <- before do
          query = URI.encode_query(address: address)
          ask(ctx.two, :get, "/resolve?" <> query, 404)
        end

        {ask(ctx.two, :get, path, 200), verify(ctx.two, ctx.laptop, 401),
         ask(ctx.two, :delete, path, 200)}
      end

      while_another_has_it = told.()

      assert {%{"status" => "revoked", "network_ids" => [], "presence" => nil}, refused, _again} =
               while_another_has_it

      assert refused == %{"error" => "invalid_credential"}

      # Gone altogether, it answers no differently.
      ask(ctx.one, :delete, path, 200)
      assert status(ctx.laptop) == :revoked
      assert told.() == while_another_has_it
    end

    test "the timeline of one let go is the same whoever else has it, or had it", ctx do
      for {gone, kept} <- both_ways(ctx) do
        laptop = join_laptop!(gone)
        attach!(%{ctx | two: kept, laptop: laptop})

        told = fn ->
          for network <- gone.networks, query <- ["", "&node_id=#{laptop.id}"] do
            path = "/networks/#{network}/timeline?limit=200" <> query
            ask(gone, :get, path, 200)["events"]
          end
        end

        ask(gone, :delete, "/nodes/#{laptop.id}", 200)
        run_jobs()
        while_another_has_it = told.()
        assert Enum.all?(while_another_has_it, &(&1 != []))

        # What the other does with it, and its letting go, are not told.
        service = service!(kept.credential, hd(kept.networks), laptop.id, 8080)
        ask(kept, :delete, "/nodes/#{laptop.id}", 200)
        run_jobs()
        assert status(laptop) == :revoked
        assert told.() == while_another_has_it
        refute_leaks(while_another_has_it, [service | marks(kept)])
      end
    end

    test "letting it go is told in the same words by the first to and the last", ctx do
      # Nobody else has had this one.
      alone = join_laptop!(ctx.one)

      last_words = fn tenant, %{id: id} ->
        %{"name" => name} = ask(tenant, :get, "/nodes/#{id}", 200)
        ask(tenant, :delete, "/nodes/#{id}", 200)
        run_jobs()

        told =
          tenant
          |> read("/timeline?limit=200&node_id=#{id}")
          |> Map.fetch!("events")
          |> Enum.find(&(&1["ledger"] == "node_events"))
          |> Map.take(~w(type actor subject))

        # It is about the device let go, by the name this tenant had for it.
        # The rest is the same of any device.
        assert %{"id" => ^id, "node_id" => ^id, "name" => ^name} = told["subject"]
        Map.update!(told, "subject", &Map.drop(&1, ~w(id node_id name)))
      end

      first = last_words.(ctx.one, ctx.laptop)
      assert first["type"] == "revoked"
      assert last_words.(ctx.one, alone) == first
      assert last_words.(ctx.two, ctx.laptop)["type"] == "revoked"
    end

    test "nor has either a timeline of it where it never was", ctx do
      for {tenant, other} <- both_ways(ctx) do
        never = network!(tenant.credential)
        query = "/timeline?node_id=#{ctx.laptop.id}"
        ask(tenant, :get, "/networks/#{never}#{query}", 404)
        ask(tenant, :get, "/networks/#{hd(other.networks)}#{query}", 404)
        read(tenant, "/timeline?node_id=#{other.server}", 404)
        read(tenant, "/timeline?node_id=#{ctx.gateway}", 404)

        # Let go of, it still never was.
        ask(tenant, :delete, "/nodes/#{ctx.laptop.id}", 200)
        ask(tenant, :get, "/networks/#{never}#{query}", 404)
      end
    end
  end

  describe "the refusals at a device one person had, and another has now," do
    setup ctx do
      attach!(ctx)
      network = hd(ctx.two.networks)
      second = member!(ctx.two.credential, network)

      place = fn node ->
        NodeGrant
        |> Repo.get_by!(node_id: node, organization_id: network)
        |> Repo.preload(:organization)
      end

      refused_over = fn port, at, until ->
        [from, to] = [place.(ctx.two.server), place.(ctx.laptop.id)]
        node = Repo.get!(Node, ctx.laptop.id)
        reach_refusal_fixture(node, from, to, port: port, at: at, until: until).id
      end

      Map.merge(ctx, %{
        base: "/networks/#{network}/refusals",
        second: second,
        refused: &refused_over.(&1, &2, &2),
        refused_over: refused_over
      })
    end

    defp hand_over!(ctx) do
      material = mint!(ctx.two, ctx.second)
      revoke!(ctx.two, ctx.laptop)
      run_jobs()
      assert {200, _attached} = attach(ctx.laptop, material)
      run_jobs()
    end

    # `{port, id, count}` of each that is listed to this person.
    defp refusals(ctx, person, role) do
      headers = Map.put(acting(person), "x-sixnet-actor-role", role)
      told = call!(ctx.two.credential, :get, ctx.base, 200, %{}, headers)["refusals"]
      told |> Enum.map(&{&1["port"], &1["id"], &1["count"]}) |> Enum.sort()
    end

    defp refusal(ctx, person, role, id, status) do
      headers = Map.put(acting(person), "x-sixnet-actor-role", role)
      call!(ctx.two.credential, :get, "#{ctx.base}/#{id}", status, %{}, headers)
    end

    test "are read by each for the time it was theirs, and by a manager all together", ctx do
      %{refused: refused, second: second, two: %{person: first}} = ctx
      before = DateTime.utc_now()
      [old, gone] = for port <- [22, 23], do: refused.(port, before)
      assert refusals(ctx, first, "read") == [{22, old, 1}, {23, gone, 1}]
      assert refusals(ctx, second, "read") == []
      refusal(ctx, second, "read", old, 404)

      hand_over!(ctx)
      assert refusals(ctx, second, "read") == []

      # The same connection again, and one that is only the second person's.
      now = DateTime.utc_now()
      [new, own] = for port <- [22, 24], do: refused.(port, now)
      assert refusals(ctx, second, "read") == [{22, new, 1}, {24, own, 1}]
      assert %{"id" => ^new, "count" => 1} = refusal(ctx, second, "read", new, 200)

      for id <- [old, gone],
          do: assert(refusal(ctx, second, "read", id, 404) == %{"error" => "not_found"})

      # The first has it no more, and reads none of either time.
      assert refusals(ctx, first, "read") == []
      for id <- [old, gone, new, own], do: refusal(ctx, first, "read", id, 404)

      for person <- [first, second] do
        assert refusals(ctx, person, "manage") == [{22, new, 2}, {23, gone, 1}, {24, own, 1}]
        for id <- [old, gone, new, own], do: refusal(ctx, person, "manage", id, 200)
      end
    end

    test "are of the first person's time if either clock says so", ctx do
      # Recorded before the change, by a device whose clock is ahead.
      ahead = ctx.refused.(22, DateTime.add(DateTime.utc_now(), 3600))
      tried = DateTime.utc_now()
      hand_over!(ctx)
      # Tried before the change, and reported after it.
      late = ctx.refused.(23, tried)
      # Tried first before the change and last after it, in one report.
      across = ctx.refused_over.(24, tried, DateTime.utc_now())

      assert refusals(ctx, ctx.second, "read") == []
      for id <- [ahead, late, across], do: refusal(ctx, ctx.second, "read", id, 404)

      # Nor does the later time of the first person's lend its id to the entry
      # the second has for the same connection.
      own = ctx.refused.(22, DateTime.utc_now())
      assert refusals(ctx, ctx.second, "read") == [{22, own, 1}]
      assert %{"id" => ^own, "count" => 1} = refusal(ctx, ctx.second, "read", own, 200)

      assert refusals(ctx, ctx.second, "manage") ==
               [{22, ahead, 2}, {23, late, 1}, {24, across, 1}]
    end
  end

  describe "what a tenant is answered about a device it let go" do
    # Every route that names a node, or something a node had, read from the
    # router so that one added later is asked here too.
    @about_a_node for %{path: "/api/v1" <> path, verb: verb} <- SixnetWeb.Router.__routes__(),
                      path =~ ~r/:(node|service|reach|refusal|enrollment)_id/,
                      do: {verb, path}

    # A laptop of `tenant`'s, and of `other`'s unless that is nil, with a
    # service, a path each way and a refusal in `tenant`'s first network. Then
    # `tenant` lets it go.
    defp let_go!(ctx, tenant, other) do
      [network, _second] = tenant.networks
      laptop = join_laptop!(tenant)
      if other, do: attach!(%{ctx | two: other, laptop: laptop})

      own = service!(tenant.credential, network, laptop.id, 8080)
      port = 20_000 + System.unique_integer([:positive, :monotonic])
      servers = service!(tenant.credential, network, tenant.server, port)

      [reach, _back] =
        for {from, service} <- [{tenant.server, own}, {laptop.id, servers}] do
          body = %{node_id: from, service_id: service, expires_at: in_an_hour()}
          ask(tenant, :post, "/networks/#{network}/reach", 201, body)["id"]
        end

      place = fn node ->
        NodeGrant
        |> Repo.get_by!(node_id: node, organization_id: network)
        |> Repo.preload(:organization)
      end

      node = Repo.get!(Node, laptop.id)
      refusal = reach_refusal_fixture(node, place.(tenant.server), place.(laptop.id), port: 22)
      run_jobs()
      ask(tenant, :delete, "/nodes/#{laptop.id}", 200)
      run_jobs()

      ids = %{
        "network_id" => network,
        "node_id" => laptop.id,
        "service_id" => own,
        "reach_id" => reach,
        "refusal_id" => refusal.id,
        "enrollment_id" => laptop.material["enrollment_id"],
        "port" => "8080"
      }

      %{laptop: laptop, ids: ids, servers: servers, expires_at: in_an_hour()}
    end

    defp fill(route, ids), do: Regex.replace(~r/:(\w+)/, route, fn _, name -> ids[name] end)

    # Everything the tenant can ask about it: `{what was asked, status, body}`.
    defp told(tenant, gone) do
      %{laptop: laptop, ids: ids, servers: servers, expires_at: expires_at} = gone
      base = "/networks/:network_id"
      node = laptop.id
      path = %{node_id: node, service_id: servers, expires_at: expires_at}

      by_route =
        for {verb, route} <- @about_a_node do
          body = %{
            kind: "api",
            credential: laptop.credential,
            reach: "this_machine",
            expires_at: expires_at
          }

          {verb, route, body}
        end

      named_otherwise = [
        {:put, "#{base}/nodes/:node_id/services/9090", %{kind: "api", approve: true}},
        {:put, "#{base}/nodes/:node_id/services/9090", %{kind: "nonsense"}},
        {:post, "#{base}/reach", path},
        {:post, "#{base}/reach", %{path | expires_at: nil}},
        {:post, "#{base}/reach",
         %{node_id: node, service_id: servers, basis: "machine_operator", basis_ref: node}},
        {:post, "#{base}/reach", %{path | node_id: tenant.server, service_id: ids["service_id"]}},
        {:put, "#{base}/exit", %{service_id: ids["service_id"]}},
        {:get, "#{base}/nodes/:node_id/world?revision=1", %{}},
        {:get, "#{base}/nodes/:node_id/world?revision=99999", %{}},
        {:get, "#{base}/nodes/:node_id/world?revision=x", %{}},
        {:get, "#{base}/check?from=#{node}&to=#{tenant.server}&port=8080", %{}},
        {:get, "#{base}/check?from=#{tenant.server}&to=#{node}&port=8080", %{}},
        {:get, "#{base}/timeline?limit=200&node_id=#{node}", %{}},
        {:get, "#{base}/timeline?limit=200", %{}},
        {:get, "#{base}/nodes", %{}},
        {:get, "#{base}/services?node_id=#{node}", %{}},
        {:get, "#{base}/reach?node_id=#{node}", %{}},
        {:get, "#{base}/map", %{}},
        {:get, "#{base}/health", %{}},
        {:get, "#{base}/traffic?machine=#{node}&window=1h&top=5", %{}},
        {:get, "#{base}/exits", %{}},
        {:get, "#{base}/refusals", %{}}
      ]

      for {verb, route, body} <- by_route ++ named_otherwise do
        conn = call(tenant.credential, verb, fill(route, ids), body, acting(tenant.person))
        {{verb, route, body}, conn.status, timeless(route, Jason.decode!(conn.resp_body))}
      end
    end

    # Two of them say what the time is, and how long the head took.
    defp timeless("/networks/:network_id/health", answer),
      do: Map.take(answer, ~w(below_capver_floor stale_config_revisions stalled_enrollments))

    defp timeless("/networks/:network_id/traffic?" <> _, answer),
      do: Map.take(answer, ~w(error machine peer top_peers))

    defp timeless(_route, answer), do: answer

    defp answered(told, verb, route),
      do: for({{^verb, ^route, _body}, status, answer} <- told, do: {status, answer["error"]})

    defp feed(tenant), do: ask(tenant, :get, "/events?after=0&limit=500", 200)["events"]

    test "is the same while another has it, once that one lets go, and if none ever had", ctx do
      for {tenant, other} <- both_ways(ctx) do
        gone = let_go!(ctx, tenant, other)
        assert status(gone.laptop) == :active
        [theirs, _second] = other.networks
        service!(other.credential, theirs, gone.laptop.id, 8080)
        world = head_world(gone.laptop)
        marks = marks(other)

        while_another_has_it = told(tenant, gone)
        assert live_claims(gone.laptop) == [other.id]
        assert head_world(gone.laptop) == world
        refute_leaks(Enum.map(while_another_has_it, &elem(&1, 2)), marks)

        before = feed(tenant)
        ask(other, :delete, "/nodes/#{gone.laptop.id}", 200)
        run_jobs()
        assert status(gone.laptop) == :revoked
        assert feed(tenant) == before

        for {before, since} <- Enum.zip(while_another_has_it, told(tenant, gone)),
            do: assert(since == before)

        # One that was never anybody else's is answered in the same words.
        alone = let_go!(ctx, tenant, nil)
        assert status(alone.laptop) == :revoked

        words = fn told ->
          for {{verb, route, _body}, status, answer} <- told,
              not (route =~ "?"),
              do: {verb, route, status, answer["error"], answer["status"], answer["state"]}
        end

        assert words.(told(tenant, alone)) == words.(while_another_has_it)
      end
    end

    test "is that it had it, that it is not there, and that nothing may be done with it", ctx do
      gone = let_go!(ctx, ctx.one, ctx.two)
      told = told(ctx.one, gone)
      base = "/networks/:network_id"
      node = "#{base}/nodes/:node_id"
      id = gone.laptop.id

      for {verb, route, answers} <- [
            # What it was is still the tenant's to read.
            {:get, "/nodes/:node_id", [{200, nil}]},
            {:get, "#{base}/timeline?limit=200&node_id=#{id}", [{200, nil}]},
            {:get, "#{base}/services/:service_id", [{200, nil}]},
            {:get, "#{base}/reach/:reach_id", [{200, nil}]},
            # What it is now is not.
            {:get, node, [{404, "not_found"}]},
            {:get, "#{node}/world", [{404, "not_found"}]},
            {:get, "#{node}/world?revision=1", [{404, "not_found"}]},
            {:post, "/nodes/:node_id/verify-credential", [{401, "invalid_credential"}]},
            {:post, "/nodes/:node_id/verify-released", [{200, nil}]},
            # Letting go again is as before, and nothing else is done.
            {:delete, node, [{200, nil}]},
            {:delete, "/enrollments/:enrollment_id", [{200, nil}]},
            {:delete, "#{base}/services/:service_id", [{200, nil}]},
            {:put, "#{node}/services/:port", [{409, "node_not_active"}]},
            {:put, "#{base}/services/:service_id/approval", [{409, "service_removed"}]},
            {:get, "#{base}/services/:service_id/lease-request", [{409, "not_leasable"}]},
            {:post, "#{base}/reach",
             [
               {409, "node_not_active"},
               {422, "expiry_required"},
               {409, "node_not_active"},
               {409, "service_removed"}
             ]}
          ],
          do: assert({verb, route, answered(told, verb, route)} == {verb, route, answers})

      for {{:get, "/networks/:network_id/check?" <> _, _}, status, answer} <- told,
          do: assert({status, answer["allowed"]} == {200, false})
    end

    test "is nothing at all where it never was, nor of a node it never had", ctx do
      %{one: one, two: two} = ctx
      gone = let_go!(ctx, one, two)
      [network, _second] = one.networks
      never = network!(one.credential)

      ask_all = fn ->
        for {network, node} <- [
              {never, gone.laptop.id},
              {network, two.server},
              {network, ctx.gateway},
              {network, UUIDv7.generate()}
            ] do
          base = "/networks/#{network}"
          path = %{node_id: node, service_id: gone.servers, expires_at: in_an_hour()}
          ask(one, :get, "#{base}/nodes/#{node}/world", 404)
          ask(one, :get, "#{base}/timeline?node_id=#{node}", 404)
          ask(one, :put, "#{base}/nodes/#{node}/services/80", 404, %{kind: "api"})
          ask(one, :post, "#{base}/reach", 404, path)
        end
      end

      ask_all.()
      ask(two, :delete, "/nodes/#{gone.laptop.id}", 200)
      ask_all.()
    end
  end

  describe "taking back the enrolment a shared device joined by" do
    defp take_back(tenant, material) do
      id = material["enrollment_id"]
      answer = call!(tenant.credential, :delete, "/enrollments/#{id}", 200)
      assert Map.keys(answer) == ["id", "node_id", "status"]
      assert answer["id"] == id
      answer
    end

    test "is one tenant's alone, by the first of them or the second", ctx do
      for {leaving, staying} <- both_ways(ctx) do
        laptop = join_laptop!(ctx.one)
        theirs = attach!(%{ctx | laptop: laptop})
        joined = [laptop.material, theirs]
        [material, kept] = if leaving == ctx.one, do: joined, else: Enum.reverse(joined)
        before = addresses(staying, laptop)
        assert before != []

        told = take_back(leaving, material)
        assert {told["status"], told["node_id"]} == {"revoked", laptop.id}
        refute_leaks(told, marks(staying))
        run_jobs()

        assert live_claims(laptop) == [staying.id]
        assert status(laptop) == :active
        assert addresses(leaving, laptop) == []
        assert addresses(staying, laptop) == before

        call!(leaving.credential, :delete, "/enrollments/#{kept["enrollment_id"]}", 404)

        # Again, and once nobody has it, it is told the same.
        written = events(laptop)
        assert take_back(leaving, material) == told
        assert events(laptop) == written
        revoke!(staying, laptop)
        assert status(laptop) == :revoked
        assert take_back(leaving, material) == told
      end
    end

    test "leaves alone a newer enrolment the tenant has it by", ctx do
      old = attach!(ctx)
      revoke!(ctx.two, ctx.laptop)
      run_jobs()
      told = take_back(ctx.two, old)
      new = attach!(ctx)
      before = addresses(ctx.two, ctx.laptop)
      written = events(ctx.laptop)

      assert take_back(ctx.two, old) == told
      assert events(ctx.laptop) == written
      assert live_claims(ctx.laptop) == [ctx.one.id, ctx.two.id]
      assert addresses(ctx.two, ctx.laptop) == before

      assert take_back(ctx.two, new)["status"] == "revoked"
      assert live_claims(ctx.laptop) == [ctx.one.id]
    end
  end

  describe "a tenant that let the device go" do
    test "can have it again, with a new enrolment and not the old one", ctx do
      old = attach!(ctx)
      was = addresses(ctx.two, ctx.laptop)
      revoke!(ctx.two, ctx.laptop)
      run_jobs()

      capture_log(fn ->
        assert {403, %{"error" => "refused"}} = attach(ctx.laptop, old)
      end)

      assert addresses(ctx.two, ctx.laptop) == []
      attach!(ctx)
      assert addresses(ctx.two, ctx.laptop) == was
    end

    test "cannot give it an address again by itself", ctx do
      attach!(ctx)
      revoke!(ctx.two, ctx.laptop)
      run_jobs()
      [network, other] = ctx.two.networks

      # Every way a grant is made: a membership, a reconciliation, a job left
      # from before, and an operator's own.
      call!(ctx.two.credential, :delete, "/networks/#{other}/members/#{ctx.two.person}", 200)
      call!(ctx.two.credential, :put, "/networks/#{other}/members/#{ctx.two.person}", 200)

      assert :ok =
               perform_job(Sixnet.Overlay.GrantWorker, %{
                 "node_id" => ctx.laptop.id,
                 "organization_id" => network
               })

      actor = Actor.system(:test, network_id: network)
      organization = Repo.get!(Sixnet.Overlay.Network, network)

      assert {:error, _refused} =
               Overlay.grant_address(actor, Repo.get!(Node, ctx.laptop.id), organization)

      run_jobs()
      assert addresses(ctx.two, ctx.laptop) == []
      assert length(addresses(ctx.one, ctx.laptop)) == 2
    end
  end

  describe "what the device is told" do
    defp config(laptop) do
      assert {200, config} = as_device(laptop, :get, "/overlay/self/config", %{})
      config
    end

    test "with one tenant, is as it was: one sign-in address and no others", ctx do
      config = config(ctx.laptop)
      assert config["origin"] == ctx.one.origin
      refute Enum.any?(config["grants"], &Map.has_key?(&1, "origin"))
    end

    test "with two, is the same address, and each network's own beside it", ctx do
      before = config(ctx.laptop)
      attach!(ctx)
      config = config(ctx.laptop)

      # The client refuses a document whose address is not the first it had.
      assert config["origin"] == ctx.one.origin
      assert config["gateway"] == before["gateway"]
      by_network = Map.new(config["grants"], &{&1["org_id"], &1["origin"]})

      assert by_network ==
               Map.new(
                 for(tenant <- [ctx.one, ctx.two], id <- tenant.networks, do: {id, tenant.origin})
               )
    end

    test "once the first has let go, never names the second's as the first's", ctx do
      attach!(ctx)
      revoke!(ctx.one, ctx.laptop)
      run_jobs()
      config = config(ctx.laptop)
      refute Map.has_key?(config, "origin")
      assert Enum.map(config["grants"], & &1["origin"]) == [ctx.two.origin, ctx.two.origin]

      assert String.starts_with?(
               config["gateway"]["address"],
               prefix(ctx.two, hd(ctx.two.networks))
             )
    end
  end

  # A second tenant whose network is the older one would be home by prefix.
  test "the device stays at home with the tenant that had it first", ctx do
    laptop = join_laptop!(ctx.two)
    home = config(laptop)["gateway"]["address"]
    assert String.starts_with?(home, prefix(ctx.two, hd(ctx.two.networks)))

    assert {200, _} = attach(laptop, mint!(ctx.one))
    run_jobs()
    assert length(addresses(ctx.one, laptop)) == 2
    assert config(laptop)["gateway"]["address"] == home

    revoke!(ctx.two, laptop)
    run_jobs()

    assert String.starts_with?(
             config(laptop)["gateway"]["address"],
             prefix(ctx.one, hd(ctx.one.networks))
           )
  end

  describe "a kind of service one tenant defined, on a device both have:" do
    # Each tenant has a word of its own, and both have `printer`, with
    # different answers. On the laptop each has an approved service of its own
    # word on the same port as the other's, one of its `printer`, one withdrawn
    # and one waiting; a path to the first; and a refusal at the withdrawn
    # one's port.
    @words %{one: "mimeograph", two: "telautograph"}
    @printer %{one: %{reach: "open"}, two: %{reach: "owner", port: 9101}}

    setup ctx do
      attach!(ctx)

      services =
        for {name, tenant} <- [one: ctx.one, two: ctx.two], into: %{} do
          [network, _other] = tenant.networks
          word = @words[name]
          call!(tenant.credential, :put, "/service-kinds/#{word}", 200, %{reach: "open"})
          call!(tenant.credential, :put, "/service-kinds/printer", 200, @printer[name])
          put = &kind_service!(tenant, ctx.laptop, &1, &2)

          own = put.(9100, word)
          printer = put.(9101, "printer")
          withdrawn = put.(9102, word)
          call!(tenant.credential, :delete, "/networks/#{network}/services/#{withdrawn}", 200)

          path = "/networks/#{network}/nodes/#{ctx.laptop.id}/services/9103"
          %{"id" => waiting} = call!(tenant.credential, :put, path, 200, %{kind: word})

          call!(tenant.credential, :post, "/networks/#{network}/reach", 201, %{
            node_id: tenant.server,
            service_id: own,
            expires_at: in_an_hour()
          })

          place = fn node ->
            NodeGrant
            |> Repo.get_by!(node_id: node, organization_id: network)
            |> Repo.preload(:organization)
          end

          refusal =
            reach_refusal_fixture(
              Repo.get!(Node, ctx.laptop.id),
              place.(tenant.server),
              place.(ctx.laptop.id),
              port: 9102
            )

          {name,
           %{
             own: own,
             printer: printer,
             withdrawn: withdrawn,
             waiting: waiting,
             refusal: refusal.id
           }}
        end

      run_jobs()
      %{services: services}
    end

    defp kind_service!(tenant, laptop, port, kind) do
      path = "/networks/#{hd(tenant.networks)}/nodes/#{laptop.id}/services/#{port}"
      %{"id" => id} = call!(tenant.credential, :put, path, 200, %{kind: kind, approve: true})
      id
    end

    defp sides(ctx), do: [{:one, ctx.one, :two, ctx.two}, {:two, ctx.two, :one, ctx.one}]

    test "neither reads the other's word, in any read of any of its networks", ctx do
      for {name, tenant, others, _other} <- sides(ctx) do
        mine = ctx.services[name]
        [first, _second] = tenant.networks

        reads =
          for network <- tenant.networks,
              path <- [
                "",
                "/nodes",
                "/nodes/#{ctx.laptop.id}",
                "/nodes/#{ctx.laptop.id}/world",
                "/services",
                "/services?node_id=#{ctx.laptop.id}",
                "/services?kind=#{@words[others]}",
                "/services?kind=printer",
                "/reach",
                "/refusals",
                "/exits",
                "/map",
                "/health",
                "/timeline",
                "/timeline?limit=200",
                "/traffic?machine=#{ctx.laptop.id}&window=1h&top=5",
                "/check?from=#{tenant.server}&to=#{ctx.laptop.id}&port=9100",
                "/check?from=#{tenant.server}&to=#{ctx.laptop.id}&port=9102"
              ],
              do: "/networks/#{network}#{path}"

        by_id =
          for path <- [
                "/services/#{mine.own}",
                "/services/#{mine.printer}",
                "/services/#{mine.withdrawn}",
                "/services/#{mine.waiting}",
                "/services/#{mine.own}/lease-request",
                "/refusals/#{mine.refusal}"
              ],
              do: "/networks/#{first}#{path}"

        own = ["/service-kinds", "/service-kinds/printer", "/events?after=0&limit=500"]

        answers =
          for path <- reads ++ by_id ++ own do
            conn = call(tenant.credential, :get, path, %{}, acting(tenant.person))
            assert conn.status == 200, path <> " " <> conn.resp_body
            # The word is asked for in two of them, and is in no answer.
            refute conn.resp_body =~ @words[others], "#{path} names it: #{conn.resp_body}"
            {path, conn.resp_body}
          end

        # Its own word is in what it reads, so the search above is of answers
        # that carry kinds: its services, the refusal's page and its own
        # definitions. (The timeline names a service by its id and carries no
        # kind, of anybody's.)
        for path <- [
              "/networks/#{first}/services",
              "/networks/#{first}/refusals/#{mine.refusal}",
              "/service-kinds"
            ] do
          {^path, body} = List.keyfind(answers, path, 0)
          assert body =~ @words[name], "#{path} does not carry its own word: #{body}"
        end

        # And the other's definition is not found, by its name or in the list.
        assert call!(tenant.credential, :get, "/service-kinds/#{@words[others]}", 404) ==
                 %{"error" => "not_found"}

        assert Enum.sort(
                 for(
                   kind <- call!(tenant.credential, :get, "/service-kinds", 200)["kinds"],
                   do: kind["name"]
                 )
               ) == Enum.sort([@words[name], "printer"])
      end
    end

    test "nor in what its own calls are refused with", ctx do
      for {name, tenant, others, _other} <- sides(ctx) do
        [network, _second] = tenant.networks
        services = "/networks/#{network}/nodes/#{ctx.laptop.id}/services"

        refusals =
          [
            # The other's word, on a free port and on the port the other's holds.
            {:put, "#{services}/9200", %{kind: @words[others]}},
            {:put, "#{services}/9100", %{kind: @words[others]}},
            {:put, "#{services}/9200", %{kind: @words[others], approve: true}},
            # Another kind on a port of its own that is taken, live and withdrawn.
            {:put, "#{services}/9100", %{kind: "api"}},
            {:put, "#{services}/9102", %{kind: "api"}},
            {:post, "/networks/#{network}/refusals/#{ctx.services[name].refusal}/allow",
             %{kind: "api", reach: "all_my_machines"}},
            {:put, "/service-kinds/#{@words[others]}", %{reach: "team"}},
            {:delete, "/service-kinds/#{@words[others]}", %{}}
          ]

        answers =
          for {verb, path, body} <- refusals do
            conn = call(tenant.credential, verb, path, body, acting(tenant.person))
            assert conn.status in 400..499, "#{verb} #{path} #{conn.resp_body}"
            # Only the word the caller itself sent back to it, never another's.
            refute conn.resp_body =~ @words[others], "#{path} names it: #{conn.resp_body}"
            {conn.status, Jason.decode!(conn.resp_body)}
          end

        assert Enum.take(answers, 3) == List.duplicate({422, %{"error" => "invalid"}}, 3)

        # What holds its own port is said in its own word.
        assert Enum.at(answers, 3) ==
                 {409, %{"error" => "port_taken", "kind" => @words[name], "destination" => nil}}

        assert Enum.at(answers, 4) ==
                 {409, %{"error" => "port_taken", "kind" => @words[name], "withdrawn" => true}}
      end
    end

    test "a port the other's kind holds on the device is free in its own network: no port_taken",
         ctx do
      # Both hold 9100 already, each in its own network, each of its own kind:
      # a service is one node's, in one network, on one port. So what a tenant
      # is told holds a port is always a service of its own.
      for {name, tenant, _others, _other} <- sides(ctx) do
        assert %{"kind" => kind, "port" => 9100, "state" => "approved"} =
                 call!(
                   tenant.credential,
                   :get,
                   "/networks/#{hd(tenant.networks)}/services/#{ctx.services[name].own}",
                   200
                 )

        assert kind == @words[name]
      end

      # And a port only the other holds takes whatever this one puts there.
      [network, _second] = ctx.one.networks
      two_only = kind_service!(ctx.two, ctx.laptop, 9300, "telautograph")
      path = "/networks/#{network}/nodes/#{ctx.laptop.id}/services/9300"

      assert %{"kind" => "mimeograph", "state" => "declared", "id" => id} =
               call!(ctx.one.credential, :put, path, 200, %{kind: "mimeograph"})

      assert id != two_only
    end

    test "each has its own `printer`, with its own answers, and neither moves the other's", ctx do
      for {name, tenant, _others, _other} <- sides(ctx) do
        reach = @printer[name].reach
        port = @printer[name][:port]

        assert %{"reach" => ^reach, "port" => ^port} =
                 call!(tenant.credential, :get, "/service-kinds/printer", 200)

        assert [%{"id" => id}] =
                 for(
                   network <- tenant.networks,
                   service <-
                     call!(
                       tenant.credential,
                       :get,
                       "/networks/#{network}/services?kind=printer",
                       200
                     )[
                       "services"
                     ],
                   do: service
                 )

        assert id == ctx.services[name].printer
        assert %NodeService{kind: "printer", reach: ^reach} = Repo.get!(NodeService, id)
      end

      # One retires its own; the other's takes a new service still.
      call!(ctx.one.credential, :delete, "/service-kinds/printer", 200)

      assert %{"state" => "defined"} =
               call!(ctx.two.credential, :get, "/service-kinds/printer", 200)

      server = "/networks/#{hd(ctx.two.networks)}/nodes/#{ctx.two.server}/services/9101"

      assert %{"kind" => "printer"} =
               call!(ctx.two.credential, :put, server, 200, %{kind: "printer"})
    end

    test "the device's own document carries both tenants' words: they are its own services",
         ctx do
      assert {200, config} = as_device(ctx.laptop, :get, "/overlay/self/config", %{})
      slug = fn tenant -> read(tenant, "")["slug"] end
      [one, two] = [slug.(ctx.one), slug.(ctx.two)]

      told =
        for service <- config["services"],
            do: {service["org"], service["kind"], service["port"], service["state"]}

      assert Enum.sort(told) ==
               Enum.sort([
                 {one, "mimeograph", 9100, "approved"},
                 {one, "printer", 9101, "approved"},
                 {one, "mimeograph", 9103, "declared"},
                 {two, "telautograph", 9100, "approved"},
                 {two, "printer", 9101, "approved"},
                 {two, "telautograph", 9103, "declared"}
               ])

      # The two `printer`s are two entries, apart in everything that says whose
      # each is: the organization, the device's address in it, and the id.
      assert [mine, theirs] = Enum.filter(config["services"], &(&1["kind"] == "printer"))

      for key <- ~w(org address id) do
        assert mine[key] != theirs[key], key
      end

      assert Enum.sort([mine["id"], theirs["id"]]) ==
               Enum.sort([ctx.services.one.printer, ctx.services.two.printer])

      # No tenant reads that document. What each reads of the device's
      # configuration is cut to its own networks, and has its own word alone.
      for {name, tenant, others, _other} <- sides(ctx) do
        %{"config" => %{"rendered" => rendered}, "world" => world} =
          read(tenant, "/nodes/#{ctx.laptop.id}/world")

        kinds = for service <- rendered["services"], do: service["kind"]
        assert Enum.sort(Enum.uniq(kinds)) == Enum.sort([@words[name], "printer"])
        assert length(kinds) == 3
        refute Jason.encode!(rendered) =~ @words[others]
        # The World carries no kind at all, of anybody's.
        refute Jason.encode!(world) =~ @words[name]
      end
    end
  end
end
