defmodule SixnetAccounts.E2E.TwoOrgsTest do
  @moduledoc """
  The integration test of the design's section 5, every step of it, sharing and
  a device in both tenants included. A control run beside it withholds one membership command, and
  must fail at step 5.

  Real: a control plane built from `control/` as a release, running as its
  own process with its own database; this service's endpoint on a real port,
  which the CLI's calls reach over HTTP; all HTTP between the two; both
  databases. Stood in for: the head, which answers `POST /api/v1/preauthkey`,
  and the devices, which the head reports to the control plane as it would
  when they register. Ada's laptop also calls the control plane itself, on the
  listener devices use, with the address the gateway would sign for it.

  Between this service and the control plane, every answer to a changing call
  is lost the first time, so it passes only if each is recovered.

  Run it with `test/e2e/run`, which builds and starts a throwaway control
  plane, gives the test what it needs to reach it, and removes it afterwards.
  """

  use SixnetAccountsWeb.ConnCase, async: false

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Cli.Absences
  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Direct
  alias SixnetAccounts.Control.Events
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Approval
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.Inspection
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccounts.Orgs.Share

  @moduletag :e2e
  @moduletag :unboxed
  @moduletag timeout: 300_000

  @attach "/overlay/enroll/attach"

  defmodule Lossy do
    @moduledoc "Forwards each call to the control plane, and loses the first answer to every key."

    def start(url) do
      state = %{url: url, seen: MapSet.new(), lost: [], losing: true}
      Agent.start_link(fn -> state end, name: __MODULE__)
    end

    @doc "Loses no answer from here on."
    def lose_no_more, do: Agent.update(__MODULE__, &%{&1 | losing: false})

    def lost, do: Agent.get(__MODULE__, & &1.lost)

    def call(conn) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      key = conn |> Plug.Conn.get_req_header("idempotency-key") |> List.first()
      url = Agent.get(__MODULE__, & &1.url)
      query = if conn.query_string == "", do: "", else: "?" <> conn.query_string

      headers =
        for {name, value} <- conn.req_headers,
            name in ~w(authorization accept content-type idempotency-key) or
              String.starts_with?(name, "x-sixnet-actor-"),
            do: {name, value}

      response =
        Req.request!(
          method: conn.method,
          url: url <> conn.request_path <> query,
          headers: headers,
          body: body,
          retry: false,
          redirect: false,
          decode_body: false
        )

      first? =
        key != nil and
          Agent.get_and_update(__MODULE__, fn state ->
            if key in state.seen or not state.losing do
              {false, state}
            else
              lost = [{conn.method, conn.request_path} | state.lost]
              {true, %{state | seen: MapSet.put(state.seen, key), lost: lost}}
            end
          end)

      if first? do
        Req.Test.transport_error(conn, :timeout)
      else
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(response.status, response.body)
      end
    end
  end

  defmodule Head do
    @moduledoc """
    The head, as the control plane calls it. It mints a key `hskey-auth-N`
    whose id is `pak-N`, so a device stand-in knows the id to report. It keeps
    the ids of the keys it was asked to delete.
    """

    def start, do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def withdrawn, do: Agent.get(__MODULE__, & &1)

    @behaviour Plug

    import Plug.Conn

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(%{method: "POST", request_path: "/api/v1/preauthkey"} = conn, _opts) do
      n = System.unique_integer([:positive, :monotonic])
      expiration = DateTime.utc_now() |> DateTime.add(600) |> DateTime.to_iso8601()
      key = %{"id" => "pak-#{n}", "key" => "hskey-auth-#{n}", "expiration" => expiration}
      reply(conn, %{"preAuthKey" => key})
    end

    def call(%{method: "DELETE", request_path: "/api/v1/preauthkey"} = conn, _opts) do
      %{query_params: %{"id" => id}} = conn = fetch_query_params(conn)
      Agent.update(__MODULE__, &[id | &1])
      reply(conn, %{})
    end

    def call(conn, _opts), do: reply(conn, %{})

    defp reply(conn, body) do
      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  setup do
    control = System.fetch_env!("E2E_CONTROL_URL")
    head_port = "E2E_HEAD_PORT" |> System.fetch_env!() |> String.to_integer()
    {:ok, _agent} = Head.start()
    start_supervised!({Bandit, plug: Head, ip: :loopback, port: head_port}, id: :head)

    accounts =
      start_supervised!(
        {Bandit, plug: SixnetAccountsWeb.Endpoint, ip: :loopback, port: 0},
        id: :accounts
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(accounts)

    {:ok, _agent} = Lossy.start(control)

    ControlStub.configure(
      base_url: control,
      credential: System.fetch_env!("E2E_NATIVE_CREDENTIAL"),
      plug: &Lossy.call/1
    )

    # As in use: an enrolment waits ten seconds for the person's lanes.
    was = Application.get_env(:sixnet_accounts, SixnetAccounts.Cli.Enrolling)
    Application.put_env(:sixnet_accounts, SixnetAccounts.Cli.Enrolling, settle_ms: 10_000)
    on_exit(fn -> Application.put_env(:sixnet_accounts, SixnetAccounts.Cli.Enrolling, was) end)

    place_gateway!()

    %{
      accounts: "http://127.0.0.1:#{port}",
      one: %{credential: System.fetch_env!("E2E_ONE_CREDENTIAL")},
      native: %{credential: System.fetch_env!("E2E_NATIVE_CREDENTIAL")}
    }
  end

  ## The control plane, as a tenant and as the head

  defp api(tenant, method, path, body \\ nil) do
    key = if method != :get, do: [{"idempotency-key", "e2e-#{UUIDv7.generate()}"}], else: []

    response =
      Req.request!(
        method: method,
        url: System.fetch_env!("E2E_CONTROL_URL") <> "/api/v1" <> path,
        headers: [{"authorization", "Bearer " <> tenant.credential} | key],
        json: body,
        retry: false
      )

    {response.status, response.body}
  end

  defp api!(tenant, method, path, status, body \\ nil) do
    assert {^status, answer} = api(tenant, method, path, body), "#{method} #{path}"
    answer
  end

  defp as_head(method, path, body) do
    response =
      Req.request!(
        method: method,
        url: System.fetch_env!("E2E_CONTROL_URL") <> "/overlay/head" <> path,
        headers: [{"authorization", "Bearer " <> System.fetch_env!("E2E_HEAD_SECRET")}],
        json: body,
        retry: false
      )

    {response.status, response.body}
  end

  # A device's own call, as the gateway forwards it: the address it came from,
  # signed, and the device's credential once it has one.
  defp as_device(address, credential, method, path, body \\ nil) do
    peer = address |> String.split("/") |> hd()
    at = System.system_time(:second)

    signature =
      :hmac
      |> :crypto.mac(:sha256, System.fetch_env!("E2E_INGRESS_SECRET"), "#{peer}:#{at}")
      |> Base.url_encode64(padding: false)

    response =
      Req.request!(
        method: method,
        url: System.fetch_env!("E2E_NODE_URL") <> path,
        headers:
          [
            {"x-overlay-peer", peer},
            {"x-overlay-peer-ts", "#{at}"},
            {"x-overlay-peer-sig", signature},
            {"x-node-capver", "2"}
          ] ++ if(credential, do: [{"authorization", "Bearer " <> credential}], else: []),
        json: body,
        retry: false
      )

    {response.status, response.body}
  end

  # A device registers with this material: the head reports it.
  defp register(%{"preauth_key" => "hskey-auth-" <> n}) do
    u = System.unique_integer([:positive])

    as_head(:post, "/register", %{
      preauth_key_id: "pak-" <> n,
      node_key: "nodekey:#{u}",
      machine_key: "mkey:#{u}",
      head_node_id: "hn-#{u}"
    })
  end

  defp register!(material) do
    assert {200, %{"node_id" => node}} = register(material)
    node
  end

  defp release_command(expression) do
    {output, 0} =
      System.cmd(System.fetch_env!("E2E_CONTROL_COMMAND"), ["eval", expression],
        stderr_to_stdout: true
      )

    output
  end

  # The installation's gateway (G3): the operator mints its key, the gateway
  # joins with it, and the same command then places it.
  defp place_gateway! do
    file = System.fetch_env!("E2E_GATEWAY_FILE")
    bootstrap = ~s|Sixnet.Release.bootstrap_gateway("#{file}")|

    unless release_command(bootstrap) =~ "already in place" do
      %{"OVERLAY_PREAUTH_KEY" => key} =
        for line <- file |> File.read!() |> String.split("\n", trim: true),
            not String.starts_with?(line, "#"),
            into: %{},
            do: line |> String.split("=", parts: 2) |> List.to_tuple()

      register!(%{"preauth_key" => key})
      eventually(fn -> release_command(bootstrap) =~ ~r/gateway (placed|already in place)/ end)
    end
  end

  defp eventually(fun, tries \\ 100) do
    case fun.() do
      falsy when falsy in [nil, false] and tries > 0 ->
        Process.sleep(200)
        eventually(fun, tries - 1)

      falsy when falsy in [nil, false] ->
        flunk("it did not happen")

      result ->
        result
    end
  end

  # The documents a node was last given, once its World names `fun` true:
  # `fun` is given the World, or the World and the settings.
  defp documents(tenant, network, node, fun \\ fn _world -> true end) do
    eventually(fn ->
      case api(tenant, :get, "/networks/#{network}/nodes/#{node}/world") do
        {200, %{"world" => %{"rendered" => world}, "config" => config}} = _found
        when is_map(world) ->
          config = config && config["rendered"]
          if given?(fun, world, config), do: %{world: world, config: config}

        _not_yet ->
          nil
      end
    end)
  end

  defp given?(fun, world, _config) when is_function(fun, 1), do: fun.(world)

  defp given?(fun, world, config) when is_function(fun, 2),
    do: is_map(config) and fun.(world, config)

  # The device's addresses are in exactly these organisations' /80s, and its
  # settings name `home`'s gateway.
  defp addressed_in?(world, config, orgs, home) do
    addresses = world["addresses"]

    length(addresses) == length(orgs) and
      Enum.all?(orgs, fn org -> Enum.count(addresses, &in_prefix?(&1, org.prefix)) == 1 end) and
      in_prefix?(config["gateway"]["address"], home.prefix)
  end

  ## Addresses

  defp parse(address) do
    {:ok, ip} =
      address |> String.split("/") |> hd() |> String.to_charlist() |> :inet.parse_address()

    ip
  end

  defp net80(address), do: address |> parse() |> Tuple.to_list() |> Enum.take(5)
  defp in_prefix?(address, prefix), do: net80(address) == net80(prefix)

  ## Paths

  # Where the filters into `dst`'s `port` come from, in a World.
  defp into(world, dst, port) do
    for %{"src" => src, "dst" => to} = filter <- world["filters"],
        parse(to) == parse(dst),
        opens?(filter, port),
        do: parse(src)
  end

  # Whether any filter opens `port` on an address in the organisation's /80.
  defp opened_in?(world, org, port) do
    Enum.any?(world["filters"], &(in_prefix?(&1["dst"], org.prefix) and opens?(&1, port)))
  end

  # A filter names its ports as a list or as ranges. A tenant reads ranges of
  # a device another tenant has too, whichever the head was given: see "One
  # device, two tenants" in control's README.
  defp opens?(%{"ports" => ports}, port), do: port in ports

  defp opens?(%{"port_ranges" => ranges}, port),
    do: Enum.any?(ranges, fn [first, last] -> port in first..last end)

  defp address_in(world, org), do: Enum.find(world["addresses"], &in_prefix?(&1, org.prefix))

  # The gateway's address in an organisation, as the device is told it.
  defp gateway_in(world, org),
    do: world["dns"] |> Enum.map(& &1["addr"]) |> Enum.find(&in_prefix?(&1, org.prefix))

  ## This service

  # Every lane, until nothing is left, as its jobs would.
  defp deliver_all(tries \\ 40) do
    Repo.update_all(from(c in Command, where: c.state in ^Command.unfinished()),
      set: [next_attempt_at: nil]
    )

    lanes =
      Repo.all(
        from(c in Command,
          where: c.state in ^Command.unfinished(),
          distinct: true,
          select: c.lane
        )
      )

    results = for lane <- lanes, do: Lanes.deliver(lane)
    refute :paused in results, State.get().paused_reason || ""

    cond do
      lanes == [] -> :ok
      tries == 0 -> flunk("not delivered: #{inspect(results)}")
      true -> deliver_all(tries - 1)
    end
  end

  defp signed_up(email) do
    conn = sign_in(build_conn(), email)
    {conn, Repo.get_by!(Account, email: email)}
  end

  defp http(url, method, path, opts) do
    response = Req.request!([method: method, url: url <> path, retry: false] ++ opts)
    {response.status, response.body}
  end

  # `6net login`, approved in the person's browser: the CLI's token. On a
  # machine that has joined already the CLI says which node it is. What the
  # page then says is `cli_web_test.exs`'s to check, not a step here.
  defp cli_login!(%{accounts: url}, browser, label, node \\ nil) do
    {200, started} =
      http(url, :post, "/oauth/device_authorization",
        form:
          [client_id: "6net-cli", device_label: label] ++ if(node, do: [node_id: node], else: [])
      )

    page =
      browser |> post("/device", %{"user_code" => started["user_code"]}) |> html_response(200)

    [_all, id] = Regex.run(~r/name="id" value="([^"]+)"/, page)
    assert browser |> post("/device/approve", %{"id" => id}) |> html_response(200) =~ "Approved"

    {200, %{"access_token" => "6nc_" <> _ = token}} =
      http(url, :post, "/oauth/token",
        form: [
          grant_type: "urn:ietf:params:oauth:grant-type:device_code",
          client_id: "6net-cli",
          device_code: started["device_code"]
        ]
      )

    token
  end

  defp cli(%{accounts: url}, token, method, path, opts \\ []) do
    http(
      url,
      method,
      "/cli/v1" <> path,
      [headers: [{"authorization", "Bearer " <> token}]] ++ opts
    )
  end

  # `6net` enrols as the CLI does: the same key until it has an answer.
  defp enrol!(ctx, token, label, tries \\ 10) do
    key = "enrol-#{label}"

    Enum.reduce_while(1..tries, nil, fn _try, _last ->
      case cli(ctx, token, :post, "/devices",
             json: %{label: label},
             headers: [{"authorization", "Bearer " <> token}, {"idempotency-key", key}]
           ) do
        {201, answer} ->
          {:halt, answer}

        {503, %{"error" => error}} when error in ["not_ready", "retry"] ->
          deliver_all()
          {:cont, error}
      end
    end)
    |> tap(&assert(is_map(&1), "not enrolled: #{inspect(&1)}"))
  end

  # Once the queue has given the node its address in the network.
  defp addressed!(tenant, network, node) do
    eventually(fn ->
      match?(
        {200, %{"address" => "fd06:" <> _}},
        api(tenant, :get, "/networks/#{network}/nodes/#{node}")
      )
    end)

    node
  end

  # `6net share`, and the lane delivered as its jobs would.
  defp share!(ctx, token, org, port, kind) do
    assert {200, answer} =
             cli(ctx, token, :put, "/device/shares",
               json: %{org: org.slug, port: port, kind: kind}
             )

    assert %{"org" => %{"id" => org_id}, "port" => ^port, "kind" => ^kind} = answer
    assert org_id == org.id
    assert answer["gateway_access"] == (kind == "api")
    deliver_all()
    answer
  end

  # `6net unshare`.
  defp unshare!(ctx, token, org, port) do
    assert {200, %{"port" => ^port}} =
             cli(ctx, token, :delete, "/device/shares", json: %{org: org.slug, port: port})

    deliver_all()
  end

  defp shares_of(ctx, token, node) do
    assert {200, %{"devices" => listed}} = cli(ctx, token, :get, "/devices")
    listed |> Enum.find(&(&1["node_id"] == node)) |> Map.fetch!("shares")
  end

  ## Tenant `one`

  defp tenant_one!(one) do
    network = UUIDv7.generate()
    base = "/networks/#{network}"
    api!(one, :put, base, 201, %{name: "One", slug: "one-#{System.unique_integer([:positive])}"})

    [from, to] =
      for _n <- 1..2 do
        machine = UUIDv7.generate()
        api!(one, :put, "#{base}/subjects/#{machine}", 200, %{kind: "machine", label: "box"})

        %{"enrollment" => material} =
          api!(one, :post, "#{base}/subjects/#{machine}/enrollments", 201)

        node = register!(material)
        addressed!(one, network, node)
      end

    %{"id" => service} = api!(one, :put, "#{base}/nodes/#{to}/services/8080", 200, %{kind: "api"})
    api!(one, :put, "#{base}/services/#{service}/approval", 200)
    in_an_hour = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

    %{"id" => reach} =
      api!(one, :post, "#{base}/reach", 201, %{
        node_id: from,
        service_id: service,
        expires_at: in_an_hour
      })

    # Approving the service has already opened 8080 on `to` to the gateway, so
    # wait for the path from `from`: an earlier World would differ later.
    [from_address, to_address] =
      for node <- [from, to], do: api!(one, :get, "#{base}/nodes/#{node}", 200)["address"]

    reached = &(parse(from_address) in into(&1, to_address, 8080))
    documents = Map.new([from, to], &{&1, documents(one, network, &1, reached)})

    Map.merge(one, %{
      network: network,
      nodes: [from, to],
      service: service,
      reach: reach,
      documents: documents
    })
  end

  ## A device in both tenants

  # Ada as tenant `one` knows her: a person of its own, with an enrolment for
  # whatever device she brings.
  defp enrolment_of_one!(one, label \\ "Ada") do
    ada = UUIDv7.generate()
    member = "/networks/#{one.network}/members/#{ada}"
    api!(one, :put, "/people/#{ada}", 200, %{label: label})
    api!(one, :put, member, 200)

    %{"enrollment" => material} =
      api!(one, :post, member <> "/enrollments", 201, %{label: "laptop"})

    Map.take(material, ~w(enrollment_id nonce preauth_key))
  end

  # She brings it to `one` with the laptop she has. The first answer is taken
  # as lost, so it is asked for twice.
  defp attach!(one, laptop) do
    %{"preauth_key" => "hskey-auth-" <> n} = material = enrolment_of_one!(one)
    request = Map.take(material, ~w(enrollment_id nonce))
    attach = fn -> as_device(laptop.address, laptop.credential, :post, @attach, request) end
    expected = {200, %{"node_id" => laptop.node, "network_id" => one.network}}
    assert attach.() == expected
    assert attach.() == expected

    # The key that came with it will never be used, so the head forgets it.
    eventually(fn -> ("pak-" <> n) in Head.withdrawn() end)
    addressed!(one, one.network, laptop.node)
  end

  # A network of tenant `one`'s with nothing in it yet.
  defp network_of_one!(one) do
    network = UUIDv7.generate()
    slug = "one-#{System.unique_integer([:positive])}"
    api!(one, :put, "/networks/#{network}", 201, %{name: "One", slug: slug})
    Map.put(one, :network, network)
  end

  # Where a tenant `one` network is, once it has a prefix: its first
  # enrolment places its gateway.
  defp place_of_one(one) do
    %{"prefix" => prefix, "slug" => slug} = api!(one, :get, "/networks/#{one.network}", 200)
    %{id: one.network, slug: slug, prefix: prefix}
  end

  # A device a person of tenant `one`'s joined with, there and nowhere else:
  # registered, addressed, and holding the credential the exchange gave it.
  defp device_of_one!(one, label) do
    material = enrolment_of_one!(one, label)
    node = addressed!(one, one.network, register!(material))
    joined!(one, one.network, node, material)
  end

  # The device once it has joined a network: its address there, the credential
  # it traded its nonce for, and the node the head knows it as.
  defp joined!(tenant, network, node, material) do
    %{"address" => address} = api!(tenant, :get, "/networks/#{network}/nodes/#{node}", 200)

    assert {200, %{"node_id" => ^node, "node_credential" => credential}} =
             as_device(
               address,
               nil,
               :post,
               "/overlay/enroll/exchange",
               Map.take(material, ~w(enrollment_id nonce))
             )

    head_node = documents(tenant, network, node).world["head_node_id"]
    %{node: node, head_node: head_node, address: address, credential: credential}
  end

  # The device says it is there, from its address in one place.
  defp present(device, place) do
    address = address_in(whole_world(device), place)
    assert address, "no address in #{place.slug}"
    {status, _body} = as_device(address, device.credential, :post, "/overlay/self/presence", %{})
    status
  end

  # The events consumer, until it has read what makes `fun` true.
  defp read_events_until(fun) do
    eventually(fn ->
      assert Events.poll(wait: 0) == :ok
      fun.()
    end)
  end

  # The removals of a node that one account's lane was given.
  defp removals_of(node, %Account{id: account}) do
    Repo.all(
      from(c in Command,
        where:
          c.kind == :remove_device and c.account_id == ^account and
            fragment("?->>'node_id'", c.body) == ^node,
        select: c.state
      )
    )
  end

  defp lists?(ctx, token, node) do
    {200, %{"devices" => listed}} = cli(ctx, token, :get, "/devices")
    Enum.any?(listed, &(&1["node_id"] == node))
  end

  # All of it, as the head is given it. A tenant is shown only its part.
  defp whole_world(laptop) do
    assert {200, world} = as_head(:get, "/world/#{laptop.head_node}", nil)
    world
  end

  defp eventually_in!(laptop, places) do
    eventually(fn ->
      addresses = whole_world(laptop)["addresses"]

      length(addresses) == length(places) and
        Enum.all?(places, fn place ->
          Enum.count(addresses, &in_prefix?(&1, place.prefix)) == 1
        end)
    end)
  end

  # Nothing in an answer names any of `others`: their ids, slugs or addresses.
  defp refute_names(answer, others) do
    text = Jason.encode!(answer)

    for %{id: id, slug: slug, prefix: prefix} <- others do
      refute text =~ id
      refute text =~ ~s("#{slug}")

      for [address] <- Regex.scan(~r/fd06:[0-9a-f:]+/, text),
          do: refute(in_prefix?(address, prefix))
    end
  end

  ## The test

  test "two people, two organisations, two tenants, and a device in both organisations", ctx do
    # 1. Tenant `one` has a network with two machines, an approved service and
    #    a path between them.
    one = tenant_one!(ctx.one)
    native = ctx.native

    # 2. Ada and Bob sign up. Bob makes Beta, then Acme, so their prefixes
    #    come in that order, and Ada's personal network, not made yet, last.
    {ada_browser, ada} = signed_up("ada@example.com")
    {bob_browser, bob} = signed_up("bob@example.com")
    {:ok, beta} = Orgs.create(bob, "Beta")
    deliver_all()
    {:ok, acme} = Orgs.create(bob, "Acme")
    deliver_all()

    # 3. Bob invites Ada to Acme. She accepts before she has a device (G1).
    {:ok, _invite, invite} = Invites.create(bob, acme.id, nil)
    assert {:ok, :joined, _org} = Invites.accept(ada, invite, unique_caller())
    deliver_all()

    # 4. `6net login`, approved in her browser, and the device registers.
    laptop_token = cli_login!(ctx, ada_browser, "laptop")
    enrolled = enrol!(ctx, laptop_token, "laptop")
    assert %{"version" => 1, "enrollment" => material, "networks" => networks} = enrolled

    assert Map.keys(material) |> Enum.sort() ==
             ~w(enrollment_id expires_at gateway_addr gateway_ca gateway_port head_url nonce preauth_key)

    [beta, acme] = for org <- [beta, acme], do: Repo.reload!(org)
    personal = Repo.reload!(Orgs.personal(ada))

    # Once it has its address, the device binds the token to itself.
    laptop = addressed!(native, personal.id, register!(material))
    nonce = Map.take(material, ~w(enrollment_id nonce))

    assert {200, %{"node_id" => ^laptop}} =
             cli(ctx, laptop_token, :put, "/device", json: %{node_id: laptop})

    assert net80(beta.prefix) < net80(acme.prefix) and net80(acme.prefix) < net80(personal.prefix)

    assert networks |> Enum.map(& &1["id"]) |> Enum.sort() == Enum.sort([personal.id, acme.id])
    assert Enum.all?(networks, &(&1["pending"] == false))

    # 5. One node id and one key, and exactly two addresses, in Ada's /80 and
    #    Acme's. Its settings name Acme's gateway: Acme is her home. Each
    #    address is a job of its own, so Acme's may come after her own.
    addressed!(native, acme.id, laptop)
    laptop_docs = step_5!(native, laptop, personal, acme, beta)

    # The device list, as the events consumer has read it.
    assert Events.poll(wait: 0) == :ok
    assert_receive {:email, %{subject: "laptop" <> _}}, 5_000

    assert {200, %{"devices" => [device]}} = cli(ctx, laptop_token, :get, "/devices")
    assert %{"node_id" => ^laptop, "this_device" => true, "removing" => false} = device

    assert device["addresses"] |> Enum.map(& &1["org_id"]) |> Enum.sort() ==
             Enum.sort([personal.id, acme.id])

    # A second device of hers, and a third whose key is minted but unused.
    phone_token = cli_login!(ctx, ada_browser, "phone")

    phone =
      addressed!(native, personal.id, register!(enrol!(ctx, phone_token, "phone")["enrollment"]))

    assert {200, _} = cli(ctx, phone_token, :put, "/device", json: %{node_id: phone})
    phone_docs = documents(native, personal.id, phone, &(length(&1["addresses"]) == 2))

    assert Events.poll(wait: 0) == :ok
    assert {200, %{"devices" => listed}} = cli(ctx, laptop_token, :get, "/devices")
    assert listed |> Enum.map(& &1["node_id"]) |> Enum.sort() == Enum.sort([laptop, phone])

    spare_token = cli_login!(ctx, ada_browser, "spare")
    spare = enrol!(ctx, spare_token, "spare")["enrollment"]

    # Bob's device, in Beta, Acme and his own network.
    bob_token = cli_login!(ctx, bob_browser, "bob-laptop")
    bob_material = enrol!(ctx, bob_token, "bob-laptop")["enrollment"]
    bob_personal = Repo.reload!(Orgs.personal(bob))
    bob_laptop = addressed!(native, bob_personal.id, register!(bob_material))
    bob_docs = documents(native, bob_personal.id, bob_laptop, &(length(&1["addresses"]) == 3))

    # 6. Ada shares `ssh` on her laptop in Acme. The path opens from her phone
    #    there, and from nothing else: not Bob's device, not the gateway, and
    #    nothing in her own network. She unshares it, and it closes; she
    #    shares it again, and it opens again.
    laptop_acme = address_in(laptop_docs.world, acme)
    phone_acme = address_in(phone_docs.world, acme)
    bob_acme = address_in(bob_docs.world, acme)
    gateway_acme = gateway_in(laptop_docs.world, acme)
    assert laptop_acme && phone_acme && bob_acme && gateway_acme
    assert into(laptop_docs.world, laptop_acme, 22) == []

    share!(ctx, laptop_token, acme, 22, "ssh")
    ssh_open = &(into(&1, laptop_acme, 22) == [parse(phone_acme)])
    shared = documents(native, personal.id, laptop, ssh_open)
    refute opened_in?(shared.world, personal, 22)
    assert documents(native, personal.id, phone, ssh_open)

    for world <- [shared.world, documents(native, bob_personal.id, bob_laptop).world] do
      refute Enum.any?(
               into(world, laptop_acme, 22),
               &(&1 in [parse(bob_acme), parse(gateway_acme)])
             )
    end

    assert [%{"org_id" => acme_id, "port" => 22, "kind" => "ssh"}] =
             shares_of(ctx, laptop_token, laptop)

    assert acme_id == acme.id

    unshare!(ctx, laptop_token, acme, 22)
    ssh_closed = &(into(&1, laptop_acme, 22) == [])
    documents(native, personal.id, laptop, ssh_closed)
    assert shares_of(ctx, laptop_token, laptop) == []

    share!(ctx, laptop_token, acme, 22, "ssh")
    documents(native, personal.id, laptop, ssh_open)

    # `api` lets the gateway in as well; still nobody else.
    share!(ctx, laptop_token, acme, 8080, "api")
    api_open = Enum.sort([parse(phone_acme), parse(gateway_acme)])

    documents(native, personal.id, laptop, &(Enum.sort(into(&1, laptop_acme, 8080)) == api_open))

    # As with this service's database restored to before she shared it.
    Repo.delete_all(from(s in Share, where: s.node_id == ^laptop and s.port == 8080))
    unshare!(ctx, laptop_token, acme, 8080)
    documents(native, personal.id, laptop, &(into(&1, laptop_acme, 8080) == []))

    # 6b. Ada is in tenant `one` too, and brings it the same laptop. It proves
    #     itself with the credential it got when it joined, and nothing else is
    #     registered: one node id, one key, and three addresses in three /80s.
    %{"prefix" => prefix, "slug" => slug} = api!(one, :get, "/networks/#{one.network}", 200)
    place_of_one = %{id: one.network, slug: slug, prefix: prefix}
    head_node = laptop_docs.world["head_node_id"]

    assert {200, %{"node_id" => ^laptop, "node_credential" => credential}} =
             as_device(laptop_acme, nil, :post, "/overlay/enroll/exchange", nonce)

    device = %{node: laptop, head_node: head_node, address: laptop_acme, credential: credential}
    %{"nodes" => before} = api!(one, :get, "/networks/#{one.network}/nodes", 200)

    # A nonce that is not the enrolment's, and a credential that is not the
    # device's, are each refused.
    request = Map.take(enrolment_of_one!(one), ~w(enrollment_id nonce))
    wrong = %{request | "nonce" => "wrong"}

    assert {403, %{"error" => "refused"}} =
             as_device(laptop_acme, credential, :post, @attach, wrong)

    assert {401, _} = as_device(laptop_acme, "wrong", :post, @attach, request)

    attach!(one, device)
    eventually_in!(device, [personal, acme, place_of_one])
    assert whole_world(device)["head_node_id"] == head_node
    %{"nodes" => nodes} = api!(one, :get, "/networks/#{one.network}/nodes", 200)
    assert Enum.map(nodes, & &1["node_id"]) -- Enum.map(before, & &1["node_id"]) == [laptop]

    # It is told of all three, and where each signs in. Acme is still her home.
    config =
      eventually(fn ->
        {200, config} = as_device(laptop_acme, credential, :get, "/overlay/self/config")
        length(config["grants"]) == 3 && config
      end)

    assert in_prefix?(config["gateway"]["address"], acme.prefix)
    assert config["origin"] == "http://localhost"

    assert Map.new(config["grants"], &{&1["org_id"], &1["origin"]}) == %{
             personal.id => "http://localhost",
             acme.id => "http://localhost",
             one.network => "https://one.example"
           }

    # Each tenant has it as its own, and is shown nothing of the other's.
    both_tenants = fn ->
      in_native = documents(native, personal.id, laptop, &(length(&1["addresses"]) == 2))
      in_one = documents(one, one.network, laptop, &(length(&1["addresses"]) == 1))
      assert Enum.all?(in_one.world["addresses"], &in_prefix?(&1, place_of_one.prefix))

      # Its gateway there, as if `one` alone had the device. That her home is
      # Acme, in the other tenant, is not `one`'s to be shown.
      assert in_prefix?(in_one.config["gateway"]["address"], place_of_one.prefix)
      refute_names(in_native, [place_of_one])
      refute_names(in_one, [personal, acme, beta])
      refute Jason.encode!(in_native) =~ "one.example"

      for {tenant, networks, others} <- [
            {native, [personal.id, acme.id], [place_of_one]},
            {one, [one.network], [personal, acme, beta]}
          ],
          network <- networks,
          path <- ["/nodes", "/nodes/#{laptop}", "/services", "/reach", "/map", "/health"] do
        refute_names(api!(tenant, :get, "/networks/#{network}#{path}", 200), others)
      end
    end

    both_tenants.()

    # 7. No path joins two networks, in any document the head is given.
    for world <-
          [whole_world(device), laptop_docs.world, phone_docs.world] ++
            Enum.map(Map.values(one.documents), & &1.world),
        %{"src" => src, "dst" => dst} <- world["filters"] do
      assert net80(src) == net80(dst)
    end

    # 8. The tenants cannot see each other.
    [one_from, one_to] = one.nodes
    ours = [personal.id, acme.id, beta.id]

    for network <- ours do
      assert {404, _} = api(one, :get, "/networks/#{network}")
      assert {404, _} = api(one, :get, "/networks/#{network}/nodes")
      assert {404, _} = api(one, :get, "/networks/#{network}/nodes/#{laptop}")
      assert {404, _} = api(one, :get, "/networks/#{network}/nodes/#{laptop}/world")
      assert {404, _} = api(one, :put, "/networks/#{network}/closure")
      assert {404, _} = api(one, :delete, "/networks/#{network}/members/#{ada.id}")
      assert {404, _} = api(one, :delete, "/networks/#{network}/nodes/#{laptop}")

      assert {404, _} =
               api(one, :put, "/networks/#{network}/nodes/#{laptop}/services/22", %{kind: "ssh"})
    end

    assert {404, _} = api(one, :delete, "/people/#{ada.id}")

    for path <- [
          "",
          "/nodes",
          "/nodes/#{one_from}",
          "/nodes/#{one_to}/world",
          "/services/#{one.service}",
          "/reach/#{one.reach}"
        ] do
      assert {404, _} = api(native, :get, "/networks/#{one.network}" <> path)
    end

    assert {404, _} = api(native, :put, "/networks/#{one.network}/closure")
    assert {404, _} = api(native, :delete, "/networks/#{one.network}/nodes/#{one_from}")
    assert {404, _} = api(native, :delete, "/networks/#{one.network}/reach/#{one.reach}")

    for {tenant, others} <- [{one, ours}, {native, [one.network]}] do
      %{"events" => events} = api!(tenant, :get, "/events?after=0&limit=500", 200)
      refute Enum.any?(events, &(&1["network_id"] in others))
    end

    for node <- one.nodes do
      assert documents(one, one.network, node) == one.documents[node]
    end

    # 8b. `one` revokes the laptop. Ada's other two addresses, the share and the
    #     credential are as they were, and `one` has it no longer. She brings it
    #     back with a new enrolment, for the rest of this to happen beside.
    assert %{"status" => "revoked"} =
             api!(one, :delete, "/networks/#{one.network}/nodes/#{laptop}", 200)

    eventually_in!(device, [personal, acme])
    assert {404, _} = api(one, :get, "/networks/#{one.network}/nodes/#{laptop}")
    assert {404, _} = api(one, :get, "/networks/#{one.network}/nodes/#{laptop}/world")
    kept = documents(native, personal.id, laptop, ssh_open)
    assert Enum.sort(kept.world["addresses"]) == Enum.sort(laptop_docs.world["addresses"])
    assert {204, _} = as_device(laptop_acme, credential, :post, "/overlay/self/presence", %{})

    attach!(one, device)
    eventually_in!(device, [personal, acme, place_of_one])
    both_tenants.()

    # 9. The home organisation goes. Bob invites Ada to Beta, whose prefix is
    #    the lowest, so Beta becomes her home, and removes her while it is.
    #    Nothing enrols again: the node id and its key (the head's node) stay.
    enrolments = Repo.aggregate(Enrolment, :count)
    assert is_binary(head_node)

    {:ok, _invite, invite} = Invites.create(bob, beta.id, nil)
    assert {:ok, :joined, _org} = Invites.accept(ada, invite, unique_caller())
    deliver_all()

    in_beta =
      documents(native, personal.id, laptop, &addressed_in?(&1, &2, [personal, acme, beta], beta))

    assert in_beta.world["head_node_id"] == head_node
    refute opened_in?(in_beta.world, beta, 22)

    {:ok, _beta} = Orgs.remove_member(bob, beta.id, ada.id)
    deliver_all()

    out_of_beta =
      documents(
        native,
        personal.id,
        laptop,
        &(addressed_in?(&1, &2, [personal, acme], acme) and ssh_open.(&1))
      )

    assert out_of_beta.world["head_node_id"] == head_node
    assert address_in(out_of_beta.world, acme) == laptop_acme

    # The Acme share kept working through it, and can still be toggled.
    unshare!(ctx, laptop_token, acme, 22)
    documents(native, personal.id, laptop, ssh_closed)
    share!(ctx, laptop_token, acme, 22, "ssh")
    documents(native, personal.id, laptop, ssh_open)

    refute match?(
             {200, %{"address" => "fd06:" <> _}},
             api(native, :get, "/networks/#{beta.id}/nodes/#{laptop}")
           )

    for org <- [personal, acme] do
      assert {200, %{"node_id" => ^laptop, "status" => "active"}} =
               api(native, :get, "/networks/#{org.id}/nodes/#{laptop}")
    end

    # Bob cannot remove Ada's device, from the web or otherwise.
    assert {:error, :not_found} = Devices.remove(bob, laptop)
    assert redirected_to(post(bob_browser, "/devices/#{laptop}/remove")) == "/"
    refute Repo.exists?(from(c in Command, where: c.kind == :remove_device))

    assert {200, %{"node_id" => ^laptop, "status" => "active"}} =
             api(native, :get, "/networks/#{personal.id}/nodes/#{laptop}")

    # 10. Bob removes Ada from Acme, and its address goes, and her share with
    #     it; he invites her back, and the address returns, with no new
    #     enrolment, and the share does not.
    {:ok, _acme} = Orgs.remove_member(bob, acme.id, ada.id)
    deliver_all()

    only_personal =
      documents(native, personal.id, laptop, &addressed_in?(&1, &2, [personal], personal))

    assert only_personal.world["head_node_id"] == head_node
    refute Enum.any?(only_personal.world["filters"], &opens?(&1, 22))

    {:ok, _invite, invite} = Invites.create(bob, acme.id, nil)
    assert {:ok, :joined, _org} = Invites.accept(ada, invite, unique_caller())
    deliver_all()

    back = documents(native, personal.id, laptop, &addressed_in?(&1, &2, [personal, acme], acme))
    assert back.world["head_node_id"] == head_node
    assert Repo.aggregate(Enrolment, :count) == enrolments

    # Sharing is off: no path, the service is withdrawn there, and the CLI
    # says nothing is shared.
    refute opened_in?(back.world, acme, 22)

    assert %{"services" => services} =
             api!(native, :get, "/networks/#{acme.id}/services?node_id=#{laptop}", 200)

    assert services |> Enum.filter(&(&1["port"] == 22)) |> Enum.map(& &1["state"]) == ["removed"]
    assert shares_of(ctx, laptop_token, laptop) == []

    assert Events.poll(wait: 0) == :ok
    assert {200, %{"devices" => listed}} = cli(ctx, laptop_token, :get, "/devices")
    listed_laptop = Enum.find(listed, &(&1["node_id"] == laptop))

    assert listed_laptop["addresses"] |> Enum.map(& &1["org_id"]) |> Enum.sort() ==
             Enum.sort([personal.id, acme.id])

    # 11. Bob closes Beta, and Ada deletes her account. Both her devices are
    #     revoked, and the third, minted before, is refused when it registers.
    {:ok, _org} = Orgs.close(bob, beta.id)
    assert {:ok, _lanes} = Closing.close(ada.id, :deleted)
    deliver_all()

    assert %{state: :closed} = Repo.reload!(ada)
    assert {401, _} = cli(ctx, laptop_token, :get, "/me")

    for node <- [laptop, phone], org <- [personal, acme] do
      case api(native, :get, "/networks/#{org.id}/nodes/#{node}") do
        {404, _} -> :ok
        {200, %{"status" => status}} -> assert status == "revoked"
      end
    end

    # To the tenant that had it first the laptop is gone. `one` has it still,
    # with its address there and its one key, until `one` revokes it as well.
    eventually_in!(device, [place_of_one])
    assert whole_world(device)["head_node_id"] == head_node

    assert {200, %{"status" => "active", "address" => address_in_one}} =
             api(one, :get, "/networks/#{one.network}/nodes/#{laptop}")

    alive = fn ->
      as_device(address_in_one, credential, :post, "/overlay/self/presence", %{})
    end

    assert {204, _} = alive.()

    assert %{"status" => "revoked"} =
             api!(one, :delete, "/networks/#{one.network}/nodes/#{laptop}", 200)

    assert {status, _refused} = alive.()
    assert status in [401, 403], "a revoked device was answered #{status}"

    case as_head(:get, "/world/#{head_node}", nil) do
      {200, world} -> assert world["addresses"] == []
      {status, _gone} -> assert status in [404, 410]
    end

    assert {status, _refused} = register(spare)
    assert status in [403, 404, 409, 410], "the spare key registered: #{status}"

    assert %{"closed_at" => closed} = api!(native, :get, "/networks/#{beta.id}", 200)
    assert closed

    # Answers to each kind of change were lost, and each was recovered.
    lost = Lossy.lost()

    for {method, pattern} <- [
          {"PUT", ~r{^/networks/[^/]+$}},
          {"PUT", ~r{/members/}},
          {"PUT", ~r{^/people/}},
          {"POST", ~r{/enrollments$}},
          {"PUT", ~r{/closure$}},
          {"DELETE", ~r{/members/}},
          {"DELETE", ~r{^/people/}},
          {"PUT", ~r{/nodes/[^/]+/services/\d+$}},
          {"PUT", ~r{/services/[^/]+/approval$}},
          {"DELETE", ~r{/services/}}
        ] do
      assert Enum.any?(lost, fn {m, path} ->
               m == method and String.replace_prefix(path, "/api/v1", "") =~ pattern
             end),
             "no answer was lost for #{method} #{inspect(pattern)}"
    end

    refute State.paused?()
  end

  # 5. One node id, and exactly two addresses, in Ada's /80 and Acme's, none
  #    in Beta; its settings name Acme's gateway.
  defp step_5!(native, laptop, personal, acme, beta) do
    for org <- [personal, acme] do
      assert {200, %{"node_id" => ^laptop}} =
               api(native, :get, "/networks/#{org.id}/nodes/#{laptop}")
    end

    assert {404, _} = api(native, :get, "/networks/#{beta.id}/nodes/#{laptop}")

    laptop_docs = documents(native, personal.id, laptop, &(length(&1["addresses"]) == 2))
    addresses = laptop_docs.world["addresses"]
    assert length(addresses) == 2
    assert Enum.count(addresses, &in_prefix?(&1, personal.prefix)) == 1
    assert Enum.count(addresses, &in_prefix?(&1, acme.prefix)) == 1
    assert in_prefix?(laptop_docs.config["gateway"]["address"], acme.prefix)
    laptop_docs
  end

  # A device's sign-in, in this service and in the control plane's claim on
  # the device (`SixnetAccounts.Cli.DeviceExpiry`).
  test "a device's sign-in lapses in both, and signing in again on it renews both", ctx do
    native = ctx.native
    {browser, ada} = signed_up(unique_email())
    deliver_all()

    token = cli_login!(ctx, browser, "laptop")
    material = enrol!(ctx, token, "laptop")["enrollment"]
    personal = Repo.reload!(Orgs.personal(ada))
    laptop = addressed!(native, personal.id, register!(material))
    assert {200, _bound} = cli(ctx, token, :put, "/device", json: %{node_id: laptop})

    # What a binding reads of a node the personal network does not list yet
    # (`SixnetAccounts.Cli.Devices.bind/3`): whose it is by our own claim,
    # live and in force, as the control plane says it of a node by itself.
    account_id = ada.id

    assert %{
             "id" => ^laptop,
             "status" => "active",
             "owner" => %{"kind" => "user", "id" => ^account_id},
             "claim_lapsed" => false,
             "control_closed" => false
           } = api!(native, :get, "/nodes/#{laptop}", 200)

    claim = fn ->
      %{"claim_expires_at" => at, "claim_lapsed" => lapsed} =
        api!(native, :get, "/nodes/#{laptop}", 200)

      {:ok, at, 0} = DateTime.from_iso8601(at)
      {at, lapsed}
    end

    days = fn at -> DateTime.diff(at, DateTime.utc_now()) / 86_400 end

    # It joined with the period: the control plane holds it, and the device
    # list has it from there.
    {joined_until, false} = claim.()
    assert_in_delta days.(joined_until), 180, 0.01

    assert Events.poll(wait: 0) == :ok

    assert %Device{sign_in_expires_at: ^joined_until, sign_in_expiry_send: nil} =
             Repo.get!(Device, laptop)

    assert {200, %{"devices" => [%{"node_id" => ^laptop, "expired" => false}]}} =
             cli(ctx, token, :get, "/devices")

    # As a device from before there was any expiry: the control plane has none
    # for it, and the one the deploy gave it here has not been sent. It is sent
    # late, after it passed.
    assert %{"claim_expires_at" => nil} =
             api!(native, :put, "/nodes/#{laptop}/claim-expiry", 200, %{expires_at: nil})

    past = DateTime.add(DateTime.utc_now(), -60, :second)

    Repo.update_all(from(d in Device, where: d.node_id == ^laptop),
      set: [sign_in_expires_at: past, sign_in_expiry_send: :set]
    )

    # Here it has lapsed whatever was sent: the saved token is refused on a
    # read and on a write.
    assert {401, %{"error" => "device_expired"}} = cli(ctx, token, :get, "/me")

    assert {401, %{"error" => "device_expired"}} =
             cli(ctx, token, :put, "/device/shares", json: %{port: 22, kind: "ssh"})

    assert DeviceExpiry.waiting() == %{unsent: 1, lapsed: 1}

    # Sent, it is the instant itself, and the claim lapses at once and from
    # then. Nothing was removed.
    eventually(fn -> DeviceExpiry.deliver(laptop) == :ok end)
    assert {^past, true} = claim.()
    assert DeviceExpiry.waiting() == %{unsent: 0, lapsed: 0}
    assert %Device{removed_at: nil, sign_in_expires_at: ^past} = Repo.get!(Device, laptop)

    # `6net login` on the device, which needs no token. Its token replaces the
    # saved one, and both services have the full period again.
    renewed = cli_login!(ctx, browser, "laptop", laptop)
    eventually(fn -> DeviceExpiry.deliver(laptop) == :ok end)

    assert {200, %{"token" => %{"node_id" => ^laptop}}} = cli(ctx, renewed, :get, "/me")

    assert {200, %{"devices" => [%{"node_id" => ^laptop, "expired" => false}]}} =
             cli(ctx, renewed, :get, "/devices")

    assert {401, %{"error" => "unauthorized"}} = cli(ctx, token, :get, "/me")

    {renewed_until, false} = claim.()
    assert_in_delta days.(renewed_until), 180, 0.01

    assert %Device{sign_in_expires_at: ^renewed_until, sign_in_expiry_send: nil} =
             Repo.get!(Device, laptop)

    # The device is where it was: the same address in her network.
    assert {200, %{"address" => "fd06:" <> _}} =
             api(native, :get, "/networks/#{personal.id}/nodes/#{laptop}")

    # The period is lowered, and she signs in again on the device. Neither
    # time moves earlier: the one `6net devices` reads here, and the claim's,
    # which is what the device's config and `6net status` say.
    shown = fn token ->
      assert {200, %{"devices" => [%{"node_id" => ^laptop, "sign_in_expires_at" => at}]}} =
               cli(ctx, token, :get, "/devices")

      {:ok, at, 0} = DateTime.from_iso8601(at)
      at
    end

    assert shown.(renewed) == renewed_until
    Application.put_env(:sixnet_accounts, DeviceExpiry, days: 30)
    on_exit(fn -> Application.delete_env(:sixnet_accounts, DeviceExpiry) end)

    lowered = cli_login!(ctx, browser, "laptop", laptop)
    assert DeviceExpiry.waiting() == %{unsent: 0, lapsed: 0}
    assert shown.(lowered) == renewed_until
    assert {^renewed_until, false} = claim.()
    assert {401, %{"error" => "unauthorized"}} = cli(ctx, renewed, :get, "/me")
    Application.delete_env(:sixnet_accounts, DeviceExpiry)

    # Something other than this service moves the claim later. Her next login
    # gives a time later than the one here, so it is sent, and the control
    # plane answers the later one it holds: the claim is brought down to ours.
    moved = DateTime.add(renewed_until, 30 * 86_400)

    assert %{"claim_expires_at" => _moved} =
             api!(native, :put, "/nodes/#{laptop}/claim-expiry", 200, %{expires_at: moved})

    assert {^moved, false} = claim.()

    latest = cli_login!(ctx, browser, "laptop", laptop)
    eventually(fn -> DeviceExpiry.deliver(laptop) == :ok end)

    assert %Device{
             sign_in_expires_at: ours,
             sign_in_expiry_send: nil,
             sign_in_shorten_refused_at: nil
           } = Repo.get!(Device, laptop)

    assert DateTime.compare(ours, renewed_until) == :gt
    assert DateTime.compare(ours, moved) == :lt
    assert {^ours, false} = claim.()
    assert shown.(latest) == ours

    # An operator cuts sign-ins down. That is the one thing that moves a time
    # earlier: here at once, and in the claim once the worker has sent it.
    assert DeviceExpiry.cut(7, ada.id) == 1
    eventually(fn -> DeviceExpiry.deliver(laptop) == :ok end)

    assert %Device{sign_in_expires_at: cut_to, sign_in_expiry_send: nil} =
             Repo.get!(Device, laptop)

    assert_in_delta days.(cut_to), 7, 0.01
    assert {^cut_to, false} = claim.()
    assert shown.(latest) == cut_to

    # Lapsed again, it can still be logged out: `6net logout` removes the
    # device with the token it has, and that ends the token.
    Repo.update_all(from(d in Device, where: d.node_id == ^laptop),
      set: [sign_in_expires_at: past]
    )

    assert {401, %{"error" => "device_expired"}} = cli(ctx, latest, :get, "/me")
    assert {200, %{"removed" => ^laptop}} = cli(ctx, latest, :delete, "/device")
    deliver_all()
    assert {401, %{"error" => "unauthorized"}} = cli(ctx, latest, :get, "/me")
    assert %{"status" => "revoked"} = api!(native, :get, "/nodes/#{laptop}", 200)
  end

  ## One device, either tenant first

  # What both orders must leave: one node and one key, an address in each
  # tenant's network and no other, each address answered from, and each
  # tenant shown its own part alone.
  defp in_both!(ctx, device, personal, there) do
    eventually_in!(device, [personal, there])
    assert whole_world(device)["head_node_id"] == device.head_node
    assert present(device, personal) == 204
    assert present(device, there) == 204

    for {tenant, network, other} <- [
          {ctx.native, personal.id, there},
          {ctx.one, there.id, Map.take(personal, [:id, :slug, :prefix])}
        ] do
      seen = documents(tenant, network, device.node, &(length(&1["addresses"]) == 1))
      refute_names(seen, [other])

      assert {200, %{"status" => "active", "registered_at" => at}} =
               api(tenant, :get, "/networks/#{network}/nodes/#{device.node}")

      assert is_binary(at)
    end
  end

  # A device nobody has is answered by nobody: its credential is refused,
  # from an address that is no longer anybody's, and the head is given
  # nothing for it.
  defp gone!(device, last_address) do
    assert {status, _refused} =
             as_device(last_address, device.credential, :post, "/overlay/self/presence", %{})

    assert status in [401, 403], "a device nobody has was answered #{status}"

    case as_head(:get, "/world/#{device.head_node}", nil) do
      {200, world} -> assert world["addresses"] == []
      {status, _gone} -> assert status in [404, 410]
    end
  end

  ## Join material of a token that has been ended

  # A token of a new account's with join material out, never bound to a device.
  defp spare!(ctx) do
    {browser, account} = signed_up(unique_email())
    spare = cli_login!(ctx, browser, "spare")
    request = Map.take(enrol!(ctx, spare, "spare")["enrollment"], ~w(enrollment_id nonce))

    %{
      browser: browser,
      account: account,
      token: spare,
      request: request,
      personal: Repo.reload!(Orgs.personal(account))
    }
  end

  # The token is ended while its material may still work, so enrolling is held.
  defp end_spare!(ctx, spare) do
    assert {204, _} = cli(ctx, spare.token, :delete, "/token")
    assert [%{held_until: %DateTime{}}] = holds(spare.account)
  end

  # The device brings the material itself, from the address it has in `from`.
  defp bring!(ctx, device, from, spare) do
    node = device.node
    address = address_in(whole_world(device), from)

    assert {200, %{"node_id" => ^node, "network_id" => network}} =
             as_device(address, device.credential, :post, @attach, spare.request)

    assert network == spare.personal.id
    addressed!(ctx.native, network, node)
  end

  # The mail whose subject `fun` is true of, past any sent before it.
  defp mailed!(fun) do
    receive do
      {:email, %{subject: subject}} -> if fun.(subject), do: subject, else: mailed!(fun)
    after
      5_000 -> flunk("no such mail")
    end
  end

  # What a hold must do to a device that came inside it: the account's lane is
  # told to remove it and its owner is told, it is in the account's network no
  # longer, and it is where it was before, untouched.
  defp removed_by_hold!(ctx, device, spare, elsewhere) do
    node = device.node

    read_events_until(fn -> removals_of(node, spare.account) != [] end)
    mailed!(&(String.starts_with?(&1, "spare") and &1 =~ "is being removed"))
    deliver_all()

    eventually_in!(device, [elsewhere])

    case api(ctx.native, :get, "/networks/#{spare.personal.id}/nodes/#{node}") do
      {404, _} -> :ok
      {200, %{"status" => status}} -> assert status == "revoked"
    end

    assert {200, %{"status" => "active"}} =
             api(ctx.one, :get, "/networks/#{elsewhere.id}/nodes/#{node}")

    assert present(device, elsewhere) == 204
  end

  # Somebody's ended token, whose material this device brings: it is removed
  # from that account, whenever it first joined and whoever had it before.
  defp held_out!(ctx, device, elsewhere) do
    spare = spare!(ctx)
    end_spare!(ctx, spare)
    bring!(ctx, device, elsewhere, spare)
    removed_by_hold!(ctx, device, spare, elsewhere)
  end

  # A device of tenant `one`'s that brings an ended token's material. It did
  # not register with it. It was on 6net already and joined long before the
  # hold, so nothing about the node itself says it came inside it. The token
  # is ended before the device comes, after it, or after the account has seen
  # the device: the hold reaches back to when the material was asked for.
  defp brings_ended!(ctx, order) do
    one = network_of_one!(ctx.one)
    device = device_of_one!(one, "Mallory")
    there = place_of_one(one)
    node = device.node

    # Past what is allowed between the two hosts' clocks.
    Process.sleep((Devices.skew_seconds() + 1) * 1_000)

    spare = spare!(ctx)
    watching = cli_login!(ctx, spare.browser, "phone")

    case order do
      :ended_first ->
        end_spare!(ctx, spare)
        bring!(ctx, device, there, spare)

      :brought_first ->
        bring!(ctx, device, there, spare)
        end_spare!(ctx, spare)

      :seen_first ->
        bring!(ctx, device, there, spare)
        read_events_until(fn -> lists?(ctx, watching, node) end)
        assert removals_of(node, spare.account) == []
        end_spare!(ctx, spare)
    end

    removed_by_hold!(ctx, device, spare, there)
    read_events_until(fn -> not lists?(ctx, watching, node) end)
    refute State.paused?()
  end

  # Tenant `one` first. The machine is on 6net already when its person runs
  # `6net login`: the CLI enrols as it would a new device, and the device
  # brings that enrolment itself instead of registering again.
  test "a device of tenant one's joins a native account from the CLI, and each lets go alone",
       ctx do
    native = ctx.native
    one = network_of_one!(ctx.one)
    device = device_of_one!(one, "Ada")
    there = place_of_one(one)
    node = device.node

    # Past what is allowed between the two hosts' clocks, so that nothing here
    # passes because the device joined a moment ago.
    Process.sleep((Devices.skew_seconds() + 1) * 1_000)

    # Nobody approved this: the material is an ended token's, another
    # account's. The device is removed from that account and is `one`'s alone.
    # Then the same from a third account, which meets the row the second left:
    # a node this service has written down before is held to the same rule.
    held_out!(ctx, device, there)
    held_out!(ctx, device, there)

    {ada_browser, ada} = signed_up(unique_email())
    token = cli_login!(ctx, ada_browser, "laptop", node)

    # The node is not hers yet, so the token has no device and may enrol.
    assert {200, %{"token" => %{"node_id" => nil}}} = cli(ctx, token, :get, "/me")
    material = enrol!(ctx, token, "laptop")["enrollment"]
    personal = Repo.reload!(Orgs.personal(ada))
    request = Map.take(material, ~w(enrollment_id nonce))

    # Before the device has brought it, the token cannot be bound to it.
    assert {404, _} = cli(ctx, token, :put, "/device", json: %{node_id: node})

    # The nonce without the device's credential is no use, nor with another's.
    assert {401, _} = as_device(device.address, nil, :post, @attach, request)
    assert {401, _} = as_device(device.address, "wrong", :post, @attach, request)

    assert {200, %{"node_id" => ^node, "network_id" => network}} =
             as_device(device.address, device.credential, :post, @attach, request)

    assert network == personal.id
    addressed!(native, personal.id, node)

    # It joined long before this token enrolled anything. The token is bound
    # to it all the same, because the account came to have it since.
    assert {200, %{"node_id" => ^node}} = cli(ctx, token, :put, "/device", json: %{node_id: node})
    assert {200, %{"token" => %{"node_id" => ^node}}} = cli(ctx, token, :get, "/me")

    in_both!(ctx, device, personal, there)

    listed =
      read_events_until(fn ->
        {200, %{"devices" => listed}} = cli(ctx, token, :get, "/devices")
        Enum.find(listed, &(&1["node_id"] == node))
      end)

    assert %{"this_device" => true, "removing" => false} = listed
    assert Enum.map(listed["addresses"], & &1["org_id"]) == [personal.id]

    # `one`, which enrolled it, lets go. Hers is as it was.
    native_address = address_in(whole_world(device), personal)

    assert %{"status" => "revoked"} =
             api!(one, :delete, "/networks/#{one.network}/nodes/#{node}", 200)

    eventually_in!(device, [personal])
    assert {404, _} = api(one, :get, "/networks/#{one.network}/nodes/#{node}")
    assert address_in(whole_world(device), personal) == native_address
    assert present(device, personal) == 204
    assert whole_world(device)["head_node_id"] == device.head_node

    assert {200, %{"status" => "active"}} =
             api(native, :get, "/networks/#{personal.id}/nodes/#{node}")

    # `6net logout`: the last to have it lets go, and it is nobody's.
    assert {200, %{"removed" => ^node}} = cli(ctx, token, :delete, "/device")
    deliver_all()
    assert {401, _} = cli(ctx, token, :get, "/me")
    gone!(device, native_address)
    refute State.paused?()
  end

  # The native account first. The machine joined with `6net login`, and is then
  # handed an enrolment of tenant `one`'s, which it brings itself.
  test "a device of a native account takes tenant one's enrolment, and each lets go alone",
       ctx do
    native = ctx.native
    one = network_of_one!(ctx.one)

    {ada_browser, ada} = signed_up(unique_email())
    token = cli_login!(ctx, ada_browser, "laptop")
    material = enrol!(ctx, token, "laptop")["enrollment"]
    personal = Repo.reload!(Orgs.personal(ada))
    node = addressed!(native, personal.id, register!(material))
    device = joined!(native, personal.id, node, material)
    assert {200, %{"node_id" => ^node}} = cli(ctx, token, :put, "/device", json: %{node_id: node})

    attach!(one, device)
    there = place_of_one(one)
    in_both!(ctx, device, personal, there)

    # The account has seen it, so what follows meets the row it leaves behind.
    read_events_until(fn -> lists?(ctx, token, node) end)

    # Time passes: the key she joined with has expired, so ending her token
    # leaves nothing that could still join, and holds nothing.
    assert {200, %{"token" => %{"id" => token_id}}} = cli(ctx, token, :get, "/me")

    Repo.update_all(from(e in Enrolment, where: e.cli_token_id == ^token_id),
      set: [expires_at: DateTime.add(DateTime.utc_now(), -1)]
    )

    watching = cli_login!(ctx, ada_browser, "phone")

    # `6net logout`: the account that enrolled it lets go. `one` has it still,
    # with its address there and the key it always had, and is told nothing.
    one_address = address_in(whole_world(device), there)
    assert {200, %{"removed" => ^node}} = cli(ctx, token, :delete, "/device")
    deliver_all()
    assert {401, _} = cli(ctx, token, :get, "/me")

    eventually_in!(device, [there])
    assert address_in(whole_world(device), there) == one_address
    assert present(device, there) == 204
    assert whole_world(device)["head_node_id"] == device.head_node

    assert {200, %{"status" => "active"}} =
             api(one, :get, "/networks/#{one.network}/nodes/#{node}")

    case api(native, :get, "/networks/#{personal.id}/nodes/#{node}") do
      {404, _} -> :ok
      {200, %{"status" => status}} -> assert status == "revoked"
    end

    # The account is told it is gone, and does not list it.
    assert holds(ada) == []

    read_events_until(fn -> not lists?(ctx, watching, node) end)

    # Nobody approved this: the material is an ended token's, another
    # account's. The device her account had and let go is removed from that
    # one, and she is not shown it.
    held_out!(ctx, device, there)
    refute lists?(ctx, watching, node)

    # She logs in on it again, and it comes back to her without joining again.
    again = cli_login!(ctx, ada_browser, "laptop", node)
    assert {200, %{"token" => %{"node_id" => nil}}} = cli(ctx, again, :get, "/me")
    request = Map.take(enrol!(ctx, again, "laptop")["enrollment"], ~w(enrollment_id nonce))

    assert {200, %{"node_id" => ^node}} =
             as_device(one_address, device.credential, :post, @attach, request)

    addressed!(native, personal.id, node)
    assert {200, %{"node_id" => ^node}} = cli(ctx, again, :put, "/device", json: %{node_id: node})
    in_both!(ctx, device, personal, there)

    listed =
      read_events_until(fn ->
        {200, %{"devices" => listed}} = cli(ctx, again, :get, "/devices")
        Enum.find(listed, &(&1["node_id"] == node and &1["this_device"]))
      end)

    # Hers again, with her address and not the one the other account's had.
    assert %{"removing" => false} = listed
    assert Enum.map(listed["addresses"], & &1["org_id"]) == [personal.id]

    # `one` lets go, then she does, and it is nobody's.
    native_address = address_in(whole_world(device), personal)

    assert %{"status" => "revoked"} =
             api!(one, :delete, "/networks/#{one.network}/nodes/#{node}", 200)

    eventually_in!(device, [personal])
    assert present(device, personal) == 204
    assert {200, %{"removed" => ^node}} = cli(ctx, again, :delete, "/device")
    deliver_all()
    gone!(device, native_address)
    refute State.paused?()
  end

  # A CLI token that had join material out is ended, so enrolling is held: a
  # device that comes to the account before the material expires is removed.
  test "a device that brings an ended token's material is removed, whenever it first joined",
       ctx do
    brings_ended!(ctx, :ended_first)
  end

  test "a device that brought a token's material is removed when the token is ended", ctx do
    brings_ended!(ctx, :brought_first)
  end

  test "a device the account has seen is removed when the token it came by is ended", ctx do
    brings_ended!(ctx, :seen_first)
  end

  # Everything a person does here is a form on a page, and every answer to one
  # is lost the first time.
  test "in an organisation that asks, a member's new device waits until an owner lets it in",
       ctx do
    native = ctx.native
    {ada_browser, ada} = signed_up(unique_email())
    {bob_browser, bob} = signed_up(unique_email())
    {:ok, gate} = Orgs.create(bob, "Gate")
    deliver_all()
    {:ok, _invite, invite} = Invites.create(bob, gate.id, nil)
    assert {:ok, :joined, _org} = Invites.accept(ada, invite, unique_caller())
    deliver_all()
    gate = Repo.reload!(gate)
    path = "/orgs/#{gate.slug}/devices"
    page = fn browser -> browser |> get(path) |> html_response(200) end

    assert page.(bob_browser) =~ "comes in by itself"
    turned = post(bob_browser, path <> "/approval", %{"approval" => "on"})
    assert Phoenix.Flash.get(turned.assigns.flash, :info)
    assert %{"device_approval" => true} = api!(native, :get, "/networks/#{gate.id}", 200)
    assert page.(bob_browser) =~ "No device is waiting."

    # Ada's laptop is in her own network, and in the organisation's it waits.
    [laptop, phone] =
      for label <- ["laptop", "phone"] do
        token = cli_login!(ctx, ada_browser, label)
        material = enrol!(ctx, token, label)["enrollment"]
        node = addressed!(native, Repo.reload!(Orgs.personal(ada)).id, register!(material))
        read_events_until(fn -> Repo.get(Device, node) end)
        node
      end

    here? = fn node ->
      {status, _body} = api(native, :get, "/networks/#{gate.id}/nodes/#{node}")
      status == 200
    end

    owners = page.(bob_browser)
    for node <- [laptop, phone], do: assert(owners =~ "#{path}/#{node}/let-in")
    refute here?.(laptop) or here?.(phone)

    # She sees that hers wait, and lets none in.
    hers = page.(ada_browser)
    assert hers =~ "laptop" and hers =~ "phone" and not (hers =~ "let-in")

    [_all, claim] =
      Regex.run(~r{/#{laptop}/let-in".*?name="enrollment_id" value="([^"]+)"}s, owners)

    let_in = &post(&1, "#{path}/#{laptop}/let-in", %{"enrollment_id" => &2})
    refused = let_in.(ada_browser, claim)
    assert Phoenix.Flash.get(refused.assigns.flash, :error) == "Only an owner can do that."

    # On the word of another claim it is not let in.
    refused = let_in.(bob_browser, UUIDv7.generate())
    assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "signed in again"
    refute here?.(laptop)

    # Bob lets the laptop in, and the phone waits on.
    done = let_in.(bob_browser, claim)
    assert Phoenix.Flash.get(done.assigns.flash, :info) =~ "was let in"
    addressed!(native, gate.id, laptop)
    owners = page.(bob_browser)
    refute owners =~ laptop
    assert owners =~ phone
    refute here?.(phone)
    read_events_until(fn -> Enum.any?(Orgs.devices(gate), &(&1.node_id == laptop)) end)

    # He turns it off, and the phone comes in.
    post(bob_browser, path <> "/approval", %{"approval" => "off"})
    addressed!(native, gate.id, phone)
    assert page.(bob_browser) =~ "comes in by itself"

    for call <- [
          {"PUT", "/api/v1/networks/#{gate.id}/device-approval"},
          {"PUT", "/api/v1/networks/#{gate.id}/nodes/#{laptop}/place"},
          {"DELETE", "/api/v1/networks/#{gate.id}/device-approval"}
        ],
        do: assert(call in Lossy.lost())

    refute State.paused?()
  end

  # Everything an owner does here is a form on a page too, and the first answer
  # to each is lost.
  test "an owner takes a device out of an organisation, and lets it back in", ctx do
    native = ctx.native
    {ada_browser, ada} = signed_up(unique_email())
    {bob_browser, bob} = signed_up(unique_email())
    {:ok, fold} = Orgs.create(bob, "Fold")
    deliver_all()
    {:ok, _invite, invite} = Invites.create(bob, fold.id, nil)
    assert {:ok, :joined, _org} = Invites.accept(ada, invite, unique_caller())
    deliver_all()
    fold = Repo.reload!(fold)
    list = "/orgs/#{fold.slug}/devices"
    page = fn browser, path -> browser |> get(path) |> html_response(200) end

    token = cli_login!(ctx, ada_browser, "laptop")
    material = enrol!(ctx, token, "laptop")["enrollment"]
    laptop = addressed!(native, Repo.reload!(Orgs.personal(ada)).id, register!(material))
    assert {200, _bound} = cli(ctx, token, :put, "/device", json: %{node_id: laptop})
    addressed!(native, fold.id, laptop)
    listed? = fn -> Enum.any?(Orgs.devices(fold), &(&1.node_id == laptop)) end
    read_events_until(listed?)
    share!(ctx, token, fold, 22, "ssh")
    assert [%{"port" => 22}] = shares_of(ctx, token, laptop)
    node = "/networks/#{fold.id}/nodes/#{laptop}"
    %{"address" => address} = api!(native, :get, node, 200)

    # What the list has under each of its headings.
    halves = fn browser ->
      [before, taken_out] = String.split(page.(browser, list), ~s(id="removed-title"), parts: 2)
      %{waiting: before =~ laptop, taken_out: taken_out =~ laptop}
    end

    ask = "#{list}/#{laptop}/take-out"
    assert page.(bob_browser, "/orgs/#{fold.slug}") =~ ask
    refute page.(ada_browser, "/orgs/#{fold.slug}") =~ ask
    refused = ada_browser |> get(ask)
    assert Phoenix.Flash.get(refused.assigns.flash, :error) == "Only an owner can do that."
    asked = page.(bob_browser, ask)
    [_all, claim] = Regex.run(~r{name="enrollment_id" value="([^"]+)"}, asked)
    take_out = fn claim -> post(bob_browser, ask, %{"enrollment_id" => claim}) end

    # On the word of another claim it stays in.
    refused = take_out.(UUIDv7.generate())
    assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "signed in again"
    assert %{"address" => ^address} = api!(native, :get, node, 200)

    # Out, it has no address there, and what it shared is closed.
    done = take_out.(claim)
    assert Phoenix.Flash.get(done.assigns.flash, :info) =~ "was taken out"
    assert {404, _none} = api(native, :get, node)
    deliver_all()
    refute State.paused?()
    assert [%{removed_at: %DateTime{}}] = Repo.all(from(s in Share, where: s.org_id == ^fold.id))
    read_events_until(fn -> not listed?.() end)
    assert %Device{removed_at: nil} = Repo.get!(Device, laptop)
    assert lists?(ctx, token, laptop)
    assert halves.(bob_browser) == %{waiting: false, taken_out: true}
    assert page.(ada_browser, "/devices/#{laptop}") =~ "An owner took it out"
    hers = page.(ada_browser, list)
    assert hers =~ "An owner took it out" and not (hers =~ "let-in")

    # Taken out again, and asked about again, it is not there.
    for conn <- [take_out.(claim), get(bob_browser, ask)],
        do: assert(Phoenix.Flash.get(conn.assigns.flash, :error) =~ "not in this organisation")

    # It is not among those that wait, and stays out when none does any more.
    for said <- ["on", "off"] do
      post(bob_browser, list <> "/approval", %{"approval" => said})
      assert halves.(bob_browser) == %{waiting: false, taken_out: true}
      assert {404, _none} = api(native, :get, node)
    end

    # Let back in, it has the address it had, and shares nothing until it is asked.
    [_all, claim] =
      Regex.run(
        ~r{/#{laptop}/let-in".*?name="enrollment_id" value="([^"]+)"}s,
        page.(bob_browser, list)
      )

    done = post(bob_browser, "#{list}/#{laptop}/let-in", %{"enrollment_id" => claim})
    assert Phoenix.Flash.get(done.assigns.flash, :info) =~ "was let in"
    addressed!(native, fold.id, laptop)
    assert %{"address" => ^address} = api!(native, :get, node, 200)
    assert halves.(bob_browser) == %{waiting: false, taken_out: false}
    assert page.(ada_browser, "/devices/#{laptop}") =~ "In, at #{address}"
    assert shares_of(ctx, token, laptop) == []
    read_events_until(listed?)
    share!(ctx, token, fold, 22, "ssh")
    assert [%{"port" => 22}] = shares_of(ctx, token, laptop)

    assert {"DELETE", "/api/v1#{node}/place"} in Lossy.lost()
    refute State.paused?()
  end

  # Everything a person does here is a form on a page as well.
  test "a person keeps a device of theirs out of an organisation, and lets it back", ctx do
    native = ctx.native
    {ada_browser, ada} = signed_up(unique_email())
    {bob_browser, bob} = signed_up(unique_email())
    {:ok, den} = Orgs.create(bob, "Den")
    deliver_all()
    {:ok, _invite, invite} = Invites.create(bob, den.id, nil)
    assert {:ok, :joined, _org} = Invites.accept(ada, invite, unique_caller())
    deliver_all()
    den = Repo.reload!(den)

    joins = fn label ->
      token = cli_login!(ctx, ada_browser, label)
      material = enrol!(ctx, token, label)["enrollment"]
      node = addressed!(native, Repo.reload!(Orgs.personal(ada)).id, register!(material))
      assert {200, _bound} = cli(ctx, token, :put, "/device", json: %{node_id: node})
      read_events_until(fn -> Repo.get(Device, node) end)
      {token, node}
    end

    page = fn node -> ada_browser |> get("/devices/#{node}") |> html_response(200) end
    owners = fn path -> bob_browser |> get("/orgs/#{den.slug}#{path}") |> html_response(200) end

    # Presses what the page offers, with what its form holds.
    press = fn node, what ->
      action = "/devices/#{node}/orgs/#{den.slug}/#{what}"

      [_all, claim] =
        Regex.run(~r{"#{action}".*?name="enrollment_id" value="([^"]+)"}s, page.(node))

      pressed = post(ada_browser, action, %{"enrollment_id" => claim})
      assert Phoenix.Flash.get(pressed.assigns.flash, :info)
    end

    here? = fn node ->
      {status, _body} = api(native, :get, "/networks/#{den.id}/nodes/#{node}")
      status == 200
    end

    listed? = fn node -> Enum.any?(Orgs.devices(den), &(&1.node_id == node)) end

    {token, laptop} = joins.("laptop")
    addressed!(native, den.id, laptop)
    %{"address" => address} = api!(native, :get, "/networks/#{den.id}/nodes/#{laptop}", 200)
    read_events_until(fn -> listed?.(laptop) end)
    share!(ctx, token, den, 22, "ssh")
    assert [%{"port" => 22}] = shares_of(ctx, token, laptop)
    assert page.(laptop) =~ "In, at #{address}"

    # Kept out, it is not there, and what it shared there is closed. Closing in
    # our books what the control plane closed itself holds nothing up.
    press.(laptop, "keep-out")
    refute here?.(laptop)
    deliver_all()
    refute State.paused?()
    assert page.(laptop) =~ "You keep it out"
    assert [%{removed_at: %DateTime{}}] = Repo.all(from(s in Share, where: s.org_id == ^den.id))
    read_events_until(fn -> not listed?.(laptop) end)
    assert %Device{removed_at: nil} = Repo.get!(Device, laptop)
    assert lists?(ctx, token, laptop)

    # Its organisation's owner sees that it lost its address, and not that
    # Ada did it. The page about it is hers alone.
    {:ok, _org, %{events: events}} = Inspection.activity(bob, den.slug)
    ended = Enum.filter(events, &(&1.what == {"node_grant_events", "deactivated"}))
    assert ended != []
    refute Enum.any?(ended, &(&1.by == ada.label))
    assert owners.("/activity") =~ "lost its address here"
    assert bob_browser |> get("/devices/#{laptop}") |> html_response(404)

    # Let back, it has the address it had, and shares nothing until it is asked.
    press.(laptop, "let-back")
    addressed!(native, den.id, laptop)
    assert page.(laptop) =~ "In, at #{address}"
    assert shares_of(ctx, token, laptop) == []
    read_events_until(fn -> listed?.(laptop) end)
    share!(ctx, token, den, 22, "ssh")
    assert [%{"port" => 22}] = shares_of(ctx, token, laptop)

    # Kept out, or let back, with nobody here to hear of it.
    unheard = fn method ->
      %Device{enrollment_id: claim} = Repo.get!(Device, laptop)

      assert {:ok, %{"absent" => absent}} =
               Direct.change(ada, "abs", %{
                 method: method,
                 path: "/networks/#{den.id}/nodes/#{laptop}/absence",
                 body: %{"enrollment_id" => claim}
               })

      assert absent == (method == :put)
    end

    service = fn ->
      path = "/networks/#{den.id}/services?node_id=#{laptop}"
      assert %{"services" => [%{"port" => 22} = service]} = api!(native, :get, path, 200)
      service["state"]
    end

    live = from(s in Share, where: s.org_id == ^den.id and is_nil(s.removed_at))

    # It lost its place and has it again between two reads, so the share is live
    # here still. The port is closed, and opens when `6net share` asks for it.
    unheard.(:put)
    unheard.(:delete)
    addressed!(native, den.id, laptop)
    assert [%Share{id: share}] = Repo.all(live)
    assert service.() == "removed"
    assert shares_of(ctx, token, laptop) == []
    share!(ctx, token, den, 22, "ssh")
    assert service.() == "approved"
    assert [%{"port" => 22}] = shares_of(ctx, token, laptop)
    assert [%Share{id: ^share}] = Repo.all(live)

    # Kept out so, and not let back, the reader withdraws the share.
    unheard.(:put)
    assert Repo.exists?(live)
    read_events_until(fn -> not Repo.exists?(live) end)
    deliver_all()
    refute State.paused?()

    # The organisation begins to ask. A device that waits is off the owner's
    # list while it is kept out, and on it again after.
    path = "/orgs/#{den.slug}/devices"
    post(bob_browser, path <> "/approval", %{"approval" => "on"})
    {_token, phone} = joins.("phone")
    assert page.(phone) =~ "Waiting for an owner to let it in"
    waiting = owners.("/devices")
    assert waiting =~ phone
    refute waiting =~ laptop
    press.(phone, "keep-out")
    refute owners.("/devices") =~ phone
    press.(phone, "let-back")
    assert owners.("/devices") =~ phone

    # Let in while it is kept out, on a page from before, the owner is told what
    # they always are. It comes in when Ada lets it back.
    press.(phone, "keep-out")

    [_all, claim] =
      Regex.run(~r{/#{phone}/let-in".*?name="enrollment_id" value="([^"]+)"}s, waiting)

    activity = fn ->
      {:ok, _org, %{events: events}} = Inspection.activity(bob, den.slug)
      {events, Regex.replace(~r/name="_csrf_token" value="[^"]*"/, owners.("/activity"), "")}
    end

    before = activity.()
    done = post(bob_browser, "#{path}/#{phone}/let-in", %{"enrollment_id" => claim})
    assert Phoenix.Flash.get(done.assigns.flash, :info) =~ "was let in"
    refute here?.(phone)
    assert activity.() == before

    # Nor has the organisation's activity anything of its being taken out.
    place = "/networks/#{den.id}/nodes/#{phone}/place"
    assert %{} = api!(native, :delete, place, 200, %{enrollment_id: claim})
    assert activity.() == before

    # The owner's list has it, as any other that was taken out.
    [_before, taken_out] = String.split(owners.("/devices"), ~s(id="removed-title"), parts: 2)
    assert taken_out =~ "#{path}/#{phone}/let-in"

    # Let in again and let back, it comes in by Bob.
    post(bob_browser, "#{path}/#{phone}/let-in", %{"enrollment_id" => claim})
    press.(phone, "let-back")
    addressed!(native, den.id, phone)
    {events, _page} = activity.()
    given = Enum.find(events, &match?({"node_grant_events", _type}, &1.what))
    assert %{what: {_ledger, "granted"}, by: by} = given
    assert by == bob.label

    # The laptop was in before it was kept out, so it need not wait.
    press.(laptop, "let-back")
    addressed!(native, den.id, laptop)

    # With its sign-in expired it keeps its address, and is not said to be in.
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()

    assert %{"claim_lapsed" => true} =
             api!(native, :put, "/nodes/#{laptop}/claim-expiry", 200, %{
               expires_at: past,
               shorten: true
             })

    assert here?.(laptop)
    assert page.(laptop) =~ "sign-in has expired"
    refute page.(laptop) =~ "In, at"

    for method <- ["PUT", "DELETE"],
        do: assert({method, "/api/v1/networks/#{den.id}/nodes/#{laptop}/absence"} in Lossy.lost())

    refute State.paused?()
  end

  # The page of an invitation, where every answer to a change is lost once too.
  test "somebody who is invited says which of their devices come in with them", ctx do
    native = ctx.native
    {ada_browser, ada} = signed_up(unique_email())
    {_bob_browser, bob} = signed_up(unique_email())
    {:ok, nook} = Orgs.create(bob, "Nook")
    deliver_all()
    nook = Repo.reload!(nook)

    [laptop, phone] =
      for label <- ["laptop", "phone"] do
        token = cli_login!(ctx, ada_browser, label)
        material = enrol!(ctx, token, label)["enrollment"]
        node = addressed!(native, Repo.reload!(Orgs.personal(ada)).id, register!(material))
        read_events_until(fn -> Repo.get(Device, node) end)
        node
      end

    # Opens an invitation, and joins with these devices ticked. Returns the ones
    # that the page had ticked.
    joins = fn ticked ->
      {:ok, _invite, invite} = Invites.create(bob, nook.id, nil)
      browser = ada_browser |> post("/invites", %{"token" => invite}) |> recycle()
      page = browser |> get("/invites/confirm") |> html_response(200)

      form =
        for [_all, node, claim, shown] <-
              Regex.scan(
                ~r{name="devices\[([^\]]+)\]\[claim\]" value="([^"]+)".*?\[shown\]" value="(\w+)"}s,
                page
              ),
            into: %{} do
          box = if node in ticked, do: %{"in" => "1"}, else: %{}
          {node, Map.merge(%{"claim" => claim, "shown" => shown}, box)}
        end

      assert Enum.sort(Map.keys(form)) == Enum.sort([laptop, phone])
      joined = post(browser, "/invites/accept", %{"org" => nook.id, "devices" => form})
      assert redirected_to(joined) == "/orgs/#{nook.slug}"
      deliver_all()
      for {node, %{"shown" => "in"}} <- form, do: node
    end

    had_a_place? = fn node ->
      path = "/networks/#{nook.id}/timeline"
      api!(native, :get, path, 200) |> inspect(limit: :infinity) |> String.contains?(node)
    end

    # The phone is left out, and was never in.
    assert Enum.sort(joins.([laptop])) == Enum.sort([laptop, phone])
    addressed!(native, nook.id, laptop)
    assert {404, _body} = api(native, :get, "/networks/#{nook.id}/nodes/#{phone}")
    assert had_a_place?.(laptop)
    refute had_a_place?.(phone)
    kept_out = ada_browser |> get("/devices/#{phone}") |> html_response(200)
    assert kept_out =~ "You keep it out"

    # That holds when she leaves and is invited again, until she ticks it.
    assert ada_browser |> post("/orgs/#{nook.slug}/leave") |> redirected_to()
    deliver_all()
    assert joins.([laptop, phone]) == [laptop]
    for node <- [laptop, phone], do: addressed!(native, nook.id, node)

    for method <- ["PUT", "DELETE"],
        do: assert({method, "/api/v1/networks/#{nook.id}/nodes/#{phone}/absence"} in Lossy.lost())

    refute State.paused?()
  end

  # Joined within the request, as where no answer is lost.
  test "the answer to a join from the CLI tells how each of the person's devices stands", ctx do
    native = ctx.native
    {ada_browser, ada} = signed_up(unique_email())
    {_bob_browser, bob} = signed_up(unique_email())
    {:ok, yard} = Orgs.create(bob, "Yard")
    deliver_all()
    yard = Repo.reload!(yard)
    assert {:ok, _org} = Approval.put(bob, yard.slug, true)

    [{token, laptop}, {_token, phone}] =
      for label <- ["laptop", "phone"] do
        token = cli_login!(ctx, ada_browser, label)
        material = enrol!(ctx, token, label)["enrollment"]
        node = addressed!(native, Repo.reload!(Orgs.personal(ada)).id, register!(material))

        read_events_until(fn ->
          Enum.any?(Orgs.devices(Orgs.personal(ada)), &(&1.node_id == node))
        end)

        {token, node}
      end

    # She keeps the phone out before she joins, as the invitation's page does.
    said =
      for node <- [laptop, phone], into: %{} do
        claim = Repo.get!(Device, node).enrollment_id || ""
        {node, %{claim: claim, kept_out: false, comes_in: node == laptop}}
      end

    assert Absences.before_joining(ada, yard, said) == :ok
    deliver_all()
    Lossy.lose_no_more()

    {:ok, _invite, invite} = Invites.create(bob, yard.id, nil)
    body = %{token: invite, with_devices: true}
    assert {200, answer} = cli(ctx, token, :post, "/invites/accept", json: body)
    assert %{"result" => "joined", "in_force" => true, "devices" => devices} = answer

    assert Enum.map(devices, &{&1["node_id"], &1["state"]}) ==
             [{laptop, "waiting"}, {phone, "kept_out"}]
  end

  # The design's check that the test does not pass for the wrong reason.
  test "with Ada's membership of Acme withheld, step 5 fails", ctx do
    native = ctx.native
    {ada_browser, ada} = signed_up(unique_email())
    {_bob_browser, bob} = signed_up(unique_email())
    {:ok, beta} = Orgs.create(bob, "Beta")
    {:ok, acme} = Orgs.create(bob, "Acme")
    deliver_all()

    {:ok, _invite, invite} = Invites.create(bob, acme.id, nil)
    assert {:ok, :joined, _org} = Invites.accept(ada, invite, unique_caller())

    # Withheld: the command that makes her a member of Acme there is never
    # sent.
    assert {1, _} =
             Repo.update_all(
               from(c in Command,
                 where:
                   c.kind == :add_member and c.org_id == ^acme.id and c.account_id == ^ada.id,
                 where: c.state in ^Command.unfinished()
               ),
               set: [state: :cancelled]
             )

    deliver_all()

    token = cli_login!(ctx, ada_browser, "laptop")
    material = enrol!(ctx, token, "laptop")["enrollment"]
    [beta, acme] = for org <- [beta, acme], do: Repo.reload!(org)
    personal = Repo.reload!(Orgs.personal(ada))
    laptop = addressed!(native, personal.id, register!(material))

    assert_raise ExUnit.AssertionError, fn -> step_5!(native, laptop, personal, acme, beta) end
  end
end
