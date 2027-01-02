defmodule Sixnet.Overlay.PlatformName do
  @moduledoc """
  The platform's name is not in the networks' name space.

  Every World has a record of `OVERLAY_PLATFORM_HOSTNAME` with the gateway's
  address, beside the records of names under `OVERLAY_BASE_DOMAIN`, which are
  machines' and the public ones. A node tells the two kinds apart by that
  domain alone. So the platform's name is neither the base domain nor a name
  under it.

  `Sixnet.Release.check_settings/0` refuses settings that say otherwise. A
  service given them starts, and migrates: it logs one error at each, and
  `GET /healthz` answers `"settings": "refused"` for as long as it runs.
  """

  require Logger

  @doc """
  Whether `name` is `base` or a name under it.

  By whole labels, whatever their case, and with or without the final dot of
  either: `gw.example.test` is under `example.test`, and `team-example.test`
  is not. Every name is under the root, which is `"."`.
  """
  @spec under?(String.t(), String.t()) :: boolean()
  def under?(name, base) when is_binary(name) and is_binary(base),
    do: List.starts_with?(labels(name), labels(base))

  # From the last label to the first.
  defp labels(name) do
    case name |> String.downcase(:ascii) |> String.replace_suffix(".", "") do
      "" -> []
      name -> name |> String.split(".") |> Enum.reverse()
    end
  end

  @doc "What is wrong with the two settings, naming both, or `nil`."
  @spec refusal() :: String.t() | nil
  def refusal do
    settings = Application.fetch_env!(:sixnet, Sixnet.Overlay)
    name = Keyword.fetch!(settings, :platform_hostname)
    base = Keyword.fetch!(settings, :overlay_base_domain)

    if under?(name, base) do
      "OVERLAY_PLATFORM_HOSTNAME (#{inspect(name)}) must not be OVERLAY_BASE_DOMAIN " <>
        "(#{inspect(base)}) or a name under it"
    end
  end

  @doc "Logs `refusal/0` as one error where there is one. Never raises on it."
  @spec log_refusal() :: :ok
  def log_refusal do
    if refusal = refusal(), do: Logger.error(refusal)
    :ok
  end
end
