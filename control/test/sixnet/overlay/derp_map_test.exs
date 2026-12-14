defmodule Sixnet.Overlay.DerpMapTest do
  @moduledoc """
  The relay map is consumed by Go, so its shape is the whole of its contract.

  The head unmarshals `derp_map` straight into a `tailcfg.DERPMap`; a document
  that merely looks like a relay list decodes into an empty one and says
  nothing, and every node then has no relay at all. These assertions are the
  field names that decode.
  """
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.DerpMap

  @settings [
    host: "derp.example.com",
    derp_port: 443,
    stun_port: 3478,
    region_id: 900,
    region_code: "gentility",
    region_name: "Sixnet Overlay"
  ]

  test "a configured relay renders as one region carrying one node" do
    assert DerpMap.build(@settings) == %{
             "Regions" => %{
               "900" => %{
                 "RegionID" => 900,
                 "RegionCode" => "gentility",
                 "RegionName" => "Sixnet Overlay",
                 "Nodes" => [
                   %{
                     "Name" => "900a",
                     "RegionID" => 900,
                     "HostName" => "derp.example.com",
                     "DERPPort" => 443,
                     "STUNPort" => 3478
                   }
                 ]
               }
             }
           }
  end

  # The region id appears twice in the document — as the map key and inside the
  # region — and the head reads both. They are one setting here so they cannot
  # come apart.
  test "the region id keys the map, names the node and is repeated in the region" do
    map = DerpMap.build(Keyword.put(@settings, :region_id, 17))

    assert %{"Regions" => %{"17" => region}} = map
    assert region["RegionID"] == 17
    assert [%{"Name" => "17a", "RegionID" => 17}] = region["Nodes"]
  end

  # Not "no relays": the head reads an empty region set as no instruction and
  # keeps the fallback map mounted beside its config, which is what stops a
  # Sixnet that has not been told about a relay from stranding every node
  # with none.
  test "no configured host renders no regions" do
    assert DerpMap.build(Keyword.put(@settings, :host, nil)) == %{"Regions" => %{}}
  end

  # Every key is a string, because the document is compared byte-for-byte
  # against the copy already stored and that one came back out of jsonb.
  test "every key in the document is a string" do
    assert @settings |> DerpMap.build() |> string_keyed?()
  end

  # What the deployment actually renders, rather than a keyword list a test
  # made up: `config/test.exs` stands in for `config/runtime.exs`'s env, and
  # `Sixnet.Overlay.RenderWorker` reads exactly this.
  test "the configured settings build a document" do
    settings = Keyword.fetch!(Application.fetch_env!(:sixnet, Sixnet.Overlay), :derp)

    assert %{"Regions" => %{"900" => %{"Nodes" => [node]}}} = DerpMap.build(settings)
    assert node["HostName"] == "derp.test"
  end

  defp string_keyed?(%{} = map) do
    Enum.all?(map, fn {key, value} -> is_binary(key) and string_keyed?(value) end)
  end

  defp string_keyed?(list) when is_list(list), do: Enum.all?(list, &string_keyed?/1)
  defp string_keyed?(_other), do: true
end
