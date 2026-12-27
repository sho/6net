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

  Two settings, and never both:

  - `OVERLAY_DERP_OPERATIONS_TOKEN` is one token, taken as written, for the
    one advertised region. With more than one region it is refused: moving
    the preferred mark would otherwise send one relay's token to another.
  - `OVERLAY_DERP_OPERATIONS_TOKENS` is `region=token;region=token`. Each
    part is a region id, 1 to 65,535 with no leading zero, `=`, and a token
    of visible ASCII (so no space and no `;`). Each region is advertised and
    named once. There is no empty part and no trailing `;`.

  `load!/0` runs at boot and refuses anything else: nothing is guessed, and a
  text that is not the keyed form is never read as one token. Its messages say
  nothing of either setting's contents.

  A token is sent as a header, so it is visible ASCII. A single token that is
  not is never sent, and each run says so without saying the token. The
  service still starts: the build before this one started with such a token.

  Every region with a token is read, preferred or not, so a relay nodes are
  being moved away from stays watched. A region with no token is not read. A
  token goes to its own region's host and port and nowhere else: the URL is
  built from the host and the port and read back before it is used, the
  request may go to that one URL (`Sixnet.Net.Policy`), and a redirect is not
  followed.

  A relay that cannot be read is logged with its region and one of a few
  fixed reasons. Nothing the HTTP client says is logged: it may quote the
  request, token and all.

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

  @typedoc """
  One relay to read: its region, its `/metrics` and its own token. No `url`
  when one could not be formed that names the region's host and port alone.
  """
  @type target :: %{region_id: pos_integer(), url: String.t() | nil, token: String.t()}

  @doc """
  The relays to read, lowest region first. Raises on a setting `load!/0`
  refuses. See the moduledoc.
  """
  @spec targets() :: [target()]
  def targets do
    regions = DerpRegions.advertised()

    for {region_id, token} <- Enum.sort(tokens(regions)) do
      region = Enum.find(regions, &(&1.id == region_id))

      url =
        case destination(region.host, region.derp_port) do
          {:ok, url} -> url
          :error -> nil
        end

      %{region_id: region_id, url: url, token: token}
    end
  end

  @doc "Checks the tokens at boot. Raises on a setting the moduledoc refuses."
  @spec load!() :: :ok
  def load! do
    _targets = targets()
    :ok
  end

  defp tokens(regions) do
    settings = Application.get_env(:sixnet, __MODULE__, [])

    case {set(settings[:token]), set(settings[:tokens])} do
      {nil, nil} ->
        %{}

      {token, nil} ->
        bare(token, regions)

      {nil, tokens} ->
        keyed(tokens, regions)

      {_token, _tokens} ->
        refuse!(
          "OVERLAY_DERP_OPERATIONS_TOKEN and OVERLAY_DERP_OPERATIONS_TOKENS are both set: " <>
            "set one"
        )
    end
  end

  defp set(value) when is_binary(value) and value != "", do: value
  defp set(_unset), do: nil

  defp bare(_token, []), do: %{}

  defp bare(token, [region]) do
    if token =~ ~r/\A[\x21-\x7E]+\z/ do
      %{region.id => token}
    else
      Logger.error(
        "OVERLAY_DERP_OPERATIONS_TOKEN is not visible ASCII, so it cannot be sent as a " <>
          "header: the relay's metrics are not read"
      )

      %{}
    end
  end

  defp bare(_token, _several) do
    refuse!(
      "OVERLAY_DERP_OPERATIONS_TOKEN is one relay's token, and more than one relay region " <>
        "is advertised: unset it, and set OVERLAY_DERP_OPERATIONS_TOKENS to " <>
        "<region id>=<token> pairs separated by ';'"
    )
  end

  # Every part is `<region id>=<token>`, or the whole is refused: nothing
  # that fails this is read any other way.
  @pair ~r/\A([1-9][0-9]{0,4})=([\x21-\x7E]+)\z/

  defp keyed(tokens, regions) do
    pairs =
      for part <- String.split(tokens, ";") do
        case Regex.run(@pair, part, capture: :all_but_first) do
          [region, token] -> {String.to_integer(region), token}
          nil -> malformed!()
        end
      end

    ids = Enum.map(pairs, &elem(&1, 0))

    cond do
      Enum.any?(ids, &(&1 > 0xFFFF)) ->
        malformed!()

      ids != Enum.uniq(ids) ->
        refuse!("OVERLAY_DERP_OPERATIONS_TOKENS names a region more than once")

      ids -- Enum.map(regions, & &1.id) != [] ->
        refuse!("OVERLAY_DERP_OPERATIONS_TOKENS names a region that is not advertised")

      true ->
        Map.new(pairs)
    end
  end

  defp malformed! do
    refuse!(
      "OVERLAY_DERP_OPERATIONS_TOKENS must be <region id>=<token> pairs separated by ';': " <>
        "each region id from 1 to 65535 with no leading zero, each token visible ASCII, " <>
        "and no empty part"
    )
  end

  # Nothing of either setting is repeated: a mistyped one may be all token.
  @spec refuse!(String.t()) :: no_return()
  defp refuse!(why), do: raise(ArgumentError, why)

  @doc """
  The URL of a relay's metrics, on the listener nodes use: `host`, as a
  region gives it, and its `derp_port`.

  `:error` unless the host is one `DerpRegions` takes and the URL, read back,
  names exactly that host, that port and `/metrics`, with no user, query or
  fragment. `DerpRegions` refuses any other host at boot; this asks again of
  the URL a token is about to be sent to.
  """
  @spec destination(String.t(), integer()) :: {:ok, String.t()} | :error
  def destination(host, port) when is_binary(host) and is_integer(port) do
    if DerpRegions.host?(host), do: read_back(DerpRegions.unbracketed(host), port), else: :error
  end

  defp read_back(host, port) do
    # 0 is how the six settings say "the default".
    port = if port == 0, do: 443, else: port
    url = URI.to_string(%URI{scheme: "https", host: host, port: port, path: "/metrics"})

    case URI.new(url) do
      {:ok,
       %URI{
         scheme: "https",
         userinfo: nil,
         host: ^host,
         port: ^port,
         path: "/metrics",
         query: nil,
         fragment: nil
       }}
      when port in 1..65_535 ->
        {:ok, url}

      _other ->
        :error
    end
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

  defp watch(%{region_id: region_id, url: nil}, _at, _previous) do
    could_not_be_read("no URL names its host and port alone", region_id)
  end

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
        could_not_be_read(reason, region_id)
    end
  end

  defp could_not_be_read(reason, region_id) do
    Logger.warning("DERP relay metrics could not be read: #{reason} [region #{region_id}]")
    :none
  end

  # `redirect: false` is `Sixnet.Net`'s rule too. It is said here as well
  # because this request carries one relay's token: an answer that points
  # somewhere else is an error, never somewhere to send it.
  #
  # An error is one of the fixed texts of `reason/1`. Whatever the client
  # returned, raised or exited with is dropped: it may quote the bearer, and
  # a job that crashed would have it logged.
  defp scrape(url, token) do
    request =
      [url: url, auth: {:bearer, token}, receive_timeout: 10_000, retry: false, redirect: false]
      |> Req.new()
      |> with_options()

    case Net.request(%Net.Policy{allowed_urls: [url]}, nil, request) do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) -> {:ok, parse(body)}
      {:ok, %Req.Response{status: 200}} -> {:error, "invalid response"}
      {:ok, %Req.Response{status: status}} when is_integer(status) -> {:error, "http #{status}"}
      {:error, error} -> {:error, reason(error)}
    end
  rescue
    _raised -> {:error, "other"}
  catch
    _kind, _thrown -> {:error, "other"}
  end

  defp reason(%Req.TransportError{reason: reason}) when reason in [:timeout, :etimedout],
    do: "timeout"

  defp reason(%Req.TransportError{reason: :econnrefused}), do: "refused"
  defp reason(%Req.TransportError{reason: {:tls_alert, _alert}}), do: "tls"

  # A request the client would not send is not an answer.
  defp reason(%Req.HTTPError{reason: {name, _header, _value}})
       when name in [:invalid_header_name, :invalid_header_value],
       do: "other"

  defp reason(%Req.HTTPError{}), do: "invalid response"
  defp reason(%Req.DecompressError{}), do: "invalid response"
  defp reason(_other), do: "other"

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

  # What a test puts in the way of the network: a `:plug` that answers, or
  # `:req` options (an adapter, or the certificates of a loopback listener).
  defp with_options(request) do
    settings = Application.get_env(:sixnet, __MODULE__, [])

    request
    |> Req.merge(Keyword.get(settings, :req, []))
    |> Req.merge(if plug = settings[:plug], do: [plug: plug], else: [])
  end

  defp now, do: System.os_time(:second)
end
