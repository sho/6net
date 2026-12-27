defmodule Sixnet.Overlay.DerpMap do
  @moduledoc """
  The relay map every World carries — master §2.4's `derp_map`.

  It is configuration rather than a fact, so nothing here reads the database
  and nothing here decides anything: `Sixnet.Overlay.RenderWorker` calls
  `build/1` with the regions `Sixnet.Overlay.DerpRegions` read from the
  settings and hands the result to `Sixnet.Overlay.Render`, which renders it
  verbatim.

  ## Why a builder and not a literal in the config

  The document is consumed by Go. The head unmarshals it straight into a
  `tailcfg.DERPMap` (the fork's `applyWorldDERPMap`), so the key names are
  Tailscale's — `Regions`, `RegionID`, `Nodes`, `HostName`, `DERPPort`,
  `STUNPort` — and a map that merely looks like a relay list decodes into an
  empty one without complaint. Writing that shape once, here, is what keeps a
  deployment from having to know it: `config/runtime.exs` supplies hosts and
  ports and nothing else.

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
  every node with none. The two must therefore name the same regions and the
  same hosts.

  ## Several regions: preference is a score, never a change to a region

  A node picks its home relay itself. It measures each region in the map and
  takes the one with the lowest latency, and keeps the one it has unless
  another is at least 10 ms and a third better (the fork's
  `net/netcheck`, `addReportHistoryAndSetPreferredDERP`). Nothing in a map
  names a node's home. What a map can do is scale those latencies:
  `HomeParams.RegionScore` multiplies a region's latency before the
  comparison. So with more than one region the map carries a score for each:

  - the preferred region, 0.1: it wins unless another is ten times
    nearer;
  - a draining region, 1000: it loses to any other region the node measured;
  - any other, 1.

  That biases the choice and does not make it. A node moves only once it has
  a measurement of the better region. One at home in a draining region that
  has heard from it lately, and has no current measurement of it, keeps it;
  and a node past its first check measures only its three fastest regions and
  its home. So a drain may take several measurements, and what shows it is
  done is each node's reported home, never the map.

  Every region gets a score, 1 included, because a node keeps the last scores
  it was sent for as long as a map carries none.

  The scores are deliberately the only thing that differs. A node closes its
  connection to any region whose definition changed in any field (the fork's
  `magicsock`, `setDERPMap`: "derp-region-redefined"), and a region's `Avoid`
  and `NoMeasureNoHome` are fields of its definition. Marking a region that way
  would cut every node off it at once, which is the disconnection a drain is
  meant to avoid. The scores sit beside the regions, so changing them, or
  adding a region, leaves every existing connection alone. For the same reason
  a region renders the same whichever settings name it, and its host, ports,
  code and name should not change while nodes use it.

  One region carries no scores, and renders as it always has.
  """

  alias Sixnet.Overlay.DerpRegions

  @preferred_score 0.1
  @draining_score 1000
  @plain_score 1

  @doc """
  The relay map for these regions, which are `DerpRegions.advertised/0`'s.
  None renders no regions.
  """
  @spec build([DerpRegions.region()]) :: map()
  def build(regions) when is_list(regions) do
    Map.merge(
      %{"Regions" => Map.new(regions, &{to_string(&1.id), region(&1)})},
      home_params(regions)
    )
  end

  defp region(region) do
    %{
      "RegionID" => region.id,
      "RegionCode" => region.code,
      "RegionName" => region.name,
      "Nodes" => [
        %{
          # Tailscale's own convention for the first node of a region, and the
          # name the head's fallback file uses for the same relay.
          "Name" => "#{region.id}a",
          "RegionID" => region.id,
          "HostName" => region.host,
          "DERPPort" => region.derp_port,
          "STUNPort" => region.stun_port
        }
      ]
    }
  end

  defp home_params([_first, _second | _rest] = regions) do
    %{"HomeParams" => %{"RegionScore" => Map.new(regions, &{to_string(&1.id), score(&1)})}}
  end

  defp home_params(_one_or_none), do: %{}

  defp score(%{preferred: true}), do: @preferred_score
  defp score(%{draining: true}), do: @draining_score
  defp score(_region), do: @plain_score
end
