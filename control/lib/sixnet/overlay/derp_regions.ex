defmodule Sixnet.Overlay.DerpRegions do
  @moduledoc """
  The relay regions this deployment knows, from runtime configuration: which
  ones nodes are told about, and which region each relay instance serves.

  The two are separate on purpose. The map says where nodes should go. A
  relay's credential says what that relay may be answered for. A relay can
  hold a credential and be in no map, which is how one is rehearsed before
  nodes are sent to it and how one is still served after nodes are sent away.

  ## The regions nodes are told about

  One region, from the six `OVERLAY_DERP_*` settings (the `:derp` keyword
  list), is the case every deployment started with and needs no change. It is
  preferred, since there is no other.

  Several, from `OVERLAY_DERP_REGIONS`, a JSON list that replaces those six:

      [{"id": 900, "code": "old", "name": "Old", "host": "relay-a.example",
        "draining": true},
       {"id": 901, "code": "new", "name": "New", "host": "relay-b.example",
        "preferred": true}]

  `id`, `code`, `name` and `host` are required. `derp_port` is 443 and
  `stun_port` 3478 unless given. Exactly one region is `preferred`. Any other
  may be `draining`. The order of the list means nothing: the map is keyed by
  id.

  ## Which region a relay serves

  `OVERLAY_DERP_SECRET` names each relay instance and its bearer. Each
  instance serves one region:

  - With `OVERLAY_DERP_RELAY_REGIONS` (`instance=region;instance=region`), the
    one named there. Every instance with a secret must be named, and no other.
    The region need not be in the map.
  - Without it, the region of the six settings (`OVERLAY_DERP_REGION_ID`, 900
    unless set). That is the one-relay case.

  ## What loading refuses

  `load!/0` runs at boot (`Sixnet.Application`), so a deployment with a bad
  configuration does not start:

  - two regions with one id, or with one host;
  - no preferred region, or more than one, or one that is also draining;
  - an entry that is not an object, a key it does not know, an id outside
    1 to 4,294,967,295 (a lease carries it in 32 bits), a port outside
    1 to 65,535, or an empty code, name or host;
  - `OVERLAY_DERP_REGIONS` with relay secrets and no
    `OVERLAY_DERP_RELAY_REGIONS`, since no setting then says what each relay
    serves;
  - `OVERLAY_DERP_RELAY_REGIONS` that names an instance with no secret, misses
    one that has, names one twice, or is not `instance=region` pairs.

  Every reader parses afresh: the lists are a few entries and change only with
  a deploy.
  """

  @max_region_id 0xFFFF_FFFF
  @keys ~w(id code name host derp_port stun_port preferred draining)

  @type region :: %{
          id: pos_integer(),
          code: String.t(),
          name: String.t(),
          host: String.t(),
          derp_port: pos_integer(),
          stun_port: pos_integer(),
          preferred: boolean(),
          draining: boolean()
        }

  @doc """
  The regions nodes are told about, lowest id first. Raises on a list loading
  refuses. None when no relay is configured.
  """
  @spec advertised() :: [region()]
  def advertised do
    case setting(:derp_regions) do
      nil -> legacy()
      json when is_binary(json) -> json |> parse_regions() |> check_regions!()
    end
  end

  @doc "The region the relay instance `instance` serves, or `:error` if it has none."
  @spec relay_region(String.t() | nil) :: {:ok, pos_integer()} | :error
  def relay_region(instance) when is_binary(instance), do: Map.fetch(relay_regions(), instance)
  def relay_region(_instance), do: :error

  @doc "Every relay instance with a secret, and the region it serves."
  @spec relay_regions() :: %{String.t() => pos_integer()}
  def relay_regions do
    instances = Map.keys(setting(:derp_secrets) || %{})

    case setting(:derp_relay_regions) do
      nil -> unnamed_relays(instances)
      text when is_binary(text) -> text |> parse_relays() |> check_relays!(instances)
    end
  end

  @doc "Checks the configuration at boot. Raises on one loading refuses."
  @spec load!() :: :ok
  def load! do
    _regions = advertised()
    _relays = relay_regions()
    :ok
  end

  # ── The map's regions ─────────────────────────────────────────────────────

  defp legacy do
    settings = setting(:derp) || []

    case settings[:host] do
      nil ->
        []

      host ->
        [
          %{
            id: Keyword.fetch!(settings, :region_id),
            code: Keyword.fetch!(settings, :region_code),
            name: Keyword.fetch!(settings, :region_name),
            host: host,
            derp_port: Keyword.fetch!(settings, :derp_port),
            stun_port: Keyword.fetch!(settings, :stun_port),
            preferred: true,
            draining: false
          }
        ]
    end
  end

  defp parse_regions(json) do
    case Jason.decode(json) do
      {:ok, list} when is_list(list) -> Enum.map(list, &region!/1)
      _other -> refuse!("OVERLAY_DERP_REGIONS must be a JSON list of regions")
    end
  end

  defp region!(%{} = entry) do
    case Map.keys(entry) -- @keys do
      [] ->
        :ok

      unknown ->
        refuse!("a relay region has keys this does not know: #{Enum.join(unknown, ", ")}")
    end

    id = entry["id"]

    unless is_integer(id) and id in 1..@max_region_id,
      do: refuse!("a relay region's id must be a whole number from 1 to #{@max_region_id}")

    %{
      id: id,
      code: text!(entry, "code", id),
      name: text!(entry, "name", id),
      host: text!(entry, "host", id),
      derp_port: port!(entry, "derp_port", 443, id),
      stun_port: port!(entry, "stun_port", 3478, id),
      preferred: flag!(entry, "preferred", id),
      draining: flag!(entry, "draining", id)
    }
  end

  defp region!(_other), do: refuse!("each relay region must be a JSON object")

  defp text!(entry, key, id) do
    case entry[key] do
      value when is_binary(value) and value != "" ->
        if String.trim(value) == value and not String.contains?(value, " "),
          do: value,
          else: refuse!("relay region #{id}'s #{key} must have no spaces around or in it")

      _other ->
        refuse!("relay region #{id} needs a #{key}")
    end
  end

  defp port!(entry, key, default, id) do
    case Map.get(entry, key, default) do
      port when is_integer(port) and port in 1..65_535 -> port
      _other -> refuse!("relay region #{id}'s #{key} must be a port from 1 to 65535")
    end
  end

  defp flag!(entry, key, id) do
    case Map.get(entry, key, false) do
      flag when is_boolean(flag) -> flag
      _other -> refuse!("relay region #{id}'s #{key} must be true or false")
    end
  end

  defp check_regions!(regions) do
    unique!(regions, & &1.id, "two relay regions have the id")
    unique!(regions, &String.downcase(&1.host), "two relay regions have the host")

    case Enum.filter(regions, & &1.preferred) do
      [%{draining: true, id: id}] ->
        refuse!("relay region #{id} is both preferred and draining")

      [_one] ->
        Enum.sort_by(regions, & &1.id)

      [] ->
        refuse!("no relay region is preferred: mark exactly one with \"preferred\": true")

      several ->
        refuse!(
          "relay regions #{Enum.map_join(several, ", ", & &1.id)} are all preferred: " <>
            "mark exactly one"
        )
    end
  end

  defp unique!(regions, by, what) do
    case regions |> Enum.frequencies_by(by) |> Enum.find(fn {_value, count} -> count > 1 end) do
      nil -> :ok
      {value, _count} -> refuse!("#{what} #{value}")
    end
  end

  # ── The relays ────────────────────────────────────────────────────────────

  defp unnamed_relays([]), do: %{}

  defp unnamed_relays(instances) do
    if setting(:derp_regions),
      do:
        refuse!(
          "OVERLAY_DERP_REGIONS is set, so OVERLAY_DERP_RELAY_REGIONS must say which " <>
            "region each relay in OVERLAY_DERP_SECRET serves"
        )

    region = Keyword.fetch!(setting(:derp) || [], :region_id)
    Map.new(instances, &{&1, region})
  end

  defp parse_relays(text) do
    for pair <- String.split(text, ";", trim: true) do
      with [instance, region] when instance != "" <- String.split(pair, "=", parts: 2),
           {id, ""} when id in 1..@max_region_id <- Integer.parse(region) do
        {instance, id}
      else
        _malformed ->
          refuse!(
            "OVERLAY_DERP_RELAY_REGIONS must be <instance id>=<region id> pairs separated by ';'"
          )
      end
    end
  end

  defp check_relays!(pairs, instances) do
    named = Enum.map(pairs, &elem(&1, 0))

    case {named -- Enum.uniq(named), named -- instances, instances -- named} do
      {[], [], []} ->
        Map.new(pairs)

      {[twice | _rest], _unknown, _missing} ->
        refuse!("OVERLAY_DERP_RELAY_REGIONS names relay instance #{twice} twice")

      {[], [unknown | _rest], _missing} ->
        refuse!(
          "OVERLAY_DERP_RELAY_REGIONS names relay instance #{unknown}, which has no secret " <>
            "in OVERLAY_DERP_SECRET"
        )

      {[], [], [missing | _rest]} ->
        refuse!(
          "relay instance #{missing} has a secret in OVERLAY_DERP_SECRET and no region in " <>
            "OVERLAY_DERP_RELAY_REGIONS"
        )
    end
  end

  defp setting(key), do: Application.get_env(:sixnet, Sixnet.Overlay, [])[key]

  @spec refuse!(String.t()) :: no_return()
  defp refuse!(message), do: raise(ArgumentError, message)
end
