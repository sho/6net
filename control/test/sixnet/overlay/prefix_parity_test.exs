defmodule Sixnet.Overlay.PrefixParityTest do
  @moduledoc """
  The allocator's skip list against the pinned library's own constants: our
  fork of Tailscale's client library, genscale.

  `Sixnet.Overlay.Prefix` refuses the org indices in four `/64`s because the
  pinned library (`tailscale.com`, replaced by genscale) reserves those for
  itself. That is a fact about a
  library, restated in Elixir — and a restated fact drifts. So it is not
  restated from memory: the client's contract generator reads `net/tsaddr`
  off its pinned module, and `bin/connector-pin` installs the result in
  `priv/connector/pinned/tsaddr_reserved.json`. This test compares the file with the
  constants.

  The file names each reserved range as the `/64` it sits in and that `/64`'s
  number, the fourth hextet. An organization is a `/80`, so each is a block
  of 65,536 org indices, the ones whose high half is that number.

  Three things are tied together here, and the knot is the point:

    * the fixture's indices and `Prefix`'s `@reserved_blocks`;
    * the fixture's `ula_range` and `org_prefix_bits` and the address
      `Prefix.for_index/1` actually renders;
    * the fixture's `genscale_version`, carried from the client's version
      constant (checked against its module pin by the client's own tests).
      `bin/connector-pin --check` holds these bytes to the local pin record;
      this server test never opens the client's sources.

  **When this test fails**, a client upgrade has reserved a subnet the
  allocator would hand out. Add the index to `Prefix`'s `@reserved_blocks`, check no
  organization already holds it, and record the decision — do not edit the
  fixture by hand. The fixture is generated; editing it makes the test agree
  with a lie.
  """

  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Prefix

  @root Path.expand(Path.join(__DIR__, "../../.."))
  @fixture Path.join(@root, "priv/connector/pinned/tsaddr_reserved.json")

  setup_all do
    assert File.exists?(@fixture),
           "#{@fixture} is missing — install a generated client contract with `bin/connector-pin --local`"

    {:ok, fixture: @fixture |> File.read!() |> Jason.decode!()}
  end

  test "the fixture identifies the library release that generated it", %{
    fixture: fixture
  } do
    assert fixture["genscale_version"] =~ ~r/^v\d+\.\d+\.\d+[^\s]*$/
  end

  test "the fixture describes the addressing the allocator implements", %{fixture: fixture} do
    assert fixture["ula_range"] == "fd06:6e7::/48"
    assert fixture["org_prefix_bits"] == Prefix.prefix_bits()

    # One round-trip through the allocator, against those two numbers: the
    # first index it hands out renders inside the fixture's ULA, at the
    # fixture's prefix length, and reads back as the index it went in as.
    {:ok, first} = Prefix.next_index(0)
    %Postgrex.INET{address: address, netmask: netmask} = Prefix.for_index(first)

    assert netmask == fixture["org_prefix_bits"]
    assert within?(address, fixture["ula_range"])
    assert Prefix.index_of(%Postgrex.INET{address: address, netmask: netmask}) == {:ok, first}
  end

  test "allocation never leaves the range the pinned client routes", %{fixture: fixture} do
    [_base, bits] = String.split(fixture["ula_range"], "/")
    routed = Integer.pow(2, fixture["org_prefix_bits"] - String.to_integer(bits)) - 1

    assert Prefix.max_index() <= routed, """
    The allocator hands out organization indices up to #{Prefix.max_index()}, but
    genscale #{fixture["genscale_version"]} routes #{fixture["ula_range"]}, which
    holds #{routed}. A node has no route to the rest, and a prefix is never
    taken back.
    """

    %Postgrex.INET{address: address} = Prefix.for_index(Prefix.max_index())
    assert within?(address, fixture["ula_range"])

    %Postgrex.INET{address: address} = Prefix.for_index(Prefix.max_encodable_index())
    assert within?(address, fixture["ula_range"])
  end

  test "the allocator skips exactly the /64s the library reserves", %{fixture: fixture} do
    for %{"prefix" => prefix} <- fixture["reserved"] do
      assert String.ends_with?(prefix, "/64"),
             "#{prefix} is not a /64: the fixture's reserved ranges are read as whole /64s"
    end

    from_library = fixture["reserved"] |> Enum.map(& &1["index"]) |> Enum.sort()
    from_allocator = Enum.sort(Prefix.reserved_blocks())

    assert from_allocator == from_library, drift(from_allocator, from_library, fixture)
  end

  test "no organization is rendered inside a /64 the library named", %{fixture: fixture} do
    for %{"index" => block, "prefix" => prefix} <- fixture["reserved"],
        low <- [0, 1, 0x53, 0x7FFF, 0xFFFF] do
      index = block * 0x10000 + low

      assert Prefix.reserved?(index)

      assert Prefix.for_index(index) == {:error, :prefix_index_reserved},
             "index #{index} is inside #{prefix}, reserved by the library, but allocatable here"
    end

    # And the /80 either side of each is an organization's, inside no
    # reserved /64.
    for %{"index" => block} <- fixture["reserved"],
        index <- [block * 0x10000 - 1, (block + 1) * 0x10000],
        index > 0 and not Prefix.reserved?(index) do
      %Postgrex.INET{address: address} = Prefix.for_index(index)

      for %{"prefix" => prefix} <- fixture["reserved"] do
        refute within?(address, prefix), "index #{index} renders inside reserved #{prefix}"
      end
    end
  end

  test "the walk steps over each reserved /64 whole", %{fixture: fixture} do
    blocks = Enum.map(fixture["reserved"], & &1["index"])

    for block <- blocks, block > 0, (block - 1) not in blocks, (block + 1) not in blocks do
      assert Prefix.next_index(block * 0x10000 - 1, Prefix.max_encodable_index()) ==
               {:ok, (block + 1) * 0x10000},
             "the walk stops inside reserved /64 #{block} instead of stepping past it"
    end

    assert 0 in blocks, "the first /64 holds the service address and must stay reserved"
    assert Prefix.next_index(0) == {:ok, 0x10000}
  end

  defp within?(address, range) do
    [base, bits] = String.split(range, "/")
    {:ok, base} = :inet.parse_address(String.to_charlist(base))

    bits = String.to_integer(bits)
    <<want::bitstring-size(^bits), _::bitstring>> = packed(base)
    <<got::bitstring-size(^bits), _::bitstring>> = packed(address)

    got == want
  end

  defp packed(address), do: for(hextet <- Tuple.to_list(address), into: <<>>, do: <<hextet::16>>)

  defp drift(from_allocator, from_library, fixture) do
    """
    Sixnet.Overlay.Prefix skips #{inspect(from_allocator)}
    but genscale #{fixture["genscale_version"]} reserves #{inspect(from_library)}.

    #{unreserved(from_library -- from_allocator)}#{overreserved(from_allocator -- from_library)}
    The library reserves, per priv/connector/pinned/tsaddr_reserved.json:

    #{Enum.map_join(fixture["reserved"], "\n", fn r -> "  #{r["index"]}  #{r["prefix"]}  (#{r["source"]})" end)}

    Generate and pin the client contract with `bin/connector-pin --local`, then update
    `@reserved_blocks` in lib/sixnet/overlay/prefix.ex to match. Never edit the fixture by hand,
    and check no organization already holds a newly reserved prefix.
    """
  end

  defp unreserved([]), do: ""

  defp unreserved(indices) do
    "The library reserves #{inspect(indices)}, which the allocator would hand out.\n"
  end

  defp overreserved([]), do: ""

  defp overreserved(indices) do
    "The allocator skips #{inspect(indices)}, which the library does not reserve.\n"
  end
end
