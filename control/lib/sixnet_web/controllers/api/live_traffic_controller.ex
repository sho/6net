defmodule SixnetWeb.Api.LiveTrafficController do
  @moduledoc """
  A network's live traffic, as Server-Sent Events.

  First a `snapshot`, the last fifteen minutes by the second, then `rates` once
  a second (`Sixnet.Overlay.Traffic.Live`), and a comment every fifteen seconds
  whatever else is sent. At each comment the tenant is asked about again, so a
  credential that has been replaced or disabled does not go on reading.

  The caller counts as a watcher, which makes the network's nodes report every
  two seconds, until it goes away. A refusal is the API's usual JSON, sent
  before the stream is opened.

  When the process that measures a network stops, the stream watches the one
  that takes its place, and no second `snapshot` is sent.
  """

  use SixnetWeb, :controller

  alias Sixnet.Api.Lookup
  alias Sixnet.Overlay.Traffic.Live
  alias Sixnet.Tenants
  alias SixnetWeb.Api.Reply

  @keepalive_ms 15_000

  def stream(conn, %{"network_id" => id}) do
    case Lookup.network(conn.assigns.tenant, id) do
      {:ok, network} -> follow(conn, network.id)
      {:error, reason} -> Reply.run(conn, [], fn _conn -> Reply.refuse(reason) end)
    end
  end

  # Subscribed first, so no second falls between the snapshot and the rates.
  defp follow(conn, network_id) do
    :ok = Live.subscribe(network_id)
    {monitor, ring} = watch(network_id)
    stream = %{network_id: network_id, monitor: monitor, keepalive: make_ref(), timer: nil}

    conn
    |> put_resp_content_type("text/event-stream")
    |> put_resp_header("cache-control", "no-store")
    # For a proxy that would hold the stream back until it had enough of it.
    |> put_resp_header("x-accel-buffering", "no")
    |> send_chunked(200)
    |> event("snapshot", ring)
    |> loop(schedule(conn, stream))
  end

  defp watch(network_id) do
    {:ok, pid, ring} = Live.watch(network_id, self())
    {Process.monitor(pid), ring}
  end

  # The process may serve the connection's next request, so it keeps nothing it
  # asked for here. One that dies instead is let go of by what it asked.
  defp loop({:error, _gone, conn}, stream) do
    Process.demonitor(stream.monitor, [:flush])
    :ok = Live.unsubscribe(stream.network_id)
    :ok = Live.unwatch(stream.network_id, self())
    :ok = Process.cancel_timer(stream.timer, async: false, info: false)
    drain()
    conn
  end

  defp loop({:ok, conn}, %{monitor: monitor, keepalive: keepalive} = stream) do
    receive do
      {:traffic_rates, rates} ->
        conn |> event("rates", rates) |> loop(stream)

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        {monitor, _ring} = watch(stream.network_id)
        loop({:ok, conn}, %{stream | monitor: monitor})

      {:keepalive, ^keepalive} ->
        if admitted?(conn, stream.network_id),
          do: conn |> send_chunk(": keepalive\n\n") |> loop(schedule(conn, stream)),
          else: loop({:error, :refused, conn}, stream)
    end
  end

  defp admitted?(conn, network_id) do
    with ["Bearer " <> credential] <- get_req_header(conn, "authorization"),
         {:ok, tenant} <- Tenants.authenticate(credential),
         {:ok, _network} <- Lookup.network(tenant, network_id) do
      true
    else
      _refused -> false
    end
  end

  defp event(conn, name, data),
    do: send_chunk(conn, "event: #{name}\ndata: #{Jason.encode!(data)}\n\n")

  defp send_chunk(conn, data) do
    case chunk(conn, data) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} -> {:error, reason, conn}
    end
  end

  # Tests put a shorter interval in `conn.private`.
  defp schedule(conn, stream) do
    every = Map.get(conn.private, :traffic_keepalive_ms, @keepalive_ms)
    %{stream | timer: Process.send_after(self(), {:keepalive, stream.keepalive}, every)}
  end

  defp drain do
    receive do
      {:traffic_rates, _rates} -> drain()
      {:keepalive, _ref} -> drain()
    after
      0 -> :ok
    end
  end
end
