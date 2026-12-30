defmodule Sixnet.Overlay.PolicyPrefixesTest do
  @moduledoc """
  A prefix names the devices whose addresses are in it, and each address is
  read once however many prefixes are asked of it.

  The compiler and the tests of a policy read a device's address as a number
  and compare it with the ends of a prefix
  (`Sixnet.Overlay.Policy.Validator.cidr_range/2`). The comparison here is
  what being in a prefix is: the first bits of the two are the same, as many
  as the prefix is long. The devices are at both ends of prefixes and beside
  them, and the prefixes are of every length.
  """

  # Calls are traced, which is for the whole VM.
  use ExUnit.Case, async: false

  import Bitwise

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix
  alias Sixnet.TracedCalls

  @prefix Prefix.for_index(2 * 0x10000)
  @network %Network{id: UUIDv7.generate(), slug: "acme", name: "a", overlay_prefix: @prefix}

  @indices [1, 2, 3, 7, 8, 255, 256, 257, 0xFFFF, 0x10000, 0x1FFFF, 0x20000, 0xABCD1234]

  test "a prefix's ends are the first and the last address with its bits" do
    :rand.seed(:exsss, {1, 2, 3})

    for length <- 0..128, _ <- 1..20 do
      [network, other] = for _ <- 1..2, do: random_address()
      {first, last} = Validator.cidr_range(network, length)

      # A neighbour of an end on each side, and one that has nothing to do
      # with it.
      asked = [first, last, first - 1, last + 1, Validator.address_number(other)]

      for number <- asked, number in 0..((1 <<< 128) - 1)//1 do
        assert number in first..last//1 == same_bits?(network, length, address(number)),
               "#{:inet.ntoa(network)}/#{length} and #{:inet.ntoa(address(number))}"
      end

      for number <- asked, number in 0..((1 <<< 128) - 1)//1 do
        assert Validator.cidr_contains?(network, length, address(number)) ==
                 same_bits?(network, length, address(number))
      end
    end
  end

  test "a rule and a test name the devices in a prefix, however it is written" do
    :rand.seed(:exsss, {4, 5, 6})
    devices = Enum.map(@indices, &device/1)
    opts = opts(devices)

    named =
      for length <- 80..128, _ <- 1..6 do
        network = address_of(Enum.random(@indices))
        inside = for one <- devices, same_bits?(network, length, address_of(one)), do: cidr(one)
        prefix = "#{:inet.ntoa(network)}/#{length}"

        # Written out, as a `hosts` name, and as a group's member.
        document = %{
          "groups" => %{"group:g" => [prefix]},
          "hosts" => %{"h" => prefix},
          "grants" => for(as <- [prefix, "h", "group:g"], do: grant([as], ["*"]))
        }

        policy = parsed!(document)

        for rule <- policy["grants"] do
          edges = Compiler.compile(%{policy | "grants" => [rule]}, opts)
          assert edges |> MapSet.new(&elem(&1, 0)) == MapSet.new(inside), inspect({prefix, rule})
        end

        # And as a test's target: what the tester asks of is every address in
        # it.
        for target <- ["[#{prefix}]", "h"] do
          tests = [%{"src" => cidr(hd(devices)), "accept" => ["#{target}:22"]}]
          policy = document |> Map.put("tests", tests) |> parsed!()

          [%{arguments: [_prepared, _made, asked, _step]}] =
            TracedCalls.during([{Compiler, :opened_from, 4}], fn ->
              Tester.run(policy, @network, opts)
            end)

          assert asked.to == MapSet.new(inside), "#{target}, #{prefix}"
        end

        length(inside)
      end

    assert Enum.count(named, &(&1 > 1)) > 50
    assert Enum.count(named, &(&1 < length(devices))) > 50
  end

  test "an address is read once, however many prefixes are asked of it" do
    devices = Enum.map(1..20, &device/1)
    opts = opts(devices)

    read = fn count ->
      prefixes = for at <- 1..count, do: "#{:inet.ntoa(address_of(at * 256))}/120"

      # The first of them has every device in it, so each test has a source.
      whole = "#{:inet.ntoa(address_of(1))}/120"

      policy =
        parsed!(%{
          "groups" => %{"group:g" => prefixes},
          "hosts" => Map.new(1..count, &{"h#{&1}", whole}),
          "grants" => [grant([whole | prefixes], ["group:g", "h1", "*"])],
          "tests" => [
            %{"src" => cidr(hd(devices)), "accept" => for(at <- 1..count, do: "h#{at}:22")}
          ]
        })

      functions = [{Validator, :address_number, 1}, {Validator, :cidr_contains?, 3}]
      compile = fn -> assert [_ | _] = Compiler.compile(policy, opts) end
      test = fn -> assert Tester.run(policy, @network, opts) == {:ok, 1} end

      for run <- [compile, test],
          do: functions |> TracedCalls.during(run) |> Enum.frequencies_by(& &1.function)
    end

    # A test's run reads the devices for its own selectors and for the rules'.
    once = {Validator, :address_number, 1}
    assert read.(5) == [%{once => 20}, %{once => 40}]
    assert read.(50) == read.(5)
  end

  defp device(index) do
    %NodeGrant{
      id: UUIDv7.generate(),
      node_id: UUIDv7.generate(),
      organization_id: @network.id,
      organization: @network,
      host_index: index,
      dns_label: "d#{index}",
      tags: [],
      status: :active
    }
  end

  defp opts(devices),
    do: %{grants: devices, claims: %{}, services: [], platform_machines: MapSet.new()}

  defp parsed!(document) do
    {:ok, policy} = Validator.validate(document, @prefix)
    policy
  end

  defp grant(src, dst), do: %{"src" => src, "dst" => dst, "ip" => ["tcp:22"]}

  defp address_of(%NodeGrant{host_index: index}), do: address_of(index)

  defp address_of(index) do
    %Postgrex.INET{address: address} = Prefix.address(@prefix, index)
    address
  end

  defp cidr(device), do: "#{:inet.ntoa(address_of(device))}/128"

  defp random_address, do: List.to_tuple(for _ <- 1..8, do: :rand.uniform(0x10000) - 1)
  defp address(number), do: for(<<(part::16 <- <<number::128>>)>>, do: part) |> List.to_tuple()

  # What it is for an address to be in a prefix.
  defp same_bits?(network, length, address) do
    <<theirs::bitstring-size(^length), _::bitstring>> = bits(network)
    <<its::bitstring-size(^length), _::bitstring>> = bits(address)
    theirs == its
  end

  defp bits(address), do: for(part <- Tuple.to_list(address), into: <<>>, do: <<part::16>>)
end
