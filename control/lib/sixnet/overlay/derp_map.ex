defmodule Sixnet.Overlay.DerpMap do
  @moduledoc """
  The relay map every World carries — master §2.4's `derp_map`.

  It is configuration rather than a fact, so nothing here reads the database
  and nothing here decides anything: `Sixnet.Overlay.RenderWorker` calls
  `build/1` with the `:derp` settings and hands the result to
  `Sixnet.Overlay.Render`, which renders it verbatim.

  ## Why a builder and not a literal in the config

  The document is consumed by Go. The head unmarshals it straight into a
  `tailcfg.DERPMap` (the fork's `applyWorldDERPMap`), so the key names are
  Tailscale's — `Regions`, `RegionID`, `Nodes`, `HostName`, `DERPPort`,
  `STUNPort` — and a map that merely looks like a relay list decodes into an
  empty one without complaint. Writing that shape once, here, is what keeps a
  deployment from having to know it: `config/runtime.exs` supplies a host and
  three ports and nothing else.

  Keys are strings because the document is compared byte-for-byte against the
  copy already stored, which came back out of jsonb with string keys; an
  atom-keyed map would differ from itself on every render and write a revision
  for a change nobody made.

  ## No host is not an error

  An installation with no relay configured renders `%{"Regions" => %{}}`, and
  that is honest: nodes connect directly or not at all. The head reads an empty
  region set as *no instruction* rather than *no relays* and goes on serving
  the map it has of its own — which is the fallback file mounted beside its
  config — so a Sixnet that has not been told about a relay cannot strand
  every node with none. The two must therefore name the same region and the
  same host; see `config/overlay/head-derp.production.yaml`.
  """

  @doc """
  The relay map for these settings.

  `settings` is `Sixnet.Overlay`'s `:derp` keyword list: `:host`,
  `:derp_port`, `:stun_port`, `:region_id`, `:region_code` and `:region_name`.
  A `nil` host renders no regions.
  """
  @spec build(keyword()) :: map()
  def build(settings) do
    case Keyword.fetch!(settings, :host) do
      nil -> %{"Regions" => %{}}
      host -> %{"Regions" => %{to_string(region_id(settings)) => region(host, settings)}}
    end
  end

  defp region(host, settings) do
    id = region_id(settings)

    %{
      "RegionID" => id,
      "RegionCode" => Keyword.fetch!(settings, :region_code),
      "RegionName" => Keyword.fetch!(settings, :region_name),
      "Nodes" => [
        %{
          # Tailscale's own convention for the first node of a region, and the
          # name the head's fallback file uses for the same relay.
          "Name" => "#{id}a",
          "RegionID" => id,
          "HostName" => host,
          "DERPPort" => Keyword.fetch!(settings, :derp_port),
          "STUNPort" => Keyword.fetch!(settings, :stun_port)
        }
      ]
    }
  end

  defp region_id(settings), do: Keyword.fetch!(settings, :region_id)
end
