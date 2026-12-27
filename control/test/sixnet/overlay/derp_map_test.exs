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
  alias Sixnet.Overlay.DerpRegions

  @region %{
    id: 900,
    code: "gentility",
    name: "Sixnet Overlay",
    host: "derp.example.com",
    derp_port: 443,
    stun_port: 3478,
    preferred: true,
    draining: false
  }

  @rendered %{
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

  # The whole document, key for key, as it was before a map could name more
  # than one region: a deployment with one relay must see no new revision.
  test "one region renders as one region carrying one node, and nothing else" do
    assert DerpMap.build([@region]) == %{"Regions" => %{"900" => @rendered}}
  end

  # The region id appears twice in the document — as the map key and inside the
  # region — and the head reads both. They are one setting here so they cannot
  # come apart.
  test "the region id keys the map, names the node and is repeated in the region" do
    map = DerpMap.build([%{@region | id: 17}])

    assert %{"Regions" => %{"17" => region}} = map
    assert region["RegionID"] == 17
    assert [%{"Name" => "17a", "RegionID" => 17}] = region["Nodes"]
  end

  # Not "no relays": the head reads an empty region set as no instruction and
  # keeps the fallback map mounted beside its config, which is what stops a
  # Sixnet that has not been told about a relay from stranding every node
  # with none.
  test "no region renders no regions" do
    assert DerpMap.build([]) == %{"Regions" => %{}}
  end

  describe "two regions" do
    @second %{
      id: 901,
      code: "new",
      name: "New",
      host: "relay-b.example",
      derp_port: 8443,
      stun_port: 3479,
      preferred: false,
      draining: false
    }

    test "render both, and score the preferred one below the other" do
      assert DerpMap.build([@region, @second]) == %{
               "Regions" => %{
                 "900" => @rendered,
                 "901" => %{
                   "RegionID" => 901,
                   "RegionCode" => "new",
                   "RegionName" => "New",
                   "Nodes" => [
                     %{
                       "Name" => "901a",
                       "RegionID" => 901,
                       "HostName" => "relay-b.example",
                       "DERPPort" => 8443,
                       "STUNPort" => 3479
                     }
                   ]
                 }
               },
               "HomeParams" => %{"RegionScore" => %{"900" => 0.1, "901" => 1}}
             }
    end

    test "score a draining region far above the others" do
      map =
        DerpMap.build([
          %{@region | preferred: false, draining: true},
          %{@second | preferred: true}
        ])

      assert map["HomeParams"] == %{"RegionScore" => %{"900" => 1000, "901" => 0.1}}
    end

    # A node closes its connection to a region whose definition changed in any
    # field, so preferring or draining a region must change only the scores.
    test "leave each region as it renders alone, however it is marked" do
      for {preferred, draining} <- [{true, false}, {false, false}, {false, true}] do
        map =
          DerpMap.build([
            %{@region | preferred: preferred, draining: draining},
            %{@second | preferred: not preferred}
          ])

        assert map["Regions"]["900"] == @rendered
      end
    end

    test "do not depend on the order they are listed in" do
      assert DerpMap.build([@second, @region]) == DerpMap.build([@region, @second])
    end
  end

  # Every key is a string, because the document is compared byte-for-byte
  # against the copy already stored and that one came back out of jsonb.
  test "every key in the document is a string" do
    assert [@region, %{@region | id: 901, host: "relay-b.example", preferred: false}]
           |> DerpMap.build()
           |> string_keyed?()
  end

  # What the deployment actually renders, rather than a list a test made up:
  # `config/test.exs` stands in for `config/runtime.exs`'s env, and
  # `Sixnet.Overlay.RenderWorker` reads exactly this.
  test "the configured settings build a document" do
    assert %{"Regions" => %{"900" => %{"Nodes" => [node]}}} =
             map = DerpMap.build(DerpRegions.advertised())

    assert node["HostName"] == "derp.test"
    assert Map.keys(map) == ["Regions"]
  end

  defp string_keyed?(%{} = map) do
    Enum.all?(map, fn {key, value} -> is_binary(key) and string_keyed?(value) end)
  end

  defp string_keyed?(list) when is_list(list), do: Enum.all?(list, &string_keyed?/1)
  defp string_keyed?(_other), do: true
end
