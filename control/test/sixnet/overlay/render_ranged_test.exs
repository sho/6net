defmodule Sixnet.Overlay.RenderRangedTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Render

  # `Render.ranged/1` shows a World of either shape in the second, and says it
  # is the second. That is right while there are two. A third shape needs a
  # decision first: what a tenant is shown of a device another tenant has too
  # (`Sixnet.Overlay.TenantView`), since `ranged/1` would stamp the second
  # version on it as it stands. This fails when a third version appears, by
  # either way the renderer has of naming one, so that the decision is made.
  test "knows the two versions the renderer writes, and no third" do
    functions =
      for {name, 0} <- Render.__info__(:functions),
          name |> Atom.to_string() |> String.ends_with?("version"),
          into: %{},
          do: {name, apply(Render, name, [])}

    assert functions == %{renderer_version: 1, world_v2_version: 2}

    source = File.read!(Render.module_info(:compile)[:source])

    assert Regex.scan(~r/^\s*@(\w*version) (\d+)\s*$/m, source, capture: :all_but_first) ==
             [["renderer_version", "1"], ["world_v2_version", "2"]]

    for version <- Map.values(functions) do
      assert %{"renderer_version" => 2} = Render.ranged(%{"renderer_version" => version})
    end
  end

  test "writes the ports of a rule of the first shape as ranges, neighbours as one" do
    rule = %{"src" => "fd06::1/128", "dst" => "fd06::2/128", "ports" => [22, 8080, 8081, 8082]}
    world = %{"renderer_version" => 1, "filters" => [rule], "addresses" => ["fd06::1"]}

    assert Render.ranged(world) == %{
             "renderer_version" => 2,
             "addresses" => ["fd06::1"],
             "filters" => [
               %{
                 "src" => "fd06::1/128",
                 "dst" => "fd06::2/128",
                 "port_ranges" => [[22, 22], [8080, 8082]]
               }
             ]
           }
  end

  test "leaves a World of the second shape as it is, protocols and the order of ranges too" do
    rules = [
      %{
        "src" => "fd06::1/128",
        "dst" => "fd06::2/128",
        "protos" => [6],
        "port_ranges" => [[22, 22], [9000, 9000], [9002, 9005]]
      },
      %{"src" => "fd06::1/128", "dst" => "fd06::3/128", "port_ranges" => [[443, 443]]}
    ]

    world = %{"renderer_version" => 2, "filters" => rules, "names" => []}
    assert Render.ranged(world) == world
  end

  test "gives a World with no rules its version and nothing else" do
    assert Render.ranged(%{"renderer_version" => 1, "peers" => []}) ==
             %{"renderer_version" => 2, "peers" => []}
  end
end
