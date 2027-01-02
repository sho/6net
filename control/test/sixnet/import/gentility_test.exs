defmodule Sixnet.Import.GentilityTest do
  @moduledoc """
  The import against a whole synthetic source: see `Sixnet.GentilitySource`.

  The source is made once and copied for each test, so a test may spoil its
  own.
  """

  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import ExUnit.CaptureIO
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.GentilitySource
  alias Sixnet.Import.Gentility
  alias Sixnet.Import.Gentility.Error
  alias Sixnet.Import.Gentility.Scrub
  alias Sixnet.Import.Gentility.Source
  alias Sixnet.Import.Gentility.Tables
  alias Sixnet.Import.Gentility.Verify
  alias Sixnet.Overlay
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.EgressFact
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentMaterial
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Head.Cursor
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeReducer
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachRefusalMute
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Traffic.Bucket
  alias Sixnet.Overlay.Traffic.CoverageBucket
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants

  @platform "00000000-0000-7000-8000-000000000000"
  @origin "https://login.example.com"
  @imported ~w(networks subjects memberships node_claims)

  setup_all do
    previous = Application.get_env(:sixnet, :login_origin)
    runners = Application.get_env(:sixnet, ComputerRunners)
    Application.put_env(:sixnet, :login_origin, @origin)

    on_exit(fn ->
      GentilitySource.drop!()
      Application.put_env(:sixnet, :login_origin, previous)
      Application.put_env(:sixnet, ComputerRunners, runners)
    end)

    %{there: GentilitySource.template!(&build/0)}
  end

  setup do
    GentilitySource.reset!()
    System.put_env("SOURCE_DATABASE_URL", GentilitySource.url())
    System.put_env("SOURCE_CLOAK_KEY", GentilitySource.key())

    on_exit(fn ->
      System.delete_env("SOURCE_DATABASE_URL")
      System.delete_env("SOURCE_CLOAK_KEY")
    end)

    {:ok, tenant, credential} = Tenants.create("gentility")
    %{tenant: tenant, credential: credential}
  end

  # ── What Gentility holds ──────────────────────────────────────────────────

  defp build do
    platform!()
    tenant = credential!()
    [one, two, closed] = for _n <- 1..3, do: network!(tenant)
    for network <- [one, two, closed], do: place_gateway!(tenant, network)
    [waiting | _rest] = Repo.all_by(Enrollment, organization_id: one)

    %EnrollmentMaterial{}
    |> EnrollmentMaterial.changeset(%{
      enrollment_id: waiting.id,
      ciphertext: %{"preauth_key" => "hskey-auth-waiting"},
      expires_at: DateTime.add(DateTime.utc_now(), 600)
    })
    |> Repo.insert!()

    ada = member!(tenant, one)
    call!(tenant, :put, "/networks/#{two}/members/#{ada}", 200)
    laptop = node!(one, %{user_id: ada})
    {:ok, _grant} = Overlay.grant_address(system(two), fetch_node(laptop), network(two))
    laptop_credential = node_credential!(laptop)

    server = enrolled!(tenant, one)
    ssh = service!(tenant, one, server, 22, "ssh")
    operator = UUIDv7.generate()
    by_operator = %{basis: "machine_operator", basis_ref: operator, expires_at: nil}
    reach!(tenant, one, laptop, ssh, by_operator)

    web = service!(tenant, one, server, 8080)
    reach!(tenant, one, laptop, web, %{expires_at: in_an_hour()})

    door = %{kind: "desk", desk_machine_id: UUIDv7.generate(), approve: "desk_door"}
    call!(tenant, :put, "/networks/#{one}/nodes/#{server}/services/7443", 200, door)

    relay = machine_node!(tenant, one)
    exit = service!(tenant, one, relay, 8443, "egress")
    call!(tenant, :put, "/networks/#{one}/exit", 200, %{service_id: exit})
    hosts = %{hosts: ["*.github.com"]}
    call!(tenant, :put, "/networks/#{one}/exit/allowed-hosts", 200, hosts)

    {run, case_node} = run!(tenant, one)
    reach!(tenant, one, case_node, exit, %{expires_at: in_an_hour()})

    site = site_computer!(tenant, one)
    call!(tenant, :put, "/networks/#{one}/site-runtime", 200)

    gone = enrolled!(tenant, two)
    call!(tenant, :delete, "/networks/#{two}/nodes/#{gone}", 200, %{reason: "sold"})

    shut = node!(closed, %{user_id: member!(tenant, closed)})
    runner = runner_host!()

    render_all()
    call!(tenant, :put, "/networks/#{closed}/closure", 200)
    observe!(one, laptop, server, relay, exit, run, ada)
    render_all()

    %{
      one: one,
      two: two,
      closed: closed,
      ada: ada,
      laptop: laptop,
      laptop_credential: laptop_credential,
      laptop_address: address!(one, laptop),
      server: server,
      ssh: ssh,
      operator: operator,
      exit: exit,
      site: site.node.id,
      gone: gone,
      shut: shut,
      runner: runner,
      gateway: Platform.gateway_node().id,
      ca: Repo.one!(CAKey),
      prefixes: for(id <- [one, two, closed, @platform], do: {id, network(id).overlay_prefix}),
      material: Repo.all(EnrollmentMaterial) |> Map.new(&{&1.enrollment_id, &1.ciphertext})
    }
  end

  defp system(network), do: Actor.system(:test, network_id: network)
  defp fetch_node(id), do: Repo.get!(Node, id)
  defp network(id), do: Repo.get!(Network, id)

  defp enrolled!(tenant, network) do
    computer_node!(network, machine!(tenant, network), nil).node.id
  end

  defp reach!(tenant, network, from, service, extra) do
    body = Map.merge(%{node_id: from, service_id: service}, extra)
    call!(tenant, :post, "/networks/#{network}/reach", 201, body)
  end

  defp run!(tenant, network) do
    run = UUIDv7.generate()
    body = %{kind: "runtime", label: "sprite"}
    call!(tenant, :put, "/networks/#{network}/subjects/#{run}", 200, body)
    node = node!(network, %{case_runtime_id: run})
    token = %{jti: "jti-1", case_runtime_id: run}
    {:ok, _node} = Overlay.issue_runtime_token(system(network), fetch_node(node), token)
    {run, node}
  end

  # A computer runner's host is a machine of the platform's, with its door.
  defp runner_host! do
    {node, _grant} = machine_node_fixture(platform_scope(overlay_scope_fixture()))
    register_runner!(node.id)
    {:ok, %NodeService{status: :approved}} = Platform.place_runner(Actor.system(:test), node)
    node.id
  end

  defp register_runner!(node_id) do
    runners = Jason.encode!([%{id: "test-runner", node_id: node_id}])
    Application.put_env(:sixnet, ComputerRunners, runners: runners, retired: "")
  end

  # What nodes, gateways and the head report, one of each.
  defp observe!(network, laptop, server, relay, exit, run, person) do
    at = DateTime.utc_now()

    hour =
      %{DateTime.truncate(at, :second) | minute: 0, second: 0} |> DateTime.add(0, :microsecond)

    hour = %{hour | microsecond: {0, 6}}
    presence_fixture(fetch_node(laptop), %{version: "1.0.0", capver: 1})

    bucket = %{bucket_start: hour, bucket_seconds: 3600, reporter_node_id: server}
    Repo.insert!(struct!(CoverageBucket, Map.put(bucket, :seconds_seen, 60)))

    Repo.insert!(
      struct!(
        Bucket,
        Map.merge(bucket, %{
          organization_id: network,
          peer_node_id: laptop,
          peer_address: address!(network, laptop),
          rx_bytes: 10,
          tx_bytes: 20,
          seconds_seen: 60
        })
      )
    )

    fact = %{
      organization_id: network,
      relay_node_id: relay,
      case_runtime_id: run,
      service_id: exit
    }

    admitted =
      Repo.insert!(
        struct!(
          EgressFact,
          Map.merge(fact, %{
            kind: :admit,
            decision: :admit,
            host: "api.github.com",
            port: 443,
            resolved_addresses: [%Postgrex.INET{address: {192, 0, 2, 1}, netmask: 32}]
          })
        )
      )

    closed = %{kind: :closed, admit_fact_id: admitted.id, close_reason: "done"}
    Repo.insert!(struct!(EgressFact, Map.merge(fact, closed)))

    [from, to] =
      for id <- [laptop, server],
          do:
            Repo.get_by!(NodeGrant, node_id: id, organization_id: network)
            |> Repo.preload(:organization)

    reach_refusal_fixture(fetch_node(server), from, to)

    Repo.insert!(%ReachRefusalMute{
      protocol: :tcp,
      port: 9,
      user_id: person,
      organization_id: network,
      source_node_id: laptop,
      destination_node_id: server
    })

    seq = Repo.aggregate(Overlay.Change, :max, :seq)
    Repo.insert!(%Cursor{head_id: "head-1", acked_seq: seq, served_at: at})
  end

  defp render_all do
    Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

    for %{id: id} <- Repo.all(Node),
        do: :ok = perform_job(RenderWorker, %{node_id: id})
  end

  # ── Helpers ───────────────────────────────────────────────────────────────

  defp counts do
    Map.new(@imported ++ Tables.names(), fn table ->
      {table, Repo.query!("SELECT count(*) FROM #{table}").rows |> hd() |> hd()}
    end)
  end

  defp import!(tenant, opts \\ []) do
    assert {:ok, report} = Gentility.run(tenant.id, opts)
    report
  end

  defp verify!(tenant, opts \\ []) do
    assert {:ok, report} = Verify.run(tenant.id, opts)
    report
  end

  # Where a table's rows are not the same, and nothing for a table they are.
  defp unequal(report),
    do: Enum.reject(report.tables, &(&1.missing == 0 and &1.extra == 0 and &1.changed == 0))

  # Every text a person or a program could have put an address in.
  defp addresses do
    for table <- @imported ++ Tables.names(),
        %{rows: [[found]]} <-
          [
            Repo.query!(
              "SELECT count(*) FROM #{table} t WHERE t::text LIKE '%example.com%@%' OR t::text LIKE '%@example.com%'"
            )
          ],
        found > 0,
        do: table
  end

  # ── The whole of it ───────────────────────────────────────────────────────

  describe "the import" do
    test "every table of the source has something in it, so nothing here is checked empty" do
      for table <- Tables.names() do
        assert %{rows: [[count]]} = GentilitySource.query!("SELECT count(*) FROM #{table}")
        assert count > 0, "#{table} is empty"
      end
    end

    test "a dry run counts every row and writes none", %{tenant: tenant} do
      before = counts()
      report = import!(tenant, dry_run: true)

      assert report.dry_run
      assert counts() == before

      for {table, read, written} <- report.tables, table in Tables.names() do
        assert %{rows: [[^read]]} = GentilitySource.query!("SELECT count(*) FROM #{table}")
        assert written == read
      end

      assert Repo.get!(Network, @platform).slug == "sixnet"
    end

    test "brings every row and renders every document as it was", ctx do
      %{tenant: tenant, there: there} = ctx
      report = import!(tenant)

      for {table, _read, written} <- report.tables, table in Tables.names() do
        # Each node's claim is one more event than the source has.
        extra = if table == "node_events", do: report.claims, else: 0
        assert %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM #{table}")
        assert count == written + extra, table
      end

      checked = verify!(tenant)
      assert unequal(checked) == []
      assert checked.claims == []
      assert checked.nodes.different == %{}
      assert checked.ok?

      active = Node |> Repo.all_by(status: :active) |> length()
      assert checked.nodes.same + map_size(checked.nodes.without_documents) == active
      assert checked.nodes.without_documents == %{}

      for {id, prefix} <- there.prefixes, do: assert(network(id).overlay_prefix == prefix)
      assert network(there.one).tenant_id == tenant.id
      assert network(@platform).tenant_id == nil
      assert network(there.closed).closed_at
    end

    test "reads an organization's /64 as the first /80 inside it, and its slot with it", ctx do
      %{tenant: tenant} = ctx

      # Gentility's own layout, which the source made here does not have: every
      # organization a whole /64, numbered from 1.
      GentilitySource.query!("""
      WITH ranked AS (SELECT index, row_number() OVER (ORDER BY index) AS rank FROM overlay_prefixes)
      UPDATE overlay_prefixes SET index = ranked.rank
      FROM ranked WHERE overlay_prefixes.index = ranked.index
      """)

      GentilitySource.query!("""
      UPDATE organizations
      SET overlay_prefix = set_masklen(('fd06:6e7:0:' || to_hex(overlay_prefixes.index) || '::')::inet, 64)
      FROM overlay_prefixes WHERE overlay_prefixes.organization_id = organizations.id
      """)

      %{rows: held} =
        GentilitySource.query!(
          "SELECT index, organization_id FROM overlay_prefixes WHERE organization_id IS NOT NULL"
        )

      assert length(held) > 1
      import!(tenant)

      for [old, id] <- held do
        id = Ecto.UUID.load!(id)
        here = %Postgrex.INET{address: {0xFD06, 0x06E7, 0, old, 0, 0, 0, 0}, netmask: 80}

        assert network(id).overlay_prefix == here
        assert Prefix.index_of(here) == {:ok, old * 0x10000}

        assert %{rows: [[^id]]} =
                 Repo.query!(
                   "SELECT organization_id::text FROM overlay_prefixes WHERE index = $1",
                   [old * 0x10000]
                 )
      end

      # No slot is left numbered the old way, and the next organization is
      # given the /80 after the last one's, in the same /64.
      assert %{rows: [[0]]} =
               Repo.query!("SELECT count(*) FROM overlay_prefixes WHERE index < 65536")

      %{rows: [[highest]]} = Repo.query!("SELECT max(index) FROM overlay_prefixes")
      assert rem(highest, 0x10000) == 0

      {:ok, next} = Prefix.ensure(Sixnet.AccountsFixtures.organization_fixture())
      assert Prefix.index_of(next) == {:ok, highest + 1}
    end

    test "gives every node one claim, which its ledger says too", ctx do
      %{tenant: tenant, there: there} = ctx
      import!(tenant)

      for node <- Repo.all(Node) do
        assert [claim] = Repo.all_by(NodeClaim, node_id: node.id)
        assert is_nil(claim.ended_at) == (node.status == :active)

        owner = node.machine_id || node.user_id || node.case_runtime_id
        assert claim.tenant_id == Repo.get!(Subject, owner).tenant_id

        events = NodeEvent |> Repo.all_by(node_id: node.id) |> Enum.sort_by(& &1.seq)
        assert %{claims: [folded]} = NodeReducer.reduce(events)

        for field <- [:id, :tenant_id, :name, :machine_id, :user_id, :claimed_at, :ended_at],
            do: assert(Map.fetch!(folded, field) == Map.fetch!(claim, field))
      end

      assert NodeClaims.live_for(there.gateway, nil)
      assert NodeClaims.claimed_in?(fetch_node(there.laptop), there.two)
      refute NodeClaims.claimed_in?(fetch_node(there.gone), there.two)
      assert %NodeService{} = Grants.gateway_service(there.one)
    end

    test "seals the secrets again under this service's key", %{tenant: tenant, there: there} do
      import!(tenant)

      assert Repo.one!(CAKey).encrypted_private_key == there.ca.encrypted_private_key
      assert Repo.one!(CAKey).certificate_pem == there.ca.certificate_pem

      opened = EnrollmentMaterial |> Repo.all() |> Map.new(&{&1.enrollment_id, &1.ciphertext})
      assert opened == there.material

      %{rows: [[ours]]} = Repo.query!("SELECT encrypted_private_key FROM overlay_ca_keys")

      %{rows: [[theirs]]} =
        GentilitySource.query!("SELECT encrypted_private_key FROM overlay_ca_keys")

      refute ours == theirs
      refute match?({:ok, plain} when is_binary(plain), Sixnet.Vault.decrypt(theirs))
    end

    test "brings nobody's address", %{tenant: tenant, there: there} do
      id = Ecto.UUID.dump!(there.ada)
      address = GentilitySource.address()
      GentilitySource.query!("UPDATE users SET first_name = $1 WHERE id = $2", [address, id])
      import!(tenant)

      assert addresses() == []
      assert Repo.get!(Subject, there.ada).label == "person-" <> String.slice(there.ada, -8, 8)

      assert Repo.query!("SELECT count(*) FROM enrollments WHERE machine_label LIKE '%removed%'").rows !=
               [[0]]

      actors = Repo.all(NodeEvent) |> Enum.map(& &1.actor_principal)
      assert Enum.all?(actors, &(Map.keys(&1) -- ~w(kind id display detail) == []))
    end

    test "leaves a tenant the control API works for", ctx do
      %{tenant: tenant, credential: credential, there: there} = ctx
      import!(tenant)
      platform_head!()
      base = "/networks/#{there.one}"

      assert %{"id" => _, "slug" => _} = call!(credential, :get, base, 200)
      assert %{"nodes" => nodes} = call!(credential, :get, base <> "/nodes", 200)
      assert there.laptop in Enum.map(nodes, & &1["node_id"])

      assert %{"services" => services} = call!(credential, :get, base <> "/services", 200)
      kinds = Enum.map(services, & &1["kind"])
      for kind <- ~w(ssh desk egress site_runtime api), do: assert(kind in kinds)

      assert %{"reach" => paths} = call!(credential, :get, base <> "/reach", 200)
      assert there.operator in Enum.map(paths, & &1["basis_ref"])
      assert "explicit" in Enum.map(paths, & &1["basis"])

      assert there.exit in ids(call!(credential, :get, base <> "/exits", 200))
      assert call!(credential, :get, base <> "/site-runtime", 200)

      body = %{credential: there.laptop_credential}
      path = "/nodes/#{there.laptop}/verify-credential"
      assert call!(credential, :post, path, 200, body)
      wrong = %{credential: elem(Credentials.mint(), 0)}
      assert call(credential, :post, path, wrong).status in [401, 403, 422]

      %{"node_id" => resolved} =
        call!(credential, :get, "/resolve?address=#{there.laptop_address}", 200)

      assert resolved == there.laptop
    end

    test "leaves room for what is new", ctx do
      %{tenant: tenant, credential: credential, there: there} = ctx
      report = import!(tenant)
      platform_head!()

      taken = for {_id, prefix} <- there.prefixes, do: prefix
      network = network!(credential)
      place_gateway!(credential, network)
      refute network(network).overlay_prefix in taken

      for old <- [there.one, network] do
        machine = machine!(credential, old)
        path = "/networks/#{old}/subjects/#{machine}/enrollments"
        assert %{"enrollment" => material} = call!(credential, :post, path, 201)
        "hskey-auth-" <> _ordinal = material["preauth_key"]
        node = register!(material).id
        Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

        assert %{"address" => "fd06:" <> _} =
                 call!(credential, :get, "/networks/#{old}/nodes/#{node}", 200)
      end

      # One revoked key took the next number, not one the source had given.
      used = report.sequences["derp_revocations_seq_seq"]
      [%{id: live} | _rest] = Repo.all_by(Node, status: :active, id: there.server)
      call!(credential, :delete, "/networks/#{there.one}/nodes/#{live}", 200)
      assert Repo.aggregate(Overlay.DerpRevocation, :max, :seq) > used

      assert %{rows: [[cursor]]} = Repo.query!("SELECT max(acked_seq) FROM overlay_head_cursors")
      assert Repo.aggregate(Overlay.Change, :max, :seq) > cursor
    end

    test "blanks an address in an actor's kind, from the column or the principal" do
      blank = %{"kind" => "[address removed]", "display" => "[address removed]"}
      principal = %{"principal" => %{"kind" => "ada@example.com"}}
      assert Scrub.actor(principal, nil, nil, %{}) == blank
      assert Scrub.actor(%{}, "ada@example.com", nil, %{}) == blank
    end

    test "needs only the role the runbook makes, which cannot read an address", ctx do
      role = GentilitySource.name() <> "_reader"
      on_exit(fn -> GentilitySource.drop_role!(role) end)
      GentilitySource.create_role!(role, runbook_grants(role))
      System.put_env("SOURCE_DATABASE_URL", GentilitySource.url(role, "reader"))

      assert_raise Postgrex.Error, ~r/permission denied/, fn ->
        Source.snapshot(&Source.rows(&1, "SELECT email FROM users"))
      end

      import!(ctx.tenant, dry_run: true)
      import!(ctx.tenant)
      assert verify!(ctx.tenant).ok?
    end

    test "brings back a closed organization's members when it reopens", ctx do
      %{tenant: tenant, credential: credential, there: there} = ctx
      import!(tenant)
      [member] = Repo.all_by(Membership, organization_id: there.closed)
      assert member.ended_at == network(there.closed).closed_at

      call!(credential, :delete, "/networks/#{there.closed}/closure", 200)
      assert Repo.reload!(member).ended_at == nil
    end

    test "keeps the one membership that stands", %{tenant: tenant, there: there} do
      [org, user] = Enum.map([there.one, there.ada], &Ecto.UUID.dump!/1)

      for {user, org, id} <- [{user, org, <<1::128>>}, {nil, org, <<2::128>>}] do
        GentilitySource.query!(
          """
          INSERT INTO organization_memberships
            (id, user_id, organization_id, deleted_at, inserted_at, updated_at)
          VALUES ($1, $2, $3, '2026-01-02', '2026-01-01', '2026-01-02')
          """,
          [id, user, org]
        )
      end

      report = import!(tenant)
      assert Enum.any?(report.notes, &(&1 =~ "1 earlier memberships"))
      assert Enum.any?(report.notes, &(&1 =~ "1 memberships name no person"))

      assert [%{ended_at: nil}] =
               Repo.all_by(Membership, user_id: there.ada, organization_id: there.one)

      assert verify!(tenant).ok?
    end
  end

  # The statements as an operator will paste them.
  defp runbook_grants(role) do
    runbook = File.read!(Path.expand("../../../../docs/phase-d-cutover.md", __DIR__))

    for [statement] <- Regex.scan(~r/GRANT SELECT[^;]+;/, runbook),
        do: String.replace(statement, "sixnet_import", role)
  end

  defp ids(%{} = body), do: body |> Map.values() |> Enum.flat_map(&ids/1)
  defp ids(list) when is_list(list), do: Enum.flat_map(list, &ids/1)
  defp ids(value), do: [value]

  # ── What it refuses ───────────────────────────────────────────────────────

  describe "it refuses, and writes nothing," do
    test "a second time", %{tenant: tenant} do
      import!(tenant)
      before = counts()

      for opts <- [[], [dry_run: true]] do
        assert {:error, problems} = Gentility.run(tenant.id, opts)
        assert problems != [] and Enum.all?(problems, &(&1 =~ "not empty"))
      end

      assert counts() == before
      assert verify!(tenant).ok?
    end

    test "an installation another tenant has begun to use", %{tenant: tenant} do
      network!(credential!())
      before = counts()
      assert {:error, [problem | _rest]} = Gentility.run(tenant.id)
      assert problem =~ "1 networks"
      assert counts() == before
    end

    test "an installation that has told its client of a change, or answered one", ctx do
      id = Ecto.UUID.dump!(ctx.tenant.id)

      Repo.query!(
        "INSERT INTO events (tenant_id, network_id, resource, occurred_at) VALUES ($1, $2, 'network', now())",
        [id, Ecto.UUID.dump!(@platform)]
      )

      assert {:error, [problem]} = Gentility.run(ctx.tenant.id)
      assert problem =~ "there are rows in events"

      Repo.query!("DELETE FROM events")

      Repo.query!(
        """
        INSERT INTO idempotency_keys
          (id, tenant_id, key, fingerprint, claimed_at, inserted_at, updated_at)
        VALUES (uuidv7(), $1, 'once', '', now(), now(), now())
        """,
        [id]
      )

      assert {:error, [problem]} = Gentility.run(ctx.tenant.id, dry_run: true)
      assert problem =~ "there are rows in idempotency_keys"
    end

    test "a tenant that is not there, or a word that is no id" do
      assert {:error, ["there is no tenant" <> _]} = Gentility.run(Ecto.UUID.generate())
      assert {:error, ["the tenant's id" <> _]} = Gentility.run("gentility")
    end

    test "an option it does not have, a key among them", %{tenant: tenant} do
      assert_raise ArgumentError, fn -> Gentility.run(tenant.id, source_cloak_key: "x") end
    end

    test "the wrong key, or none", %{tenant: tenant} do
      System.put_env("SOURCE_CLOAK_KEY", Base.encode64(:binary.copy(<<1>>, 32)))
      assert {:error, problems} = Gentility.run(tenant.id, dry_run: true)
      assert "SOURCE_CLOAK_KEY does not open overlay_ca_keys.encrypted_private_key" in problems
      assert "SOURCE_CLOAK_KEY does not open enrollment_material.ciphertext" in problems

      for key <- ["", "c2hvcnQ="] do
        System.put_env("SOURCE_CLOAK_KEY", key)
        error = assert_raise Error, fn -> Gentility.run(tenant.id) end
        assert error.message =~ "SOURCE_CLOAK_KEY"
      end
    end

    test "a source it cannot reach, without saying its password", %{tenant: tenant} do
      System.put_env("SOURCE_DATABASE_URL", "ecto://someone:hunter2@")
      error = assert_raise Error, fn -> Gentility.run(tenant.id) end
      refute error.message =~ "hunter2"
    end

    test "every thing wrong with the source at once", %{tenant: tenant, there: there} do
      before = counts()
      address = GentilitySource.address()
      id = Ecto.UUID.dump!(there.one)
      GentilitySource.query!("UPDATE nodes SET status = 'frozen' WHERE status = 'revoked'")

      GentilitySource.query!(
        "UPDATE node_grants SET dns_label = $1 WHERE host_index = 2 AND organization_id = $2",
        [address, id]
      )

      GentilitySource.query!(
        "UPDATE overlay_prefixes SET organization_id = NULL WHERE organization_id = $1",
        [id]
      )

      GentilitySource.query!("UPDATE overlay_head_cursors SET acked_seq = 1000000")

      for opts <- [[dry_run: true], []] do
        assert {:error, problems} = Gentility.run(tenant.id, opts)
        said = Enum.join(problems, "\n")
        assert said =~ ~s(nodes.status has a value this service does not know: "frozen")
        assert said =~ "node_grants.dns_label holds an email address"
        assert said =~ "has a prefix that overlay_prefixes does not give it"
        assert said =~ "overlay_head_cursors is ahead"
        refute said =~ address
      end

      assert counts() == before
    end

    test "an organization whose slug is not one DNS label, by its id", ctx do
      before = counts()
      said = &"organization #{&1} has a slug that is not one DNS label"

      for slug <- ["first.second", "", String.duplicate("a", 64)],
          id <- [ctx.there.one, @platform] do
        %{rows: [[held]]} =
          GentilitySource.query!("SELECT slug FROM organizations WHERE id = $1", [
            Ecto.UUID.dump!(id)
          ])

        rename =
          &GentilitySource.query!("UPDATE organizations SET slug = $1 WHERE id = $2", [
            &1,
            Ecto.UUID.dump!(id)
          ])

        rename.(slug)

        for opts <- [[dry_run: true], []] do
          assert {:error, [problem]} = Gentility.run(ctx.tenant.id, opts)
          assert problem =~ said.(id)
          refute problem =~ "first"
        end

        rename.(held)
      end

      assert counts() == before
      assert import!(ctx.tenant, dry_run: true)
    end

    # The words a service's kind may be are the nine there have always been,
    # written out here so that what the import takes is not whatever the
    # schema's field happens to load. The source holds some of them, and
    # `brings every row` brings those; any other word stops the import.
    test "a service of a kind that is not one of the nine", %{tenant: tenant} do
      nine = ~w(db preview egress api gateway ssh desk vmrunner site_runtime)
      assert Enum.find(Tables.all(), &(&1.name == "node_services")).enums["kind"] == nine

      %{rows: held} = GentilitySource.query!("SELECT DISTINCT kind FROM node_services")
      assert [first | _] = held = List.flatten(held)
      assert held -- nine == []

      before = counts()
      GentilitySource.query!("UPDATE node_services SET kind = 'printer' WHERE kind = $1", [first])

      for opts <- [[dry_run: true], []] do
        assert {:error, problems} = Gentility.run(tenant.id, opts)

        assert Enum.join(problems, "\n") =~
                 ~s(node_services.kind has a value this service does not know: "printer")
      end

      assert counts() == before
    end

    test "a source whose tables have moved on", %{tenant: tenant} do
      GentilitySource.query!("ALTER TABLE nodes ADD COLUMN colour text")
      assert {:error, [problem]} = Gentility.run(tenant.id)
      assert problem =~ "nodes has different columns"
      assert problem =~ "colour text"
    end

    test "to let the source be written to", %{tenant: tenant} do
      assert_raise Postgrex.Error, ~r/read-only transaction/, fn ->
        Source.snapshot(&Source.rows(&1, "DELETE FROM reach_refusals RETURNING id"))
      end

      assert import!(tenant, dry_run: true)
    end
  end

  # ── What the check finds ──────────────────────────────────────────────────

  describe "the check" do
    test "names a row and a document that are not the source's", ctx do
      %{tenant: tenant, there: there} = ctx
      import!(tenant)

      Repo.query!("UPDATE reach_grants SET status = 'revoked' WHERE basis = 'machine_operator'")
      Repo.query!("DELETE FROM reach_refusals")

      report = verify!(tenant)
      refute report.ok?
      assert [grants, refusals] = report |> unequal() |> Enum.sort_by(& &1.table)
      assert %{table: "reach_grants", changed: 1, missing: 0} = grants
      assert %{table: "reach_refusals", missing: 1, changed: 0} = refusals

      assert %{path: "world.filters"} =
               Enum.find(report.nodes.different[there.server], &(&1.path == "world.filters"))

      printed =
        capture_io(fn ->
          assert_raise RuntimeError, ~r/does not match/, fn ->
            Release.verify_gentility_import(tenant.id)
          end
        end)

      assert printed =~ "node #{there.server} world.filters"
    end

    test "finds a network that asks for approval, which no network of the source does", ctx do
      %{tenant: tenant, there: there} = ctx

      assert %{rows: [[0]]} =
               GentilitySource.query!("""
               SELECT count(*) FROM information_schema.columns
               WHERE table_name = 'organizations' AND column_name = 'device_approval'
               """)

      # The platform's row was here before the import, which says it of that too.
      Repo.query!("UPDATE networks SET device_approval = true")
      import!(tenant)
      assert %{rows: [[false]]} = Repo.query!("SELECT DISTINCT device_approval FROM networks")
      assert unequal(verify!(tenant)) == []

      for id <- [there.one, @platform] do
        asks = fn asks ->
          Repo.query!("UPDATE networks SET device_approval = $1 WHERE id = $2", [
            asks,
            Ecto.UUID.dump!(id)
          ])
        end

        asks.(true)
        report = verify!(tenant)
        refute report.ok?
        assert [%{table: "networks", changed: 1, missing: 0, extra: 0}] = unequal(report)

        asks.(false)
        assert verify!(tenant).ok?
      end
    end

    test "finds a claim that names another enrollment", %{tenant: tenant, there: there} do
      import!(tenant)
      %{id: enrollment} = Repo.get_by!(Enrollment, node_id: there.server)
      claim = Repo.get_by!(NodeClaim, node_id: there.server, enrollment_id: enrollment)

      # One that no claim names: an enrollment is named by one claim at most,
      # and the database refuses a second.
      named = NodeClaim |> Repo.all() |> Enum.map(& &1.enrollment_id)
      other = Enrollment |> Repo.all() |> Enum.find(&(&1.id not in named))

      for enrollment <- [nil, Ecto.UUID.dump!(other.id)] do
        Repo.query!("UPDATE node_claims SET enrollment_id = $1 WHERE id = $2", [
          enrollment,
          Ecto.UUID.dump!(claim.id)
        ])

        report = verify!(tenant)
        assert report.claims == ["1 claims name another enrollment than their node's"]
        refute report.ok?
      end
    end

    test "finds a setting that would move every node", %{tenant: tenant} do
      import!(tenant)
      previous = Application.get_env(:sixnet, Sixnet.Overlay)
      on_exit(fn -> Application.put_env(:sixnet, Sixnet.Overlay, previous) end)

      moved = Keyword.put(previous, :platform_hostname, "elsewhere.internal")
      Application.put_env(:sixnet, Sixnet.Overlay, moved)

      report = verify!(tenant)
      refute report.ok?
      paths = for {_id, found} <- report.nodes.different, %{path: path} <- found, do: path
      assert Enum.uniq(paths) == ["world.dns"]
    end

    test "knows the gateway by any of its own addresses, and no other node's", ctx do
      %{tenant: tenant, there: there} = ctx
      prefix = Map.new(there.prefixes)[there.one]

      %{rows: [[index]]} =
        GentilitySource.query!(
          "SELECT host_index FROM node_grants WHERE node_id = $1 AND organization_id = $2",
          Enum.map([there.gateway, there.one], &Ecto.UUID.dump!/1)
        )

      # Gentility names the gateway by its place in the lowest prefix, which
      # need not be the platform's. The runner's host is told the same, wrongly.
      elsewhere = prefix |> Prefix.address(index) |> Map.fetch!(:address) |> :inet.ntoa()

      for node <- [there.gateway, there.runner] do
        GentilitySource.query!(
          """
          UPDATE node_config_revisions
          SET rendered = jsonb_set(rendered, '{gateway,address}', to_jsonb($1::text))
          WHERE node_id = $2
          """,
          [to_string(elsewhere), Ecto.UUID.dump!(node)]
        )
      end

      import!(tenant)
      report = verify!(tenant)
      assert unequal(report) == []
      assert Enum.any?(report.notes, &(&1 =~ "another of its networks"))
      assert Map.keys(report.nodes.different) == [there.runner]
      assert [%{path: "config.gateway.address"}] = report.nodes.different[there.runner]
    end

    test "tells of another connector build, which is no difference", %{tenant: tenant} do
      GentilitySource.query!("""
      UPDATE node_config_revisions
      SET rendered = jsonb_set(rendered, '{update,min_version}', '"9.9.9"')
      """)

      import!(tenant)
      report = verify!(tenant)
      assert report.ok?
      assert Enum.any?(report.notes, &(&1 =~ ~s(config.update.min_version is "9.9.9")))
    end

    # A source whose renderer is from before a place named its gateway.
    @without_gateways """
    UPDATE node_config_revisions
    SET rendered = jsonb_set(
      rendered,
      '{grants}',
      (SELECT coalesce(jsonb_agg(place - 'gateway_address'), '[]'::jsonb)
         FROM jsonb_array_elements(rendered->'grants') place)
    )
    """

    test "tells of the gateway a place names, where the source's places name none", ctx do
      %{tenant: tenant} = ctx
      GentilitySource.query!(@without_gateways)

      import!(tenant)
      report = verify!(tenant)
      assert report.ok?
      assert report.nodes.different == %{}
      assert Enum.any?(report.notes, &(&1 =~ "config.grants[].gateway_address"))
    end

    test "which hides no other difference of a place", %{tenant: tenant, there: there} do
      GentilitySource.query!(@without_gateways)

      GentilitySource.query!(
        """
        UPDATE node_config_revisions
        SET rendered = jsonb_set(rendered, '{grants,0,label}', '"elsewhere"')
        WHERE node_id = $1
        """,
        [Ecto.UUID.dump!(there.runner)]
      )

      import!(tenant)
      report = verify!(tenant)
      refute report.ok?
      assert Map.keys(report.nodes.different) == [there.runner]

      assert [%{path: "config.grants", source: [gone], target: [new]}] =
               report.nodes.different[there.runner]

      assert gone["label"] == "elsewhere"
      # The place as this image writes it, less the key the source never had.
      refute Map.has_key?(new, "gateway_address")
    end

    test "and a source that names one on a place is compared whole", ctx do
      %{tenant: tenant, there: there} = ctx

      GentilitySource.query!(
        """
        UPDATE node_config_revisions
        SET rendered = jsonb_set(rendered, '{grants,0,gateway_address}', '"fd06:6e7:0:1:9::9"')
        WHERE node_id = $1
        """,
        [Ecto.UUID.dump!(there.runner)]
      )

      import!(tenant)
      report = verify!(tenant)
      refute report.ok?
      assert Map.keys(report.nodes.different) == [there.runner]

      assert [%{path: "config.grants", source: [gone], target: [new]}] =
               report.nodes.different[there.runner]

      assert gone["gateway_address"] == "fd06:6e7:0:1:9::9"
      assert new["gateway_address"] =~ "fd06:"
      refute Enum.any?(report.notes, &(&1 =~ "gateway_address"))
    end

    test "has nothing to check before an import", %{tenant: tenant} do
      assert {:error, [problem]} = Verify.run(tenant.id)
      assert problem =~ "nothing was imported"
    end
  end

  # ── The two choices ───────────────────────────────────────────────────────

  describe "include_platform_gateway: false" do
    test "leaves the platform's network and nodes, and spends what they spent", ctx do
      %{tenant: tenant, there: there} = ctx
      opts = [include_platform_gateway: false]
      import!(tenant, opts)

      assert %{slug: "sixnet", overlay_prefix: nil} = network(@platform)
      refute Repo.get(Node, there.gateway)
      refute Repo.get(Node, there.runner)
      refute Repo.get_by(NodeService, kind: :gateway)
      refute Repo.get_by(Subject, organization_id: @platform)

      # Spent, by nobody now.
      assert %{rows: [[1]]} =
               Repo.query!("SELECT count(*) FROM overlay_prefixes WHERE organization_id IS NULL")

      assert %{rows: [[spent]]} =
               Repo.query!("SELECT count(*) FROM node_grant_slots WHERE node_id IS NULL")

      assert spent > 0

      assert %{rows: [[cursor]]} = Repo.query!("SELECT max(acked_seq) FROM overlay_head_cursors")
      assert Repo.aggregate(Overlay.Change, :max, :seq) >= cursor

      report = verify!(tenant, opts)
      assert unequal(report) == []
      assert report.ok?
      # The closed organization's node: its document is empty, gateway or none.
      assert report.nodes.same == 1
      assert report.nodes.without_documents[there.laptop] == "awaiting_gateway"
    end
  end

  describe "infra_network_id" do
    test "moves the runner's host into the tenant's own network", ctx do
      %{tenant: tenant, there: there} = ctx
      opts = [infra_network_id: there.two]
      report = import!(tenant, opts)
      assert report.moved_hosts == [there.runner]

      assert [%{organization_id: two, kind: :vmrunner, status: :approved, port: 7470}] =
               Repo.all_by(NodeService, node_id: there.runner)
               |> Enum.reject(&(&1.status == :removed))

      assert two == there.two
      assert [%{tenant_id: tenant_id}] = NodeClaims.live(there.runner)
      assert tenant_id == tenant.id

      assert %{status: :inactive} =
               Repo.get_by!(NodeGrant, node_id: there.runner, organization_id: @platform)

      # The gateway has its path there, and nobody else has one.
      [service] = Repo.all_by(NodeService, kind: :vmrunner, organization_id: there.two)
      assert [path] = Repo.all_by(ReachGrant, service_id: service.id, status: :active)
      assert path.grantee_node_id == there.gateway

      checked = verify!(tenant, opts)
      assert unequal(checked) == []
      assert checked.nodes.different == %{}
      assert checked.nodes.moved == [there.runner]
      assert checked.ok?

      # Checked as if nothing had moved, it is found.
      refute verify!(tenant).ok?
    end

    test "places the gateway in a new network that has neither prefix nor gateway", ctx do
      %{tenant: tenant, there: there} = ctx
      infra = new_organization!()
      opts = [infra_network_id: infra]
      before = counts()

      dry = import!(tenant, [dry_run: true] ++ opts)
      assert dry.moved_hosts == [there.runner]
      assert Enum.any?(dry.notes, &(&1 =~ "the platform's is placed there"))
      assert counts() == before

      assert import!(tenant, opts).moved_hosts == [there.runner]

      # A prefix nobody had, and its slot.
      assert %{overlay_prefix: %Postgrex.INET{} = prefix} = network(infra)
      refute prefix in Enum.map(there.prefixes, &elem(&1, 1))
      {:ok, index} = Prefix.index_of(prefix)

      assert %{rows: [[^index]]} =
               Repo.query!("SELECT index FROM overlay_prefixes WHERE organization_id = $1", [
                 Ecto.UUID.dump!(infra)
               ])

      assert %{node_id: gateway, port: 443} = Grants.gateway_service(infra)
      assert gateway == there.gateway

      door = Repo.get_by!(NodeService, kind: :vmrunner, organization_id: infra)
      assert %{node_id: runner, status: :approved} = door
      assert runner == there.runner
      assert [path] = Repo.all_by(ReachGrant, service_id: door.id, status: :active)
      assert %{grantee_node_id: ^gateway, basis: :platform_default} = path

      assert {:ok, %{world: world, config: config}} = preview(there.runner)
      from = address!(infra, gateway)
      to = address!(infra, there.runner)
      assert world["addresses"] == [to]
      assert [%{"addr" => ^from} | _public] = world["dns"]

      assert %{"src" => from <> "/128", "dst" => to <> "/128", "ports" => [7470]} in world[
               "filters"
             ]

      assert %{"src" => to <> "/128", "dst" => from <> "/128", "ports" => [443]} in world[
               "filters"
             ]

      assert config["gateway"]["address"] == from

      checked = verify!(tenant, opts)
      assert unequal(checked) == []
      assert checked.claims == []
      assert checked.nodes.different == %{}
      assert checked.nodes.moved == [there.runner]
      assert checked.nodes.served == []
      assert checked.ok?
      assert capture_io(fn -> Release.verify_gentility_import(tenant.id, opts) end) =~ "1 moved"

      # What was placed is accounted for, and nothing else about the network is.
      Repo.query!("UPDATE networks SET name = 'another' WHERE id = $1", [Ecto.UUID.dump!(infra)])
      checked = verify!(tenant, opts)
      assert [%{table: "networks", changed: 1}] = unequal(checked)
      refute checked.ok?
    end

    test "finds a moved host that was left without a gateway", ctx do
      %{tenant: tenant, there: there} = ctx
      infra = new_organization!()
      opts = [infra_network_id: infra]
      import!(tenant, opts)

      Repo.query!(
        "UPDATE node_services SET status = 'declared' WHERE kind = 'gateway' AND organization_id = $1",
        [Ecto.UUID.dump!(infra)]
      )

      checked = verify!(tenant, opts)
      refute checked.ok?
      assert [%{target: "awaiting_gateway"}] = checked.nodes.different[there.runner]
    end

    test "serves the nodes that were waiting in that network, and says so", ctx do
      %{tenant: tenant, there: there} = ctx
      infra = without_gateway!(there)
      opts = [infra_network_id: infra]
      import!(tenant, opts)

      assert {:ok, _documents} = preview(there.laptop)
      checked = verify!(tenant, opts)
      assert unequal(checked) == []
      assert checked.nodes.different == %{}
      assert checked.nodes.served == [there.laptop]
      assert checked.ok?

      printed = capture_io(fn -> Release.verify_gentility_import(tenant.id, opts) end)
      assert printed =~ "node #{there.laptop} was waiting for the infra network's gateway"
    end

    test "refuses where there is no gateway it could place", %{tenant: tenant, there: there} do
      infra = new_organization!()
      before = counts()

      GentilitySource.query!(
        "UPDATE node_services SET status = 'declared' WHERE kind = 'gateway' AND organization_id = $1",
        [Ecto.UUID.dump!(@platform)]
      )

      for opts <- [[], [dry_run: true]] do
        opts = [infra_network_id: infra] ++ opts
        assert {:error, [problem]} = Gentility.run(tenant.id, opts)
        assert problem =~ "the platform has none to place"
      end

      assert counts() == before

      # A network that has its gateway needs none placed.
      assert import!(tenant, infra_network_id: there.two, dry_run: true)
    end

    test "refuses a network that cannot have it", %{tenant: tenant, there: there} do
      for {network, said} <- [
            {there.closed, "is closed"},
            {@platform, "not one of the organizations"},
            {Ecto.UUID.generate(), "not one of the organizations"}
          ] do
        assert {:error, [problem]} = Gentility.run(tenant.id, infra_network_id: network)
        assert problem =~ said
      end

      for network <- [there.two, new_organization!()], dry <- [true, false] do
        opts = [infra_network_id: network, include_platform_gateway: false, dry_run: dry]
        assert {:error, [problem]} = Gentility.run(tenant.id, opts)
        assert problem =~ "needs the platform's gateway"
      end
    end

    defp preview(node_id) do
      {:ok, found} = Repo.transact(fn -> {:ok, RenderWorker.preview(node_id)} end)
      found
    end

    # An organization as Gentility makes one: no prefix until its first node.
    defp new_organization! do
      id = UUIDv7.generate()

      GentilitySource.query!(
        """
        INSERT INTO organizations (id, name, slug, inserted_at, updated_at)
        VALUES ($1, 'Runners', 'runners', now(), now())
        """,
        [Ecto.UUID.dump!(id)]
      )

      id
    end

    # The second network, as it was before the gateway was placed there: the
    # laptop has an address in it, and so no document of its own.
    defp without_gateway!(there) do
      [gateway, two, laptop] =
        Enum.map([there.gateway, there.two, there.laptop], &Ecto.UUID.dump!/1)

      %{rows: [[index]]} =
        GentilitySource.query!(
          "SELECT host_index FROM node_grants WHERE node_id = $1 AND organization_id = $2",
          [gateway, two]
        )

      %{address: address} = Prefix.address(Map.new(there.prefixes)[there.two], index)

      services = "SELECT id FROM node_services WHERE node_id = $1 AND organization_id = $2"
      places = "SELECT id FROM node_grants WHERE node_id = $1 AND organization_id = $2"

      paths =
        "SELECT id FROM reach_grants WHERE organization_id = $2 AND (grantee_node_id = $1 OR service_id IN (#{services}))"

      # The ledgers refuse a delete, and this copy of the source is the test's.
      for table <- ["reach_grant_events", "node_service_events", "node_grant_events"],
          do: GentilitySource.query!("ALTER TABLE #{table} DISABLE TRIGGER USER")

      for sql <- [
            "DELETE FROM reach_grant_events WHERE reach_grant_id IN (#{paths})",
            "DELETE FROM reach_grants WHERE id IN (#{paths})",
            "DELETE FROM node_service_events WHERE node_service_id IN (#{services})",
            "DELETE FROM node_services WHERE id IN (#{services})",
            "DELETE FROM node_grant_events WHERE node_grant_id IN (#{places})",
            "DELETE FROM node_grants WHERE id IN (#{places})"
          ],
          do: GentilitySource.query!(sql, [gateway, two])

      # Nor was the gateway told of an address there.
      GentilitySource.query!(
        """
        UPDATE world_revisions SET rendered = rendered || jsonb_build_object(
          'addresses', (rendered->'addresses') - $2::text,
          'dns', jsonb_path_query_array(rendered->'dns', '$[*] ? (@.addr != $gone)',
                                        jsonb_build_object('gone', $2::text)))
        WHERE node_id = $1
        """,
        [gateway, address |> :inet.ntoa() |> to_string()]
      )

      for table <- ["world_revisions", "node_config_revisions"],
          do: GentilitySource.query!("DELETE FROM #{table} WHERE node_id = $1", [laptop])

      GentilitySource.query!(
        "UPDATE overlay_render_marks SET outcome = 'awaiting_gateway' WHERE node_id = $1",
        [laptop]
      )

      there.two
    end
  end

  # ── The commands ──────────────────────────────────────────────────────────

  describe "the release commands" do
    test "say what they did, and nothing that is secret", %{tenant: tenant, there: there} do
      dry = capture_io(fn -> Release.import_gentility(tenant.id, dry_run: true) end)
      assert dry =~ "Nothing was written."

      done = capture_io(fn -> Release.import_gentility(tenant.id) end)
      assert done =~ "Imported."
      assert done =~ ~r/^nodes +\d+ +\d+$/m

      checked = capture_io(fn -> Release.verify_gentility_import(tenant.id) end)
      assert checked =~ " 0 different"

      for secret <- [
            GentilitySource.key(),
            GentilitySource.address(),
            there.laptop_credential,
            "PRIVATE KEY",
            "hskey-auth"
          ],
          printed <- [dry, done, checked],
          do: refute(printed =~ secret)

      assert_raise RuntimeError, ~r/not empty/, fn -> Release.import_gentility(tenant.id) end
    end
  end
end
