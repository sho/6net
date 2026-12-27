defmodule Sixnet.Overlay.DerpMetricsWorker do
  @moduledoc """
  Reads the DERP relay's admission series once a minute, and says when the
  plane is in trouble (T-642 closure 1, A8).

  Nothing else reads DERPEX's metrics. This cron reads `/metrics` on each
  relay it has a token for, keeps the few `derpex_gentility_*` series below,
  and emits them as `[:sixnet, :overlay, :derp, :relay]` telemetry, with the
  region as `region_id`. It stores no address: DERPEX labels none.

  ## Which relays, and with what

  DERPEX serves `/metrics` on the listener nodes connect to, the region's
  `host` and `derp_port`, and answers only its own `DERPEX_OPERATIONS_TOKEN` as
  a bearer. So a token belongs to one relay, and is keyed here by the region
  that relay is advertised as (`Sixnet.Overlay.DerpRegions.advertised/0`),
  which is where the host and the port come from. A relay instance id, which
  keys `OVERLAY_DERP_SECRET`, names no host.

  `OVERLAY_DERP_OPERATIONS_TOKEN` is `region=token;region=token`. A bare token
  is the one advertised region's, and is refused when there is more than one:
  moving the preferred mark would otherwise send one relay's token to another.
  `load!/0` runs at boot and also refuses a region that is not advertised, a
  region named twice, and a part that is not `region=token`. Its messages say
  nothing of the setting's contents.

  Every region with a token is read, preferred or not, so a relay nodes are
  being moved away from stays watched. A region with no token is not read. A
  token goes to its own region's host and port and nowhere else: the request
  may go to that one URL (`Sixnet.Net.Policy`), and a redirect is not followed.

  With no token, or no advertised region, it does nothing. Before a relay
  runs the plane it finds no series there and does nothing for it.

  ## The alerts, as errors to Sentry

  - **The revocation stream is down**: `events_connected` has been 0 for
    five minutes. Revocations then wait for the next reconcile, or for the
    leases to expire.
  - **Leases are running out**: the nearest cached lease expires within a
    third of a lease (200 s), while `cached` answers climb. The relay is
    serving from its cache because the plane is not answering.
  - **The unknown lane is shedding**: `reason="overloaded"`, the relay's
    label for a call refused `admission_overloaded`, climbing. This one says
    which of two things it looks like (the AM's item 2):
    - a **cold start**: a relay back with no unexpired lease sees every node
      as unknown, and Phoenix knows them, so more unknown-lane answers are
      `live` than not. A warning: it clears as the lane admits them.
    - **no usable record**: most unknown-lane answers are `no_cached_lease`.
      An error. Made-up keys look like this, because Phoenix answers them 404,
      and so does a cold relay Phoenix is not answering: DERPEX counts a 404,
      a timeout, a 5xx and a refused token under the one reason. The alert
      says neither; it says whether the revocation stream is up.

  "Climbing" compares two minutes. Each run records what it read, by region,
  on its own job row, and the next run reads that back. So the state lives on
  the last job, with no table, and one region's reading is never compared with
  another's. A first run, a region's first reading, or one after a gap,
  compares with nothing and raises no climb. Each alert names its region.

  The record is also where the rollout's exit numbers are read (T-642 closure 1,
  Rollout): whether the relay enforces, its answers and closes by label, the
  revocations its stream delivered, its reconcile passes, and whether its lease
  cache loads and persists.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 1

  import Ecto.Query

  alias Sixnet.Net
  alias Sixnet.Overlay.DerpRegions
  alias Sixnet.Repo

  require Logger

  @telemetry [:sixnet, :overlay, :derp, :relay]
  @down_alert_s 300
  # A third of Phoenix's ten-minute lease.
  @lease_low_s 200
  # A previous reading older than this is not "the minute before".
  @stale_s 180

  # `at`, Unix seconds, stands in for the clock: a cron job has no args, so it
  # reads the clock, and a test names the minute it means.
  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    case process(job) do
      {:ok, readings} ->
        record(job, readings)
        {:ok, readings}

      other ->
        other
    end
  end

  @doc false
  def process(%Oban.Job{args: args}) do
    at = Map.get(args, "at", now())
    targets = targets()
    previous = previous(at, targets)

    readings =
      for target <- targets,
          {:ok, reading} <- [watch(target, at, previous[target.region_id])],
          into: %{},
          do: {target.region_id, reading}

    if readings == %{}, do: :ok, else: {:ok, readings}
  end

  @typedoc "One relay to read: its region, its `/metrics` and its own token."
  @type target :: %{region_id: pos_integer(), url: String.t(), token: String.t()}

  @doc """
  The relays to read, lowest region first. Raises on a setting `load!/0`
  refuses. See the moduledoc.
  """
  @spec targets() :: [target()]
  def targets do
    regions = DerpRegions.advertised()

    for {region_id, token} <- Enum.sort(tokens(regions)) do
      region = Enum.find(regions, &(&1.id == region_id))
      %{region_id: region_id, url: url(region), token: token}
    end
  end

  @doc "Checks the tokens at boot. Raises on a setting the moduledoc refuses."
  @spec load!() :: :ok
  def load! do
    _targets = targets()
    :ok
  end

  # Keyed when every part is `<digits>=<token>`. Anything else is one bare
  # token, which may itself contain `=` or `;`.
  defp tokens(regions) do
    case Application.get_env(:sixnet, __MODULE__, [])[:token] do
      token when token in [nil, ""] ->
        %{}

      token when is_binary(token) ->
        parts = String.split(token, ";", trim: true)

        if parts != [] and Enum.all?(parts, &(&1 =~ ~r/\A\d+=./s)),
          do: keyed(parts, regions),
          else: bare(token, regions)
    end
  end

  defp bare(_token, []), do: %{}
  defp bare(token, [region]), do: %{region.id => token}

  defp bare(_token, _several) do
    refuse!(
      "names no region, and more than one relay region is advertised: " <>
        "write it as <region id>=<token> pairs separated by ';'"
    )
  end

  defp keyed(parts, regions) do
    pairs =
      for part <- parts do
        [region, token] = String.split(part, "=", parts: 2)
        {String.to_integer(region), token}
      end

    ids = Enum.map(pairs, &elem(&1, 0))

    cond do
      ids != Enum.uniq(ids) -> refuse!("names a region more than once")
      ids -- Enum.map(regions, & &1.id) != [] -> refuse!("names a region that is not advertised")
      true -> Map.new(pairs)
    end
  end

  # Nothing of the setting is repeated: a mistyped one may be all token.
  @spec refuse!(String.t()) :: no_return()
  defp refuse!(why), do: raise(ArgumentError, "OVERLAY_DERP_OPERATIONS_TOKEN " <> why)

  # The listener nodes use. 443 is https's own port, and 0 is how the six
  # settings say "the default", so neither is written.
  defp url(%{host: host, derp_port: port}) do
    host = if String.contains?(host, ":"), do: "[" <> host <> "]", else: host
    port = if port in [0, 443], do: "", else: ":#{port}"
    "https://#{host}#{port}/metrics"
  end

  # The readings are kept on the job's own row, under `meta`, by region, so
  # the next run can compare each with its own. A job run inline in a test has no row; nothing is
  # kept then.
  @recorded_key "recorded"

  defp record(%Oban.Job{id: nil}, _readings), do: :ok

  defp record(%Oban.Job{id: id, meta: meta}, readings) do
    encoded = readings |> :erlang.term_to_binary() |> Base.encode64()
    meta = Map.put(meta || %{}, @recorded_key, encoded)

    Repo.update_all(from(job in Oban.Job, where: job.id == ^id), set: [meta: meta])
    :ok
  end

  defp fetch_recorded(%Oban.Job{meta: %{@recorded_key => encoded}}) do
    with {:ok, binary} <- Base.decode64(encoded) do
      {:ok, :erlang.binary_to_term(binary, [:safe])}
    end
  rescue
    ArgumentError -> :error
  end

  defp fetch_recorded(%Oban.Job{}), do: :error

  defp watch(%{region_id: region_id, url: url, token: token}, at, previous) do
    case scrape(url, token) do
      {:ok, series} when series != %{} ->
        reading = reading(series, at, previous)
        measure(reading, region_id)
        alert(reading, region_id)
        {:ok, Map.drop(reading, [:deltas])}

      {:ok, _none} ->
        :none

      {:error, reason} ->
        Logger.warning(
          "DERP relay metrics could not be read: #{inspect(reason)} [region #{region_id}]"
        )

        :none
    end
  end

  # `redirect: false` is `Sixnet.Net`'s rule too. It is said here as well
  # because this request carries one relay's token: an answer that points
  # somewhere else is an error, never somewhere to send it.
  defp scrape(url, token) do
    request =
      [url: url, auth: {:bearer, token}, receive_timeout: 10_000, retry: false, redirect: false]
      |> Req.new()
      |> with_plug()

    case Net.request(%Net.Policy{allowed_urls: [url]}, nil, request) do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) -> {:ok, parse(body)}
      {:ok, %Req.Response{status: status}} -> {:error, {:http, status}}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end

  @doc """
  The `derpex_gentility_*` samples of a Prometheus text body, keyed by name
  and label set. Every other line is dropped.
  """
  @spec parse(String.t()) :: %{{String.t(), %{String.t() => String.t()}} => number()}
  def parse(body) do
    for line <- String.split(body, "\n"),
        String.starts_with?(line, "derpex_gentility_"),
        {:ok, key, value} <- [sample(line)],
        into: %{},
        do: {key, value}
  end

  defp sample(line) do
    with [series, value] <- String.split(line, " ", parts: 2),
         {number, _rest} <- Float.parse(String.trim(value)) do
      {:ok, series_key(series), number}
    else
      _other -> :error
    end
  end

  defp series_key(series) do
    case String.split(series, "{", parts: 2) do
      [name, labels] -> {name, labels |> String.trim_trailing("}") |> labels()}
      [name] -> {name, %{}}
    end
  end

  defp labels(text) do
    ~r/(\w+)="([^"]*)"/
    |> Regex.scan(text, capture: :all_but_first)
    |> Map.new(fn [key, value] -> {key, value} end)
  end

  defp reading(series, at, previous) do
    connected = gauge(series, "derpex_gentility_events_connected") == 1
    authorize = authorize(series)

    %{
      at: at,
      connected: connected,
      down_since: down_since(connected, at, previous),
      nearest_lease_expiry_s: gauge(series, "derpex_gentility_nearest_lease_expiry_seconds"),
      cache_entries: gauge(series, "derpex_gentility_cache_entries"),
      authorize: authorize,
      enforce: gauge(series, "derpex_gentility_enforce"),
      close_peer: close_peer(series),
      revocations: gauge(series, "derpex_gentility_events_revocations_total"),
      reconciliations: gauge(series, "derpex_gentility_events_reconciliations_total"),
      cache_load_error: gauge(series, "derpex_gentility_cache_load_error"),
      cache_persist_error: gauge(series, "derpex_gentility_cache_persist_error"),
      deltas: deltas(authorize, previous)
    }
  end

  defp down_since(true, _at, _previous), do: nil

  defp down_since(false, _at, %{connected: false, down_since: since}) when is_integer(since),
    do: since

  defp down_since(false, at, _previous), do: at

  defp gauge(series, name) do
    case Map.get(series, {name, %{}}) do
      nil -> nil
      value -> round(value)
    end
  end

  # `authorize_total` by lane, outcome and reason. A relay before v0.2.0 has
  # no lane; its series count as `known`.
  defp authorize(series) do
    for {{"derpex_gentility_authorize_total", labels}, value} <- series,
        reduce: %{} do
      acc ->
        key = {Map.get(labels, "lane", "known"), labels["outcome"], labels["reason"]}
        Map.update(acc, key, round(value), &(&1 + round(value)))
    end
  end

  # `close_peer_total` by cause and outcome (`closed`, or `would_close` under
  # observe).
  defp close_peer(series) do
    for {{"derpex_gentility_close_peer_total", labels}, value} <- series, into: %{} do
      {{labels["cause"], labels["outcome"]}, round(value)}
    end
  end

  defp deltas(_authorize, nil), do: %{}

  defp deltas(authorize, %{authorize: before}) do
    Map.new(authorize, fn {key, count} -> {key, max(count - Map.get(before, key, 0), 0)} end)
  end

  defp measure(reading, region_id) do
    :telemetry.execute(
      @telemetry,
      %{
        connected: if(reading.connected, do: 1, else: 0),
        nearest_lease_expiry_s: reading.nearest_lease_expiry_s,
        cache_entries: reading.cache_entries
      },
      %{region_id: region_id}
    )

    for {{lane, outcome, reason}, count} <- reading.deltas, count > 0 do
      :telemetry.execute(@telemetry ++ [:authorize], %{count: count}, %{
        lane: lane,
        outcome: outcome,
        reason: reason,
        region_id: region_id
      })
    end
  end

  defp alert(reading, region_id) do
    region = " [region #{region_id}]"
    down(reading, region)
    leases(reading, region)
    shedding(reading, region)
  end

  defp down(%{down_since: since, at: at}, region)
       when is_integer(since) and at - since >= @down_alert_s,
       do:
         Logger.error(
           "DERP relay's revocation stream has been down for #{at - since} s; " <>
             "revocations wait for the next reconcile or for lease expiry" <> region
         )

  defp down(_reading, _region), do: :ok

  defp leases(%{nearest_lease_expiry_s: expiry} = reading, region)
       when is_integer(expiry) and expiry < @lease_low_s do
    if sum(reading.deltas, fn {_lane, outcome, _reason} -> outcome == "cached" end) > 0 do
      Logger.error(
        "DERP relay is serving cached leases and the nearest expires in #{expiry} s; " <>
          "the admission plane is not answering it" <> region
      )
    end
  end

  defp leases(_reading, _region), do: :ok

  defp shedding(%{deltas: deltas, connected: connected}, region) do
    shed = sum(deltas, fn {_lane, _outcome, reason} -> reason == "overloaded" end)
    admitted = sum(deltas, &match?({"unknown", "live", _reason}, &1))
    unusable = sum(deltas, &match?({"unknown", _outcome, "no_cached_lease"}, &1))

    cond do
      shed == 0 ->
        :ok

      # A tie, or shedding with nothing let through, is not shown to be a cold
      # start, and is raised as the error.
      admitted > unusable ->
        Logger.warning(
          "DERP relay cold start: its unknown lane shed #{shed} calls in a minute while " <>
            "admitting #{admitted} nodes the plane knows; it clears as they are admitted" <>
            region
        )

      true ->
        Logger.error(
          "DERP relay's unknown lane shed #{shed} calls in a minute, and #{unusable} got no " <>
            "usable record: a flood of unknown keys, or the plane not answering it " <>
            "(revocation stream #{if connected, do: "up", else: "down"})" <> region
        )
    end
  end

  defp sum(deltas, keep?) do
    for {key, count} <- deltas, keep?.(key), reduce: 0, do: (total -> total + count)
  end

  # Each region's last reading, if the job before this one recorded it
  # recently. A row written before readings were kept by region holds one
  # reading, which is the one relay's there was then.
  defp previous(at, targets) do
    job =
      Repo.one(
        from(job in Oban.Job,
          where:
            job.worker == ^inspect(__MODULE__) and job.state == "completed" and
              job.completed_at >= ^DateTime.from_unix!(at - @stale_s),
          order_by: [desc: job.completed_at],
          limit: 1
        )
      )

    recorded =
      with %Oban.Job{} <- job,
           {:ok, %{} = recorded} <- fetch_recorded(job) do
        recorded
      else
        _none -> %{}
      end

    recorded =
      case {recorded, targets} do
        {%{at: _then}, [%{region_id: only}]} -> %{only => recorded}
        {%{at: _then}, _several} -> %{}
        {by_region, _targets} -> by_region
      end

    Map.filter(recorded, fn {_region_id, reading} ->
      match?(%{at: then} when at - then <= @stale_s, reading)
    end)
  end

  defp with_plug(request) do
    case Application.get_env(:sixnet, __MODULE__, [])[:plug] do
      nil -> request
      plug -> Req.merge(request, plug: plug)
    end
  end

  defp now, do: System.os_time(:second)
end
