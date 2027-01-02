defmodule Sixnet.StartSettings do
  @moduledoc """
  The checks a start makes of its settings, in one list.

  `Sixnet.Application` runs them before it starts anything.
  `Sixnet.Release.check_settings/0` runs them with nothing started, for a
  deployer to ask beforehand. Each reads settings alone: no database, no
  process, nothing written.

  All but one stop a start. The platform's name (`Sixnet.Overlay.PlatformName`)
  is logged there as an error and refused by `refusals/0` alone.

  Two more settings of this service's own can stop a start, and both are asked
  where they are used: the encryption key by `Sixnet.Vault` and the node
  listener's address by `Sixnet.Overlay.Listener`. `refusals/0` asks them too,
  by the same code.

  What is not here needs more than settings: whether a tenant's kind of service
  bears one of this release's names is asked of the database
  (`Sixnet.Overlay.ServiceKinds.NameCheck`), and whether a port is free of the
  machine. Nor is what a library alone refuses as it starts: a database address
  with no host, a port past the last one, a pool of none.
  """

  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.DerpMetricsWorker
  alias Sixnet.Overlay.DerpRegions
  alias Sixnet.Overlay.Listener
  alias Sixnet.Overlay.PlatformName

  @checks [ComputerRunners, DerpRegions, DerpMetricsWorker]

  @doc "What a start asks. Raises on the first setting that stops it."
  @spec load!() :: :ok
  def load! do
    Enum.each(@checks, fn check -> :ok = check.load!() end)
    PlatformName.log_refusal()
  end

  @doc "Every setting that is refused, each said once, and `[]` where none is."
  @spec refusals() :: [String.t()]
  def refusals do
    asked = Enum.map(@checks, &Function.capture(&1, :load!, 0))
    stopping = Enum.flat_map(asked ++ [&encryption_key!/0, &node_listener!/0], &refusal/1)

    Enum.uniq(stopping ++ List.wrap(PlatformName.refusal()))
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

  defp node_listener! do
    settings = Application.get_env(:sixnet, :overlay, [])
    if settings[:enabled], do: Listener.bind_ip(settings)
  end
end
