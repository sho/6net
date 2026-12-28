defmodule Sixnet.Overlay.RenderWithinTest do
  @moduledoc """
  `Sixnet.Overlay.Render.within/3` by itself: a held World cut down to what a
  render of the node now would write, where the two are of different shapes
  and where a rule names protocols.
  """

  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Render

  @a "fd00:0:0:1::a"
  @b "fd00:0:0:1::b"
  @gateway "fd00:0:0:1::2"

  defp rule(from, to, ports),
    do: Map.merge(%{"src" => from <> "/128", "dst" => to <> "/128"}, ports)

  defp world(rules, more \\ %{}),
    do:
      Map.merge(
        %{"addresses" => [@a], "names" => [%{"label" => "a"}], "dns" => [], "filters" => rules},
        more
      )

  defp cut(held, now, spared \\ []), do: Render.within(world(held), world(now), spared)["filters"]

  test "a rule keeps the ports the render has a rule for between the same two ends" do
    held = [rule(@b, @a, %{"ports" => [22, 80, 443]})]

    assert cut(held, [rule(@b, @a, %{"ports" => [22, 443]})]) == [
             rule(@b, @a, %{"ports" => [22, 443]})
           ]

    assert cut(held, [rule(@a, @b, %{"ports" => [22, 80, 443]})]) == []
    assert cut(held, []) == []
    assert cut(held, held ++ [rule(@a, @b, %{"ports" => [1]})]) == held
  end

  test "a rule is left in the shape it was held in, whichever shape the render is of" do
    listed = [rule(@b, @a, %{"ports" => [22, 80]})]
    ranged = [rule(@b, @a, %{"port_ranges" => [[22, 22], [80, 80]]})]

    assert cut(listed, [rule(@b, @a, %{"port_ranges" => [[20, 30]]})]) == [
             rule(@b, @a, %{"ports" => [22]})
           ]

    assert cut(ranged, [rule(@b, @a, %{"ports" => [80]})]) == [
             rule(@b, @a, %{"port_ranges" => [[80, 80]]})
           ]

    assert cut(listed, ranged) == listed
    assert cut(ranged, listed) == ranged
  end

  test "a range is cut to the part of it the render lets through" do
    held = [rule(@b, @a, %{"port_ranges" => [[9000, 9100], [22, 22]]})]

    now = [
      rule(@b, @a, %{"port_ranges" => [[9050, 9200]]}),
      rule(@b, @a, %{"port_ranges" => [[8000, 9010]]})
    ]

    assert cut(held, now) == [rule(@b, @a, %{"port_ranges" => [[9000, 9010], [9050, 9100]]})]
  end

  test "a rule for every protocol keeps nothing the render lets through for one protocol only" do
    held = [rule(@b, @a, %{"port_ranges" => [[22, 22]]})]
    now = [rule(@b, @a, %{"port_ranges" => [[22, 22]], "protos" => ["tcp"]})]

    assert cut(held, now) == []
  end

  test "a rule for some protocols keeps what the render lets every one of them through on" do
    held = [rule(@b, @a, %{"port_ranges" => [[1, 100]], "protos" => ["tcp", "udp"]})]

    now = [
      rule(@b, @a, %{"port_ranges" => [[1, 10]], "protos" => ["tcp"]}),
      rule(@b, @a, %{"port_ranges" => [[5, 20]], "protos" => ["udp"]}),
      rule(@b, @a, %{"port_ranges" => [[50, 60]]})
    ]

    assert cut(held, now) == [
             rule(@b, @a, %{"port_ranges" => [[5, 10], [50, 60]], "protos" => ["tcp", "udp"]})
           ]

    assert cut(held, Enum.take(now, 1)) == []
  end

  test "a rule in neither shape stays only where the render has the same one" do
    odd = Map.put(rule(@b, @a, %{}), "what", "ever")

    assert cut([odd], [odd]) == [odd]
    assert cut([odd], [rule(@b, @a, %{"ports" => [1]})]) == []
  end

  test "a rule to a spared address stays, and one from it does not" do
    to = rule(@a, @gateway, %{"ports" => [443]})
    from = rule(@gateway, @a, %{"ports" => [3000]})

    assert cut([to, from], [], [@gateway]) == [to]
    assert cut([to, from], [from], [@gateway]) == [to, from]
    assert cut([to, from], []) == []
  end

  test "an address goes with its name, and a record stays where the render has it or it is spared" do
    platform = %{"name" => "sixnet.internal", "addr" => @gateway}
    public = %{"name" => "example.com", "addr" => "2001:db8::1"}
    alias_of = %{"name" => "db.partner", "addr" => @b}

    held =
      world([], %{
        "addresses" => [@a, @b],
        "names" => [%{"label" => "a"}, %{"label" => "b"}],
        "dns" => [platform, public, alias_of],
        "derp_map" => %{"held" => true},
        "revision" => 7
      })

    now =
      world([], %{
        "addresses" => [@b],
        "dns" => [public],
        "derp_map" => %{"held" => false},
        "revision" => 1
      })

    assert Render.within(held, now, [@gateway]) ==
             Map.merge(held, %{
               "addresses" => [@b],
               "names" => [%{"label" => "b"}],
               "dns" => [platform, public]
             })

    assert Render.within(held, now)["dns"] == [public]
    assert Render.within(Map.put(held, "names", [%{"label" => "a"}]), now)["names"] == []
  end

  test "nothing the held World lacks is added" do
    now =
      world([rule(@b, @a, %{"ports" => [22]})], %{
        "addresses" => [@a, @b],
        "dns" => [%{"name" => "x", "addr" => @b}]
      })

    held = world([])

    assert Render.within(held, now) == held
  end
end
