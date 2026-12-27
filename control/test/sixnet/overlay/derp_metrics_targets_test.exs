defmodule Sixnet.Overlay.DerpMetricsTargetsTest do
  @moduledoc """
  Which relays the metrics cron reads, where, and with whose token: a token
  is one relay's, and goes to that relay's own host and port and nowhere else.
  """

  # Writes the application env.
  use Sixnet.DataCase, async: false

  import ExUnit.CaptureLog

  alias Sixnet.Overlay.DerpMetricsWorker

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

  defp token(token) do
    worker = Application.get_env(:sixnet, DerpMetricsWorker)
    Application.put_env(:sixnet, DerpMetricsWorker, Keyword.put(worker, :token, token))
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

    test "a token that has '=' and ';' in it is still one bare token" do
      for bare <- ["c2VjcmV0LXRva2Vu==", "ab;cd=ef", "900", "=900"] do
        token(bare)
        assert [%{region_id: 900, token: ^bare}] = DerpMetricsWorker.targets()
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
      token("900=token-of-the-old-relay;901=token-of-the-new-relay")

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
      token("900=token-of-the-old-relay;901=token-of-the-new-relay")
      relay(&Req.Test.text(&1, body()))
      assert {:ok, _readings} = minute(@t0)
      before = Enum.sort(scrapes())

      regions([Map.put(@old, :draining, true), Map.put(@new, :preferred, true)])
      assert {:ok, _readings} = minute(@t0 + 60)

      assert Enum.sort(scrapes()) == before
    end

    test "a region with no token is not read, preferred or not" do
      token("901=token-of-the-new-relay")
      relay(&Req.Test.text(&1, body()))

      assert {:ok, readings} = minute(@t0)
      assert Map.keys(readings) == [901]

      assert scrapes() == [
               {{:https, "relay-b.example", 8443, "/metrics"}, "Bearer token-of-the-new-relay"}
             ]
    end

    test "a bare token is refused, and is not said" do
      token("one-token-for-which-relay")
      message = refused(~r/names no region, and more than one relay region is advertised/)
      refute message =~ "one-token"
    end

    test "a region that is not advertised, or named twice, is refused, and nothing is said" do
      token("900=token-of-the-old-relay;902=token-of-another")
      message = refused(~r/names a region that is not advertised/)
      refute message =~ "token-of"
      refute message =~ "902"

      token("900=token-of-the-old-relay;900=token-of-another")
      message = refused(~r/names a region more than once/)
      refute message =~ "token-of"
    end

    test "a part that is not region=token makes the whole a bare token, which is refused" do
      for text <- ["900=token-a;token-b", "900=;901=token-b", "old=token-a;901=token-b"] do
        token(text)
        message = refused(~r/names no region/)
        refute message =~ "token-"
      end
    end

    # A relay that answers with a redirect is not followed, so its token is
    # never presented to the place it pointed at.
    test "a redirect to another host or port is an error, and carries no token there" do
      token("900=token-of-the-old-relay;901=token-of-the-new-relay")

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

      assert log =~ "DERP relay metrics could not be read: {:http, 307} [region 900]"
      assert log =~ "[region 901]"
      refute log =~ "token-of"
    end

    test "each region's state is its own from one minute to the next" do
      token("900=token-of-the-old-relay;901=token-of-the-new-relay")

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
      token("900=token-of-the-old-relay;901=token-of-the-new-relay")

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
