defmodule Sixnet.Overlay.DerpMetricsTargetsTest do
  @moduledoc """
  Which relays the metrics cron reads, where, and with whose token: a token
  is one relay's, and goes to that relay's own host and port and nowhere else.
  """

  # Writes the application env.
  use Sixnet.DataCase, async: false

  import ExUnit.CaptureLog

  alias Sixnet.Overlay.DerpMetricsWorker

  # Stands where the HTTP client would, and answers as the test says.
  defmodule Answers do
    def run(request), do: Process.get(__MODULE__).(request)
  end

  @t0 1_764_000_000
  @old %{id: 900, code: "old", name: "Old", host: "relay-a.example"}
  @new %{id: 901, code: "new", name: "New", host: "relay-b.example", derp_port: 8443}
  @both [Map.put(@old, :preferred, true), @new]

  setup do
    overlay = Application.get_env(:sixnet, Sixnet.Overlay)
    worker = Application.get_env(:sixnet, DerpMetricsWorker)

    on_exit(fn ->
      Application.put_env(:sixnet, Sixnet.Overlay, overlay)
      Application.put_env(:sixnet, DerpMetricsWorker, worker)
    end)
  end

  defp regions(list) do
    overlay = Application.get_env(:sixnet, Sixnet.Overlay)

    Application.put_env(
      :sixnet,
      Sixnet.Overlay,
      Keyword.put(overlay, :derp_regions, Jason.encode!(list))
    )
  end

  defp six_settings(changes) do
    overlay = Application.get_env(:sixnet, Sixnet.Overlay)

    Application.put_env(
      :sixnet,
      Sixnet.Overlay,
      overlay
      |> Keyword.delete(:derp_regions)
      |> Keyword.update!(:derp, &Keyword.merge(&1, changes))
    )
  end

  # `OVERLAY_DERP_OPERATIONS_TOKEN`: one token, for the one region.
  defp token(token), do: settings(token: token, tokens: nil)

  # `OVERLAY_DERP_OPERATIONS_TOKENS`: `region=token;region=token`.
  defp tokens(tokens), do: settings(token: nil, tokens: tokens)

  defp settings(changes) do
    worker = Application.get_env(:sixnet, DerpMetricsWorker)
    Application.put_env(:sixnet, DerpMetricsWorker, Keyword.merge(worker, changes))
  end

  defp refused(pattern) do
    error = assert_raise ArgumentError, pattern, fn -> DerpMetricsWorker.load!() end
    error.message
  end

  defp body(opts \\ []) do
    """
    derpex_gentility_events_connected #{Keyword.get(opts, :connected, 1)}
    derpex_gentility_nearest_lease_expiry_seconds 480
    derpex_gentility_cache_entries #{Keyword.get(opts, :entries, 7)}
    """
  end

  # Answers every call with `answer.(conn)`, and tells the test where each
  # went and what bearer it carried.
  defp relay(answer) do
    test = self()

    Req.Test.stub(DerpMetricsWorker, fn conn ->
      bearer = conn |> Plug.Conn.get_req_header("authorization") |> List.first()
      send(test, {:scraped, {conn.scheme, conn.host, conn.port, conn.request_path}, bearer})
      answer.(conn)
    end)
  end

  defp scrapes do
    receive do
      {:scraped, where, bearer} -> [{where, bearer} | scrapes()]
    after
      0 -> []
    end
  end

  # One minute of the cron on a real job row, completed, so that the next
  # minute reads back what this one recorded.
  defp minute(at) do
    job = Oban.insert!(DerpMetricsWorker.new(%{"at" => at}))
    result = DerpMetricsWorker.perform(job)

    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
      set: [state: "completed", completed_at: DateTime.from_unix!(at)]
    )

    result
  end

  describe "one region, as every deployment had" do
    test "a bare token reads https://host/metrics, exactly as before" do
      token("the-one-token")

      assert DerpMetricsWorker.targets() == [
               %{region_id: 900, url: "https://derp.test/metrics", token: "the-one-token"}
             ]

      assert DerpMetricsWorker.load!() == :ok

      relay(&Req.Test.text(&1, body()))
      assert {:ok, %{900 => %{connected: true, cache_entries: 7}}} = minute(@t0)
      assert scrapes() == [{{:https, "derp.test", 443, "/metrics"}, "Bearer the-one-token"}]
    end

    # Nothing in the one token is read as anything but the token: not as a
    # region, and not as a list.
    test "the one token is taken as written, whatever it looks like" do
      for bare <- [
            "c2VjcmV0LXRva2Vu==",
            "ab;cd=ef",
            "900",
            "=900",
            "900=token-a",
            "901=token-b;900=",
            ";900=token-a",
            "0900=token-a",
            "900=token-a;901=token-b"
          ] do
        token(bare)
        assert [%{region_id: 900, token: ^bare}] = DerpMetricsWorker.targets()
      end
    end

    # A header cannot carry it, and the client's refusal would quote it.
    test "a token that is not visible ASCII is not sent, and is not said" do
      relay(&Req.Test.text(&1, body()))

      for unsafe <- ["secret-token\nx-other: 1", "secret token", "secret-token\t", "sécret-token"] do
        token(unsafe)

        log =
          capture_log(fn ->
            assert DerpMetricsWorker.load!() == :ok
            assert minute(@t0) == :ok
          end)

        assert scrapes() == []
        assert log =~ "OVERLAY_DERP_OPERATIONS_TOKEN is not visible ASCII"
        refute log =~ "cret"
      end
    end

    test "the keyed setting works for one region too" do
      tokens("900=the-one-token")

      assert DerpMetricsWorker.targets() == [
               %{region_id: 900, url: "https://derp.test/metrics", token: "the-one-token"}
             ]
    end

    test "both settings at once are refused, and neither is said" do
      settings(token: "the-one-token", tokens: "900=the-keyed-token")
      message = refused(~r/are both set/)
      refute message =~ "the-"
      refute message =~ "900"
    end

    # The defect: with only 900 advertised, this was read as one bare token,
    # and 900's relay was sent another relay's token.
    test "a keyed setting that is not all region=token is refused, never read as one token" do
      relay(&Req.Test.text(&1, body()))

      for text <- ["901=token-of-another;900=", "901=token-of-another", ";900=token-a"] do
        tokens(text)
        message = refused(~r/OVERLAY_DERP_OPERATIONS_TOKENS/)
        refute message =~ "token-"
        refute message =~ ~r/90[01]/

        assert_raise ArgumentError, fn -> minute(@t0) end
        assert scrapes() == []
      end
    end

    test "its own port is used, and 443 and the six settings' 0 are not written" do
      token("the-one-token")

      for {port, url} <- [
            {8443, "https://derp.test:8443/metrics"},
            {443, "https://derp.test/metrics"},
            {0, "https://derp.test/metrics"}
          ] do
        six_settings(derp_port: port)
        assert [%{url: ^url}] = DerpMetricsWorker.targets()
      end

      six_settings(derp_port: 8443)
      relay(&Req.Test.text(&1, body()))
      assert {:ok, %{900 => _reading}} = minute(@t0)
      assert scrapes() == [{{:https, "derp.test", 8443, "/metrics"}, "Bearer the-one-token"}]
    end

    test "an IPv6 host is bracketed" do
      token("the-one-token")
      six_settings(host: "2001:db8::1", derp_port: 443)
      assert [%{url: "https://[2001:db8::1]/metrics"}] = DerpMetricsWorker.targets()

      six_settings(host: "2001:db8::1", derp_port: 8443)
      assert [%{url: "https://[2001:db8::1]:8443/metrics"}] = DerpMetricsWorker.targets()

      six_settings(host: "[2001:db8::1]", derp_port: 8443)
      assert [%{url: "https://[2001:db8::1]:8443/metrics"}] = DerpMetricsWorker.targets()
    end

    test "no token, or no relay, reads nothing" do
      token(nil)
      assert DerpMetricsWorker.targets() == []
      assert minute(@t0) == :ok

      token("the-one-token")
      six_settings(host: nil)
      assert DerpMetricsWorker.targets() == []
      assert DerpMetricsWorker.load!() == :ok
    end
  end

  describe "several regions" do
    setup do
      regions(@both)
    end

    test "each relay is read at its own host and port with its own token" do
      tokens("900=token-of-the-old-relay;901=token-of-the-new-relay")

      assert DerpMetricsWorker.targets() == [
               %{
                 region_id: 900,
                 url: "https://relay-a.example/metrics",
                 token: "token-of-the-old-relay"
               },
               %{
                 region_id: 901,
                 url: "https://relay-b.example:8443/metrics",
                 token: "token-of-the-new-relay"
               }
             ]

      relay(&Req.Test.text(&1, body()))
      assert {:ok, %{900 => _old, 901 => _new}} = minute(@t0)

      assert Enum.sort(scrapes()) == [
               {{:https, "relay-a.example", 443, "/metrics"}, "Bearer token-of-the-old-relay"},
               {{:https, "relay-b.example", 8443, "/metrics"}, "Bearer token-of-the-new-relay"}
             ]
    end

    # The defect: the preferred mark moved, and the old relay's token went to
    # port 443 of the new relay's host.
    test "moving the preferred mark sends no token anywhere new" do
      tokens("900=token-of-the-old-relay;901=token-of-the-new-relay")
      relay(&Req.Test.text(&1, body()))
      assert {:ok, _readings} = minute(@t0)
      before = Enum.sort(scrapes())

      regions([Map.put(@old, :draining, true), Map.put(@new, :preferred, true)])
      assert {:ok, _readings} = minute(@t0 + 60)

      assert Enum.sort(scrapes()) == before
    end

    test "a region with no token is not read, preferred or not" do
      tokens("901=token-of-the-new-relay")
      relay(&Req.Test.text(&1, body()))

      assert {:ok, readings} = minute(@t0)
      assert Map.keys(readings) == [901]

      assert scrapes() == [
               {{:https, "relay-b.example", 8443, "/metrics"}, "Bearer token-of-the-new-relay"}
             ]
    end

    test "a bare token is refused, and is not said" do
      token("one-token-for-which-relay")
      message = refused(~r/is one relay's token, and more than one relay region is advertised/)
      refute message =~ "one-token"

      # However much it looks like the keyed setting.
      token("900=token-of-the-old-relay;901=token-of-the-new-relay")
      message = refused(~r/is one relay's token, and more than one relay region is advertised/)
      refute message =~ "token-of"
    end

    test "a region that is not advertised, or named twice, is refused, and nothing is said" do
      tokens("900=token-of-the-old-relay;902=token-of-another")
      message = refused(~r/names a region that is not advertised/)
      refute message =~ "token-of"
      refute message =~ "902"

      tokens("900=token-of-the-old-relay;900=token-of-another")
      message = refused(~r/names a region more than once/)
      refute message =~ "token-of"
    end

    test "the keyed setting is exactly region=token parts, or it is refused" do
      for text <- [
            "900=token-a;token-b",
            "900=;901=token-b",
            "old=token-a;901=token-b",
            "0900=token-a;901=token-b",
            "+900=token-a;901=token-b",
            " 900=token-a;901=token-b",
            "900 =token-a;901=token-b",
            "900=token-a;901=token-b;",
            ";900=token-a;901=token-b",
            "900=token-a;;901=token-b",
            "900=token-a; 901=token-b",
            "900=token-a;901=token-b\n",
            "900=token-a;901=token b",
            "900=token-a;901=token-b\r\nx-other: 1",
            "900=token-a;901=tökén-b",
            "900=token-a;65536=token-b",
            "900=token-a;123456=token-b",
            "900=token-a;0=token-b"
          ] do
        tokens(text)
        message = refused(~r/must be <region id>=<token> pairs/)
        refute message =~ "token-"
        refute message =~ ~r/90[01]|65536|123456/
      end
    end

    # A relay that answers with a redirect is not followed, so its token is
    # never presented to the place it pointed at.
    test "a redirect to another host or port is an error, and carries no token there" do
      tokens("900=token-of-the-old-relay;901=token-of-the-new-relay")

      relay(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "https://elsewhere.example:9443/metrics")
        |> Plug.Conn.send_resp(307, "")
      end)

      log = capture_log(fn -> assert minute(@t0) == :ok end)

      assert Enum.sort(scrapes()) == [
               {{:https, "relay-a.example", 443, "/metrics"}, "Bearer token-of-the-old-relay"},
               {{:https, "relay-b.example", 8443, "/metrics"}, "Bearer token-of-the-new-relay"}
             ]

      assert log =~ "DERP relay metrics could not be read: http 307 [region 900]"
      assert log =~ "[region 901]"
      refute log =~ "token-of"
    end

    test "each region's state is its own from one minute to the next" do
      tokens("900=token-of-the-old-relay;901=token-of-the-new-relay")

      # The old relay's stream is down throughout; the new relay's is up.
      relay(fn conn ->
        Req.Test.text(conn, body(connected: if(conn.host == "relay-a.example", do: 0, else: 1)))
      end)

      assert {:ok, first} = minute(@t0)
      assert first[900].down_since == @t0
      assert first[901].down_since == nil

      log =
        capture_log(fn ->
          assert {:ok, second} = minute(@t0 + 60)
          assert second[900].down_since == @t0
          assert second[901].down_since == nil

          for at <- [120, 180, 240, 300], do: assert({:ok, _readings} = minute(@t0 + at))
        end)

      assert log =~ "revocation stream has been down for 300 s"
      assert log =~ "[region 900]"
      refute log =~ "[region 901]"
    end

    test "one relay that cannot be read does not stop the other being read" do
      tokens("900=token-of-the-old-relay;901=token-of-the-new-relay")

      relay(fn conn ->
        if conn.host == "relay-a.example",
          do: Plug.Conn.send_resp(conn, 503, ""),
          else: Req.Test.text(conn, body(entries: 3))
      end)

      capture_log(fn ->
        assert {:ok, readings} = minute(@t0)
        assert %{901 => %{cache_entries: 3}} = readings
        refute Map.has_key?(readings, 900)
      end)
    end
  end

  describe "what is said when a relay cannot be read" do
    # The client's own words may quote the request, bearer and all.
    defp failing(answer) do
      Process.put(Answers, answer)
      settings(token: "the-one-token", tokens: nil, plug: nil, req: [adapter: Answers])
      capture_log(fn -> assert minute(@t0) == :ok end)
    end

    test "an error that quotes the bearer is not logged" do
      quoting = {:invalid_header_value, "authorization", "Bearer the-one-token"}

      for error <- [
            %Req.HTTPError{protocol: :http1, reason: quoting},
            %Req.TransportError{reason: {:failed, "Bearer the-one-token"}},
            %RuntimeError{message: "could not send Bearer the-one-token"}
          ] do
        log = failing(fn request -> {request, error} end)
        assert log =~ "DERP relay metrics could not be read: other [region 900]"
        refute log =~ "the-one-token"
      end
    end

    test "a client that raises, throws or exits is not logged either, and stops nothing" do
      for fail <- [
            fn -> raise "could not send Bearer the-one-token" end,
            fn -> throw({:header, "Bearer the-one-token"}) end,
            fn -> exit({:timeout, "Bearer the-one-token"}) end
          ] do
        log = failing(fn _request -> fail.() end)
        assert log =~ "DERP relay metrics could not be read: other [region 900]"
        refute log =~ "the-one-token"
      end
    end

    test "the reason is one of a few fixed texts" do
      for {answer, reason} <- [
            {%Req.TransportError{reason: :timeout}, "timeout"},
            {%Req.TransportError{reason: :econnrefused}, "refused"},
            {%Req.TransportError{reason: {:tls_alert, {:unknown_ca, ~c"Bearer the-one-token"}}},
             "tls"},
            {%Req.TransportError{reason: :nxdomain}, "other"},
            {%Req.HTTPError{protocol: :http1, reason: :invalid_status_line}, "invalid response"},
            {%Req.Response{status: 200, body: %{"not" => "text"}}, "invalid response"},
            {%Req.Response{status: 401, body: "Bearer the-one-token"}, "http 401"}
          ] do
        log = failing(fn request -> {request, answer} end)
        assert log =~ "DERP relay metrics could not be read: #{reason} [region 900]"
        refute log =~ "the-one-token"
      end
    end
  end

  describe "the URL a token is sent to" do
    test "names the host and the port, and /metrics" do
      for {host, port, url} <- [
            {"relay.example", 443, "https://relay.example/metrics"},
            {"relay.example", 0, "https://relay.example/metrics"},
            {"relay.example", 8443, "https://relay.example:8443/metrics"},
            {"RELAY.example.", 8443, "https://RELAY.example.:8443/metrics"},
            {"192.0.2.7", 8443, "https://192.0.2.7:8443/metrics"},
            {"2001:db8::1", 8443, "https://[2001:db8::1]:8443/metrics"},
            {"[::1]", 443, "https://[::1]/metrics"}
          ] do
        assert DerpMetricsWorker.destination(host, port) == {:ok, url}
      end
    end

    # Each of these, written into a URL, names somewhere else.
    test "is not formed from a host that would name another place" do
      for host <- [
            "localhost@127.0.0.1",
            "user:password@relay.example",
            "localhost?",
            "localhost#",
            "relay.example/elsewhere",
            "relay.example:9443",
            "relay.example%2e",
            "relay.example\\@192.0.2.7",
            "relay .example",
            ""
          ] do
        assert DerpMetricsWorker.destination(host, 38_510) == :error
      end

      assert DerpMetricsWorker.destination("relay.example", 65_536) == :error
      assert DerpMetricsWorker.destination("relay.example", -1) == :error
    end

    test "such a host is refused before that, so nothing is sent" do
      relay(&Req.Test.text(&1, body()))
      token("the-one-token")

      for host <- ["localhost@127.0.0.1", "localhost?", "localhost#", "relay.example:9443"] do
        six_settings(host: host, derp_port: 38_510)

        assert_raise ArgumentError, ~r/host must be a DNS name/, fn ->
          DerpMetricsWorker.load!()
        end

        assert_raise ArgumentError, fn -> minute(@t0) end
        assert scrapes() == []
      end
    end
  end

  # A row written before readings were kept by region holds one reading.
  test "the reading a job recorded before this change is the one relay's" do
    token("the-one-token")
    relay(&Req.Test.text(&1, body(connected: 0)))

    legacy = %{at: @t0, connected: false, down_since: @t0 - 240, authorize: %{}}
    job = Oban.insert!(DerpMetricsWorker.new(%{"at" => @t0}))

    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
      set: [
        state: "completed",
        completed_at: DateTime.from_unix!(@t0),
        meta: %{"recorded" => legacy |> :erlang.term_to_binary() |> Base.encode64()}
      ]
    )

    log =
      capture_log(fn ->
        assert {:ok, %{900 => %{down_since: since}}} = minute(@t0 + 60)
        assert since == @t0 - 240
      end)

    assert log =~ "revocation stream has been down for 300 s"
  end
end
