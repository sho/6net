defmodule Sixnet.Overlay.DerpMetricsWireTest do
  @moduledoc """
  What the metrics cron puts on the wire, through the real HTTP client, to
  TLS listeners on loopback that write down every `Authorization` they are
  sent. `DerpMetricsTargetsTest` asks the same of a stub; this asks it of the
  client, which is where a header or a URL is finally read.
  """

  # Writes the application env.
  use Sixnet.DataCase, async: false

  import ExUnit.CaptureLog

  alias Sixnet.Overlay.DerpMetricsWorker

  @t0 1_764_000_000
  @body """
  derpex_gentility_events_connected 1
  derpex_gentility_cache_entries 7
  """

  defmodule Listener do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, name: name, test: test, answer: answer) do
      bearer = conn |> Plug.Conn.get_req_header("authorization") |> List.first()
      send(test, {:heard, name, conn.host, conn.request_path, bearer})
      answer.(conn)
    end
  end

  # One certificate for both names loopback goes by, and the authority that
  # signed it, which is all the client is given to trust.
  setup_all do
    key = [digest: :sha256, key: {:rsa, 2048, 65_537}]

    names =
      {:Extension, {2, 5, 29, 17}, false, dNSName: ~c"localhost", iPAddress: <<127, 0, 0, 1>>}

    made =
      :public_key.pkix_test_data(%{
        server_chain: %{root: key, intermediates: [], peer: [{:extensions, [names]} | key]},
        client_chain: %{root: key, intermediates: [], peer: key}
      })

    %{
      server: Keyword.take(made.server_config, [:cert, :key]),
      trusted: made.client_config[:cacerts]
    }
  end

  setup %{trusted: trusted} do
    overlay = Application.get_env(:sixnet, Sixnet.Overlay)
    worker = Application.get_env(:sixnet, DerpMetricsWorker)

    on_exit(fn ->
      Application.put_env(:sixnet, Sixnet.Overlay, overlay)
      Application.put_env(:sixnet, DerpMetricsWorker, worker)
    end)

    # No stub: the request goes to the network.
    settings(plug: nil, req: [connect_options: [transport_opts: [cacerts: trusted]]])
  end

  defp settings(changes) do
    worker = Application.get_env(:sixnet, DerpMetricsWorker)
    Application.put_env(:sixnet, DerpMetricsWorker, Keyword.merge(worker, changes))
  end

  defp token(token), do: settings(token: token, tokens: nil)
  defp tokens(tokens), do: settings(token: nil, tokens: tokens)

  defp regions(list) do
    overlay = Application.get_env(:sixnet, Sixnet.Overlay)

    Application.put_env(
      :sixnet,
      Sixnet.Overlay,
      Keyword.put(overlay, :derp_regions, Jason.encode!(list))
    )
  end

  defp region(id, host, port, marks \\ %{}) do
    Map.merge(%{id: id, code: "r#{id}", name: "R#{id}", host: host, derp_port: port}, marks)
  end

  # A TLS listener on loopback. Its port.
  defp listen(context, name, answer \\ &Plug.Conn.send_resp(&1, 200, @body)) do
    pid =
      start_supervised!(
        {Bandit,
         plug: {Listener, name: name, test: self(), answer: answer},
         scheme: :https,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [transport_options: context.server]},
        id: name
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    port
  end

  defp heard do
    receive do
      {:heard, name, host, path, bearer} -> [{name, host, path, bearer} | heard()]
    after
      100 -> []
    end
  end

  defp minute(at), do: DerpMetricsWorker.perform(%Oban.Job{args: %{"at" => at}})

  test "each relay hears its own token, and moving the preferred mark changes nothing",
       context do
    old = listen(context, :old)
    new = listen(context, :new)
    _elsewhere = listen(context, :elsewhere)

    tokens("900=token-of-the-old-relay;901=token-of-the-new-relay")
    regions([region(900, "localhost", old, %{preferred: true}), region(901, "127.0.0.1", new)])

    expected = [
      {:new, "127.0.0.1", "/metrics", "Bearer token-of-the-new-relay"},
      {:old, "localhost", "/metrics", "Bearer token-of-the-old-relay"}
    ]

    assert {:ok, %{900 => %{cache_entries: 7}, 901 => %{cache_entries: 7}}} = minute(@t0)
    assert Enum.sort(heard()) == expected

    regions([
      region(900, "localhost", old, %{draining: true}),
      region(901, "127.0.0.1", new, %{preferred: true})
    ])

    assert {:ok, %{900 => _old, 901 => _new}} = minute(@t0 + 60)
    assert Enum.sort(heard()) == expected
  end

  # The defect: read as one bare token, this sent region 900's relay the token
  # of a relay that is not even advertised.
  test "a keyed setting with a part that is not region=token sends nothing", context do
    old = listen(context, :old)
    regions([region(900, "localhost", old, %{preferred: true})])

    for text <- ["901=token-of-another-relay;900=", ";900=token-a", "0900=token-a"] do
      tokens(text)
      assert_raise ArgumentError, fn -> DerpMetricsWorker.load!() end
      assert_raise ArgumentError, fn -> minute(@t0) end
    end

    assert heard() == []
  end

  # The defect: the client refused the header, and its refusal, which quotes
  # the header, was logged.
  test "a token a header cannot carry is not sent, and is not said", context do
    old = listen(context, :old)
    regions([region(900, "localhost", old, %{preferred: true})])

    token("secret-token\nx-other: 1")
    log = capture_log(fn -> assert minute(@t0) == :ok end)

    assert log =~ "OVERLAY_DERP_OPERATIONS_TOKEN is not visible ASCII"
    refute log =~ "secret-token"

    tokens("900=secret-token\nx-other: 1")
    error = assert_raise ArgumentError, fn -> DerpMetricsWorker.load!() end
    refute error.message =~ "secret-token"

    assert heard() == []
  end

  # The defect: `localhost@127.0.0.1` is, in a URL, the host 127.0.0.1.
  test "a host that would name another place in a URL sends nothing there", context do
    elsewhere = listen(context, :elsewhere)
    token("the-one-token")

    for host <- ["localhost@127.0.0.1", "localhost:#{elsewhere}?", "localhost:#{elsewhere}#"] do
      regions([region(900, host, elsewhere, %{preferred: true})])
      assert_raise ArgumentError, fn -> DerpMetricsWorker.load!() end
      assert_raise ArgumentError, fn -> minute(@t0) end
    end

    assert heard() == []
  end

  test "a redirect is not followed, so the token goes nowhere else", context do
    elsewhere = listen(context, :elsewhere)

    old =
      listen(context, :old, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "https://127.0.0.1:#{elsewhere}/metrics")
        |> Plug.Conn.send_resp(307, "")
      end)

    token("the-one-token")
    regions([region(900, "localhost", old, %{preferred: true})])

    log = capture_log(fn -> assert minute(@t0) == :ok end)

    assert heard() == [{:old, "localhost", "/metrics", "Bearer the-one-token"}]
    assert log =~ "DERP relay metrics could not be read: http 307 [region 900]"
    refute log =~ "the-one-token"
  end

  test "what the client says of a relay it cannot read is not logged", context do
    token("the-one-token")

    # Nothing listens here.
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, closed} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    regions([region(900, "localhost", closed, %{preferred: true})])
    log = capture_log(fn -> assert minute(@t0) == :ok end)
    assert log =~ "DERP relay metrics could not be read: refused [region 900]"
    refute log =~ "the-one-token"

    # A listener whose certificate the client was not given to trust.
    old = listen(context, :old)
    regions([region(900, "localhost", old, %{preferred: true})])
    settings(req: [connect_options: [transport_opts: [cacerts: []]]])

    log = capture_log(fn -> assert minute(@t0) == :ok end)
    assert log =~ "DERP relay metrics could not be read: tls [region 900]"
    refute log =~ "the-one-token"
    assert heard() == []
  end
end
