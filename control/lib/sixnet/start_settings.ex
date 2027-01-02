defmodule Sixnet.StartSettings do
  @moduledoc """
  The checks a start makes of its settings, in one list.

  `Sixnet.Application` runs them before it starts anything.
  `Sixnet.Release.check_settings/0` runs them with nothing started, for a
  deployer to ask beforehand. Each reads settings alone: no database, no
  process, nothing written.

  All but three stop a start. Those three are logged there as errors and
  refused by `refusals/0` alone (`gone_on_with/0`): the platform's name
  (`Sixnet.Overlay.PlatformName`), an `OVERLAY_ENABLED` that is no word for on
  or off, which a start reads as off, and a record of `OVERLAY_PUBLIC_RECORDS`
  that no World can have (`Sixnet.Overlay.Render.public_record_faults/2`).

  Two more settings of this service's own can stop a start, and both are asked
  where they are used: the encryption key by `Sixnet.Vault` and the node
  listener's address by `Sixnet.Overlay.Listener`. `refusals/0` asks them too,
  by the same code.

  `refusals/0` also asks what a library would refuse as it starts: the database
  address and its pool, and the two listeners' ports and limits. There it is
  stricter than a start, which takes an empty `DATABASE_URL`, port 0 and a
  limit of no connections. No deployment is served by any of them.

  What is not here needs more than settings: whether a tenant's kind of service
  bears one of this release's names is asked of the database
  (`Sixnet.Overlay.ServiceKinds.NameCheck`), and whether a port is free of the
  machine. Nor is the encryption key's length.
  """

  require Logger

  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.DerpMetricsWorker
  alias Sixnet.Overlay.DerpRegions
  alias Sixnet.Overlay.Listener
  alias Sixnet.Overlay.PlatformName
  alias Sixnet.Overlay.Render

  @pool_size "POOL_SIZE, or a pool_size in DATABASE_URL,"

  @checks [ComputerRunners, DerpRegions, DerpMetricsWorker]

  @on_or_off ~w(true 1 false 0)

  @doc "What a start asks. Raises on the first setting that stops it."
  @spec load!() :: :ok
  def load! do
    Enum.each(@checks, fn check -> :ok = check.load!() end)
    log_gone_on_with()
  end

  @doc "What is refused here and a start goes on with, each said once."
  @spec gone_on_with() :: [String.t()]
  def gone_on_with do
    Enum.reject([PlatformName.refusal(), node_listener_switch()], &is_nil/1) ++ public_records()
  end

  @doc "Logs each of `gone_on_with/0` as one error. Never raises on it."
  @spec log_gone_on_with() :: :ok
  def log_gone_on_with, do: Enum.each(gone_on_with(), &Logger.error/1)

  @doc "Every setting that is refused, each said once, and `[]` where none is."
  @spec refusals() :: [String.t()]
  def refusals do
    asked = Enum.map(@checks, &Function.capture(&1, :load!, 0))

    own = [
      &encryption_key!/0,
      &database_address!/0,
      &database_pool!/0,
      &main_port!/0
    ]

    stopping = Enum.flat_map(asked ++ own ++ node_listener(), &refusal/1)

    Enum.uniq(stopping ++ gone_on_with())
  end

  defp refusal(check) do
    check.()
    []
  rescue
    error -> [Exception.message(error)]
  end

  # Said without the decoder's words, which quote a character of the key.
  defp encryption_key! do
    {:ok, _config} = Sixnet.Vault.init(Application.get_env(:sixnet, Sixnet.Vault, []))
  rescue
    ArgumentError -> reraise "SIXNET_ENCRYPTION_KEY is not base64", __STACKTRACE__
  end

  # Said without Ecto's words, which quote the address and its password.
  defp database_address! do
    unless database()[:database] do
      raise "DATABASE_URL is not an address such as ecto://USER:PASS@HOST/DATABASE"
    end
  end

  # The address may carry a `pool_size` of its own, which wins. An address that
  # cannot be read has been refused already.
  defp database_pool! do
    if config = database(), do: at_least_one!(@pool_size, config[:pool_size])
  end

  # The settings the repository would start with. Reading them starts nothing.
  defp database do
    Sixnet.Repo.config()
  rescue
    _error -> nil
  end

  defp main_port! do
    port!("PORT", Application.get_env(:sixnet, SixnetWeb.Endpoint)[:http][:port])
  end

  # `nil` where it is unset, or empty.
  defp node_listener_switch do
    as_set = Application.get_env(:sixnet, :overlay, [])[:enabled_as_set]

    unless is_nil(as_set) or as_set in @on_or_off do
      "OVERLAY_ENABLED must be true or 1, false or 0, or unset, not #{inspect(as_set)}. " <>
        "It is read as off"
    end
  end

  # Each record by its name, and each thing that is wrong with it.
  defp public_records do
    settings = Application.fetch_env!(:sixnet, Sixnet.Overlay)
    base = Keyword.fetch!(settings, :overlay_base_domain)

    for {name, _address} = record <- Keyword.get(settings, :public_records, []),
        fault <- Render.public_record_faults(record, base),
        uniq: true do
      "OVERLAY_PUBLIC_RECORDS: the record #{inspect(name)} #{fault}. Each render fails"
    end
  end

  # Nothing where the listener is off: its settings are then not used.
  defp node_listener do
    settings = Application.get_env(:sixnet, :overlay, [])

    if settings[:enabled] do
      [
        fn -> Listener.bind_ip(settings) end,
        fn -> port!("OVERLAY_PORT", settings[:port]) end,
        fn -> at_least_one!("OVERLAY_NUM_ACCEPTORS", settings[:num_acceptors]) end,
        fn -> at_least_one!("OVERLAY_NUM_CONNECTIONS", settings[:num_connections]) end
      ]
    else
      []
    end
  end

  defp port!(_name, port) when port in 1..65_535, do: :ok
  defp port!(name, port), do: raise("#{name} must be from 1 to 65535, not #{inspect(port)}")

  defp at_least_one!(_name, count) when is_integer(count) and count >= 1, do: :ok
  defp at_least_one!(name, count), do: raise("#{name} must be 1 or more, not #{inspect(count)}")
end
