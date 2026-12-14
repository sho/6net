defmodule Sixnet.Overlay.PrefixParityTest do
  @moduledoc """
  The allocator's skip list against the pinned library's own constants: our
  fork of Tailscale's client library, genscale.

  `Sixnet.Overlay.Prefix` refuses four org indices because the pinned
  library (`tailscale.com`, replaced by genscale) reserves those `/64`s for
  itself. That is a fact about a
  library, restated in Elixir — and a restated fact drifts. So it is not
  restated from memory: the client's contract generator reads `net/tsaddr`
  off its pinned module, and `bin/connector-pin` installs the result in
  `priv/connector/pinned/tsaddr_reserved.json`. This test compares the file with the
  constants.

  Three things are tied together here, and the knot is the point:

    * the fixture's indices and `Prefix`'s `@reserved`;
    * the fixture's `ula_range` and `org_prefix_bits` and the address
      `Prefix.for_index/1` actually renders;
    * the fixture's `genscale_version`, carried from the client's version
      constant (checked against its module pin by the client's own tests).
      `bin/connector-pin --check` holds these bytes to the local pin record;
      this server test never opens the client's sources.

  **When this test fails**, a client upgrade has reserved a subnet the
  allocator would hand out. Add the index to `Prefix`'s `@reserved`, check no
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
    assert fixture["org_prefix_bits"] == 64

    # One round-trip through the allocator, against those two numbers: an
    # ordinary index renders inside the fixture's ULA, at the fixture's prefix
    # length, and reads back as the index it went in as.
    %Postgrex.INET{address: address, netmask: netmask} = Prefix.for_index(1)

    assert netmask == fixture["org_prefix_bits"]
    assert within?(address, fixture["ula_range"])
    assert Prefix.index_of(%Postgrex.INET{address: address, netmask: netmask}) == {:ok, 1}
  end

  test "the allocator skips exactly the indices the library reserves", %{fixture: fixture} do
    from_library = fixture["reserved"] |> Enum.map(& &1["index"]) |> Enum.sort()
    from_allocator = Enum.sort(Prefix.reserved_indices())

    assert from_allocator == from_library, drift(from_allocator, from_library, fixture)
  end

  test "every reserved index renders to the prefix the library named", %{fixture: fixture} do
    for %{"index" => index, "prefix" => prefix} <- fixture["reserved"] do
      assert Prefix.for_index(index) == {:error, :prefix_index_reserved},
             "index #{index} (#{prefix}) is reserved by the library but allocatable here"
    end
  end

  test "the next allocatable index after each reserved one steps over it", %{fixture: fixture} do
    for %{"index" => index} <- fixture["reserved"], index > 0 do
      assert Prefix.next_index(index - 1) == {:ok, index + 1},
             "the walk stops on reserved index #{index} instead of stepping past it"
    end
  end

  defp within?(address, range) do
    [base, bits] = String.split(range, "/")
    {:ok, base} = :inet.parse_address(String.to_charlist(base))

    hextets = String.to_integer(bits) |> div(16)

    Enum.take(Tuple.to_list(address), hextets) == Enum.take(Tuple.to_list(base), hextets)
  end

  defp drift(from_allocator, from_library, fixture) do
    """
    Sixnet.Overlay.Prefix skips #{inspect(from_allocator)}
    but genscale #{fixture["genscale_version"]} reserves #{inspect(from_library)}.

    #{unreserved(from_library -- from_allocator)}#{overreserved(from_allocator -- from_library)}
    The library reserves, per priv/connector/pinned/tsaddr_reserved.json:

    #{Enum.map_join(fixture["reserved"], "\n", fn r -> "  #{r["index"]}  #{r["prefix"]}  (#{r["source"]})" end)}

    Generate and pin the client contract with `bin/connector-pin --local`, then update `@reserved` in
    lib/gentility/overlay/prefix.ex to match. Never edit the fixture by hand,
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
