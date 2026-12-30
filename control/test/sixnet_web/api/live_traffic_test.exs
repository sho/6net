defmodule SixnetWeb.Api.LiveTrafficTest do
  @moduledoc """
  `GET /networks/:network_id/traffic/live` over a real connection, because what
  matters of it is what is sent before it ends and what is left when it has.
  """

  # Not async: the server's processes use this test's database connection.
  use SixnetWeb.ConnCase, async: false

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Traffic.Live
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias SixnetWeb.Api.LiveTrafficController

  defmodule Quick do
    @moduledoc "The endpoint, with a keepalive a test can wait for."
    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> Plug.Conn.put_private(:traffic_keepalive_ms, 100)
      |> SixnetWeb.Endpoint.call(SixnetWeb.Endpoint.init([]))
    end
  end

  defmodule Gone do
    @moduledoc "A connection that takes one chunk, and is closed by the next."
    def send_chunked(:open, _status, _headers), do: {:ok, nil, :open}
    def chunk(:open, _first), do: {:ok, nil, :closed}
    def chunk(:closed, _next), do: {:error, :closed}
  end

  setup do
    platform!()
    {:ok, tenant, credential} = Tenants.create("tenant-#{System.unique_integer([:positive])}")
    network = network!(credential)
    [one, two] = for _ <- 1..2, do: machine_node!(credential, network)
    live = traffic_live!(network)
    server = start_supervised!({Bandit, plug: Quick, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    %{
      tenant: tenant,
      credential: credential,
      network: network,
      one: one,
      two: two,
      live: live,
      port: port
    }
  end

  # A connection of its own, read as it comes.
  defp open!(ctx, opts \\ []) do
    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, ctx.port, [:binary, active: false, packet: :raw])

    network = Keyword.get(opts, :network, ctx.network)
    accept = Keyword.get(opts, :accept, "text/event-stream")
    credential = Keyword.get(opts, :credential, ctx.credential)

    :ok =
      :gen_tcp.send(socket, [
        "GET /api/v1/networks/#{network}/traffic/live HTTP/1.1\r\n",
        "host: localhost\r\naccept: #{accept}\r\n",
        Keyword.get(opts, :headers, ""),
        "authorization: Bearer #{credential}\r\n\r\n"
      ])

    socket
  end

  # Everything sent, until it matches or five seconds have gone.
  defp read_until(socket, pattern, read \\ "", deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 5_000
    left = deadline - System.monotonic_time(:millisecond)

    cond do
      read =~ pattern ->
        read

      left <= 0 ->
        flunk("no #{inspect(pattern)} in #{inspect(read)}")

      true ->
        case :gen_tcp.recv(socket, 0, left) do
          {:ok, more} -> read_until(socket, pattern, read <> more, deadline)
          {:error, reason} -> flunk("#{reason} before #{inspect(pattern)} in #{inspect(read)}")
        end
    end
  end

  defp data(read, event) do
    [_, data] = Regex.run(~r/event: #{event}\ndata: (.*)\n\n/, read)
    Jason.decode!(data)
  end

  defp eventually(check, tries \\ 300) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(check, tries - 1)
    end
  end

  defp report!(ctx, bytes) do
    now = System.os_time(:second)

    row = %{
      peer_address: address!(ctx.network, ctx.two),
      peer_node_id: ctx.two,
      from: now - 5,
      rx: List.duplicate(0, 6),
      tx: List.duplicate(bytes, 6),
      last_handshake_at: nil
    }

    {:ok, %{accepted: accepted}} = Live.ingest(ctx.network, ctx.one, [row])
    accepted
  end

  # Every other route's answer to a reader is `SixnetWeb.Api.ActorRoleTest`'s.
  test "is answered an actor that reads, and no role there is not", ctx do
    socket = open!(ctx, headers: "x-sixnet-actor-role: read\r\n")
    assert read_until(socket, ~r/event: snapshot\n/) =~ ~r/\AHTTP\/1.1 200/
    :ok = :gen_tcp.close(socket)

    socket = open!(ctx, headers: "x-sixnet-actor-role: admin\r\n")
    assert read_until(socket, ~r/invalid_actor_role/) =~ ~r/\AHTTP\/1.1 422/
    :ok = :gen_tcp.close(socket)
  end

  test "is a snapshot, then rates as they are measured, and leaves no watcher", ctx do
    assert report!(ctx, 1000) == 6
    refute Live.watched?(ctx.network)
    socket = open!(ctx)
    read = read_until(socket, ~r/event: rates\n.*a_to_b_bps.*\n\n/)

    assert read =~ ~r/\AHTTP\/1.1 200/
    assert read =~ ~r/content-type: text\/event-stream/
    assert read =~ ~r/cache-control: no-store/
    assert Live.watched?(ctx.network)

    # The last fifteen minutes by the second, and first.
    assert [["snapshot"] | rest] = Regex.scan(~r/event: (\w+)/, read, capture: :all_but_first)
    assert Enum.uniq(rest) == [["rates"]]
    assert %{"from" => from, "seconds" => 900, "edges" => [edge]} = data(read, "snapshot")
    assert from <= System.os_time(:second) - 890
    [a, b] = Enum.sort([ctx.one, ctx.two])
    assert %{"a" => ^a, "b" => ^b} = edge
    [sent, _received] = if a == ctx.one, do: ~w(a_to_b b_to_a), else: ~w(b_to_a a_to_b)
    assert Enum.sum_by(edge[sent <> "_bytes"], &(&1 || 0)) == 6000

    assert %{"at" => at, "edges" => [rate]} = data(read, "rates")
    assert_in_delta at, System.os_time(:second), 5
    assert rate[sent <> "_bps"] > 0

    :ok = :gen_tcp.close(socket)
    assert eventually(fn -> not Live.watched?(ctx.network) end)
    assert Process.alive?(ctx.live)
  end

  test "says it is there while nothing else is said", ctx do
    read = ctx |> open!() |> read_until(~r/(: keepalive\n\n.*){3}/s)
    assert %{"edges" => []} = data(read, "snapshot")
  end

  test "goes on with the process that replaces the one it watched", ctx do
    socket = open!(ctx)
    read_until(socket, ~r/event: rates/)
    Process.exit(ctx.live, :kill)
    read = read_until(socket, ~r/event: rates.*event: rates/s)
    refute read =~ "event: snapshot"
    assert Live.watched?(ctx.network)
    :gen_tcp.close(socket)
    assert eventually(fn -> not Live.watched?(ctx.network) end)
  end

  test "ends when the credential it was opened with is no longer good", ctx do
    socket = open!(ctx)
    read_until(socket, ~r/event: snapshot/)
    {:ok, _tenant, _new} = Tenants.rotate(ctx.tenant)

    # The last chunk: the response is complete, and the connection still open.
    read_until(socket, ~r/(\A|\r\n)0\r\n\r\n\z/)
    assert eventually(fn -> not Live.watched?(ctx.network) end)
  end

  test "is not there for another tenant, who starts and watches nothing", ctx do
    stranger = credential!()
    own = network!(stranger)

    for {credential, network, status, error} <- [
          {stranger, ctx.network, 404, "not_found"},
          {ctx.credential, UUIDv7.generate(), 404, "not_found"},
          {ctx.credential, "x", 404, "not_found"},
          {"wrong", ctx.network, 401, "unauthorized"}
        ],
        accept <- ["text/event-stream", "application/json", "*/*"] do
      socket = open!(ctx, credential: credential, network: network, accept: accept)
      read = read_until(socket, ~r/\{.*\}/)
      assert read =~ ~r/\AHTTP\/1.1 #{status}/
      assert read =~ "content-type: application/json"
      assert read =~ ~s({"error":"#{error}"})
      :gen_tcp.close(socket)
    end

    refute Live.watched?(ctx.network)
    refute Live.running?(own)

    # Nor does what one watches say anything of the other's.
    traffic_live!(own)
    socket = open!(ctx, credential: stranger, network: own)
    read_until(socket, ~r/event: snapshot/)
    assert report!(ctx, 1000) == 6
    read = read_until(socket, ~r/event: rates.*event: rates.*event: rates/s)
    refute read =~ ctx.one
    :gen_tcp.close(socket)
    assert eventually(fn -> not Live.watched?(own) end)
  end

  test "leaves nothing behind in a process whose caller went away", ctx do
    conn =
      build_conn()
      |> Map.put(:adapter, {Gone, :open})
      |> assign(:tenant, ctx.tenant)
      |> put_private(:traffic_keepalive_ms, 50)

    send(self(), {:traffic_rates, %{}})
    LiveTrafficController.stream(conn, %{"network_id" => ctx.network})
    assert eventually(fn -> not Live.watched?(ctx.network) end)
    refute_receive {:keepalive, _ref}, 150
  end

  test "the same connection serves the next request", ctx do
    socket = open!(ctx)
    read_until(socket, ~r/event: snapshot/)
    Repo.update!(Ecto.Changeset.change(ctx.tenant, disabled_at: DateTime.utc_now()))
    read_until(socket, ~r/(\A|\r\n)0\r\n\r\n\z/)
    :ok = :gen_tcp.send(socket, "GET /healthz HTTP/1.1\r\nhost: localhost\r\n\r\n")
    assert read_until(socket, ~r/HTTP\/1.1 \d+/) =~ "HTTP/1.1 200"
  end
end
