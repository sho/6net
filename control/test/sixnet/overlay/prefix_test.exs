defmodule Sixnet.Overlay.PrefixTest do
  use Sixnet.DataCase, async: false

  import Sixnet.AccountsFixtures

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Prefix.Slot

  setup do
    # `PrefixConcurrencyTest` allocates on real connections and leaves its slots
    # behind on purpose — a spent slot is never returned. An aborted run can
    # leave prefixed organizations behind too. Clearing both inside the sandbox
    # transaction is undone with the rest of the test, and lets everything below
    # name absolute indices instead of arithmetic on a high-water mark.
    Repo.update_all(Network, set: [overlay_prefix: nil])
    Repo.delete_all(Slot)

    :ok
  end

  # The first allocatable index: the first block, fd06:6e7::/64, is the
  # library's.
  @first 0x10000

  describe "the pure index walk" do
    test "allocation starts past the first /64, which holds the ::53 service address" do
      assert Prefix.next_index(0) == {:ok, @first}
    end

    test "an ordinary index advances by one, and a /64 fills before the next begins" do
      assert Prefix.next_index(@first) == {:ok, @first + 1}
      assert Prefix.next_index(0x1FFFE) == {:ok, 0x1FFFF}
      assert Prefix.next_index(0x1FFFF) == {:ok, 0x20000}
    end

    test "each reserved /64 is stepped over whole, not handed out" do
      # 0x0b1a (4via6), 0xab12 (CGNAT-mapped), 0xefe3 (ephemeral v6): every
      # index whose high half is one of them.
      assert Prefix.next_index(0x0B19FFFF) == {:ok, 0x0B1B0000}
      assert Prefix.next_index(0x0B1A0000) == {:ok, 0x0B1B0000}
      assert Prefix.next_index(0x0B1A1234) == {:ok, 0x0B1B0000}
      assert Prefix.next_index(0xAB11FFFF, 0xFFFFFFFF) == {:ok, 0xAB130000}
      assert Prefix.next_index(0xEFE2FFFF, 0xFFFFFFFF) == {:ok, 0xEFE40000}
    end

    test "a low half that looks like a reserved number is an ordinary organization" do
      # fd06:6e7:0:1:b1a::/80 is not in fd06:6e7:0:b1a::/64.
      assert Prefix.next_index(0x10B19) == {:ok, 0x10B1A}
      refute Prefix.reserved?(0x10B1A)
      assert Prefix.reserved?(0x0B1A0000)
      assert Prefix.reserved?(0x0B1AFFFF)
      assert Prefix.reserved?(0)
      assert Prefix.reserved?(0xFFFF)
    end

    test "allocation stops at the ceiling" do
      assert Prefix.max_index() == 0x7FFFFFFF
      assert Prefix.next_index(Prefix.max_index()) == {:error, :prefix_space_exhausted}
      assert Prefix.next_index(0x7FFFFFFE) == {:ok, 0x7FFFFFFF}
      assert Prefix.next_index(0x1FFFF, 0x1FFFF) == {:error, :prefix_space_exhausted}

      # A reserved block that runs to the ceiling ends the walk.
      assert Prefix.next_index(0x0B19FFFF, 0x0B1AFFFF) == {:error, :prefix_space_exhausted}

      assert Prefix.next_index(0xFFFFFFFE, Prefix.max_encodable_index()) == {:ok, 0xFFFFFFFF}

      assert Prefix.next_index(0xFFFFFFFF, Prefix.max_encodable_index()) ==
               {:error, :prefix_space_exhausted}
    end
  end

  describe "index → prefix" do
    test "an index renders as a /80 inside 6net's range, high half first" do
      assert Prefix.prefix_bits() == 80

      assert Prefix.for_index(@first) ==
               %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 1, 0, 0, 0, 0}, netmask: 80}

      assert Prefix.for_index(@first + 1) ==
               %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 1, 1, 0, 0, 0}, netmask: 80}

      assert Prefix.for_index(0xDEADBEEF) ==
               %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 0xDEAD, 0xBEEF, 0, 0, 0}, netmask: 80}

      assert Prefix.for_index(0xFFFFFFFF) ==
               %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 0xFFFF, 0xFFFF, 0, 0, 0}, netmask: 80}
    end

    test "prefixes sort the way their indices do" do
      indices = [@first, @first + 1, 0x1FFFF, 0x20000, 0x0B1B0000, 0x7FFFFFFF]

      assert indices |> Enum.map(&Prefix.for_index/1) |> Enum.sort_by(& &1.address) ==
               Enum.map(indices, &Prefix.for_index/1)
    end

    test "a reserved or out-of-range index has no prefix" do
      assert Prefix.for_index(0) == {:error, :prefix_index_reserved}
      assert Prefix.for_index(1) == {:error, :prefix_index_reserved}
      assert Prefix.for_index(0xFFFF) == {:error, :prefix_index_reserved}
      assert Prefix.for_index(0x0B1A0000) == {:error, :prefix_index_reserved}
      assert Prefix.for_index(0x0B1AFFFF) == {:error, :prefix_index_reserved}
      assert Prefix.for_index(0x100000000) == {:error, :prefix_index_out_of_range}
      assert Prefix.for_index(-1) == {:error, :prefix_index_out_of_range}
    end

    test "index_of/1 is for_index/1 read backwards" do
      for index <- [@first, @first + 9, 0x1FFFF, 0x10B1A, 0xDEADBEEF, 0xFFFFFFFF] do
        assert Prefix.index_of(Prefix.for_index(index)) == {:ok, index}
      end
    end

    test "a tuple that is not an address is not read as one" do
      # No address decodes to these, but a caller can build them, and -1 is in
      # no skip list.
      for address <- [
            {0xFD06, 0x06E7, 0, -1, 0, 0, 0, 0},
            {0xFD06, 0x06E7, 0, 1, -1, 0, 0, 0},
            {0xFD06, 0x06E7, 0, 0x10000, 0, 0, 0, 0}
          ] do
        assert Prefix.index_of(%Postgrex.INET{address: address, netmask: 80}) ==
                 {:error, :not_an_org_prefix}

        assert Prefix.locate(%Postgrex.INET{address: put_elem(address, 7, 1), netmask: 128}) ==
                 {:error, :not_an_overlay_address}
      end
    end

    test "only fd06:6e7::/48 is ours" do
      for {second, third} <- [{0x06E6, 0}, {0x06E8, 0}, {0x06E7, 1}, {0x06E7, 0xFFFF}] do
        assert Prefix.index_of(%Postgrex.INET{
                 address: {0xFD06, second, third, 1, 0, 0, 0, 0},
                 netmask: 80
               }) == {:error, :not_an_org_prefix}
      end
    end

    test "an address outside the org /80 shape is not an org prefix" do
      for prefix <- [
            # The service address.
            %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 0, 0, 0, 0, 0x53}},
            # What an organization held before the /80.
            %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 0, 0, 0, 0}, netmask: 64},
            # Bits past the /80.
            %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 0, 1, 0, 0}, netmask: 80},
            %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 0, 0, 0, 1}, netmask: 80}
          ] do
        assert Prefix.index_of(prefix) == {:error, :not_an_org_prefix}
      end
    end

    test "Tailscale's range is refused: 6net left it for fd06:6e7::/48" do
      assert Prefix.index_of(%Postgrex.INET{
               address: {0xFD7A, 0x115C, 0xA1E0, 2, 0, 0, 0, 0},
               netmask: 80
             }) ==
               {:error, :not_an_org_prefix}
    end
  end

  describe "what an organization held before the /80" do
    test "a /64 is read as the first /80 inside it, and its index as that /80's" do
      assert Prefix.legacy(%Postgrex.INET{
               address: {0xFD06, 0x06E7, 0, 9, 0, 0, 0, 0},
               netmask: 64
             }) ==
               {:ok, %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 0, 0, 0, 0}, netmask: 80},
                0x90000}

      assert Prefix.legacy_index(9) == 0x90000
      assert Prefix.for_index(Prefix.legacy_index(9)) |> Prefix.index_of() == {:ok, 0x90000}
    end

    test "every address the /64 issued is the same address in the /80" do
      old = {0xFD06, 0x06E7, 0, 9, 0, 0, 0xDEAD, 0xBEEF}

      {:ok, prefix, _index} =
        Prefix.legacy(%Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 0, 0, 0, 0}, netmask: 64})

      assert Prefix.address(prefix, 0xDEADBEEF) == %Postgrex.INET{address: old, netmask: 128}

      assert Prefix.locate(%Postgrex.INET{address: old, netmask: 128}) ==
               {:ok, prefix, 0xDEADBEEF}
    end

    test "an index that is already a /80's is left as it is" do
      assert Prefix.legacy_index(0x10000) == 0x10000
      assert Prefix.legacy_index(0x90001) == 0x90001
    end

    test "nothing else is a prefix of the old kind" do
      for prefix <- [
            # A /64 the library keeps.
            %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 0x0B1A, 0, 0, 0, 0}, netmask: 64},
            %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 0, 0, 0, 0, 0}, netmask: 64},
            # A /80.
            %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 0, 0, 0, 0}, netmask: 80},
            # Another range.
            %Postgrex.INET{address: {0xFD06, 0x06E7, 1, 9, 0, 0, 0, 0}, netmask: 64},
            %Postgrex.INET{address: {0xFD7A, 0x115C, 0xA1E0, 9, 0, 0, 0, 0}, netmask: 64},
            # Host bits.
            %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 1, 0, 0, 0}, netmask: 64}
          ] do
        assert Prefix.legacy(prefix) == {:error, :not_a_legacy_prefix}
      end
    end
  end

  describe "host index → address" do
    @prefix %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 4, 0, 0, 0}, netmask: 80}

    test "a host index is a 32-bit slot in the address's last two hextets" do
      assert Prefix.address(@prefix, 1) ==
               %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 4, 0, 0, 1}, netmask: 128}

      # 0x10000 is the first index that needs the second hextet: the low 16
      # bits wrapped, so the high half carries.
      assert Prefix.address(@prefix, 0x10000) ==
               %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 4, 0, 1, 0}, netmask: 128}

      assert Prefix.address(@prefix, 0xDEADBEEF) ==
               %Postgrex.INET{
                 address: {0xFD06, 0x06E7, 0, 9, 4, 0, 0xDEAD, 0xBEEF},
                 netmask: 128
               }
    end

    test "the whole 32-bit space is addressable and nothing beyond it is" do
      assert Prefix.max_host_index() == 0xFFFFFFFF

      assert Prefix.address(@prefix, 0xFFFFFFFF) ==
               %Postgrex.INET{
                 address: {0xFD06, 0x06E7, 0, 9, 4, 0, 0xFFFF, 0xFFFF},
                 netmask: 128
               }

      assert Prefix.address(@prefix, 0x100000000) == {:error, :host_index_out_of_range}
      assert Prefix.address(@prefix, 0) == {:error, :host_index_out_of_range}
    end

    test "the organization's part of the address is untouched" do
      %Postgrex.INET{address: {a, b, c, d, e, f, _g, _h}} = Prefix.address(@prefix, 0xABCD1234)

      assert {a, b, c, d, e} == {0xFD06, 0x06E7, 0, 9, 4}
      assert f == 0
    end

    test "a prefix of any other length addresses nothing" do
      assert_raise FunctionClauseError, fn ->
        Prefix.address(%{@prefix | netmask: 64}, 1)
      end
    end
  end

  describe "address → the pair that produced it" do
    @prefix %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 9, 4, 0, 0, 0}, netmask: 80}

    test "locate/1 is address/2 read backwards" do
      for host_index <- [1, 0xFFFF, 0x10000, 0xDEADBEEF, 0xFFFFFFFF] do
        assert Prefix.locate(Prefix.address(@prefix, host_index)) ==
                 {:ok, @prefix, host_index}
      end
    end

    test "every organization index round-trips" do
      for index <- [@first, @first + 1, 0x0B19FFFF, 0x0B1B0000, 0x10B1A, 0xFFFFFFFF] do
        prefix = Prefix.for_index(index)

        assert {:ok, ^prefix, 7} = Prefix.locate(Prefix.address(prefix, 7))
      end
    end

    test "neighbours in one /64 are told apart" do
      here = Prefix.for_index(0x90004)
      next = Prefix.for_index(0x90005)

      assert {:ok, ^here, 7} = Prefix.locate("fd06:6e7:0:9:4::7")
      assert {:ok, ^next, 7} = Prefix.locate("fd06:6e7:0:9:5::7")
    end

    test "an address this scheme could not have issued is refused" do
      for address <- [
            # A different ULA.
            {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1},
            # The ranges either side of ours, and the rest of our /32.
            {0xFD06, 0x06E6, 0, 9, 4, 0, 0, 1},
            {0xFD06, 0x06E8, 0, 9, 4, 0, 0, 1},
            {0xFD06, 0x06E7, 1, 9, 4, 0, 0, 1},
            # Tailscale's range, which 6net left for its own.
            {0xFD7A, 0x115C, 0xA1E0, 2, 0, 0, 0, 1},
            # A /64 the library reserves, anywhere in it.
            {0xFD06, 0x06E7, 0, 0x0B1A, 0, 0, 0, 1},
            {0xFD06, 0x06E7, 0, 0x0B1A, 7, 0, 0, 1},
            # The first /64, which is never allocated, and the service address.
            {0xFD06, 0x06E7, 0, 0, 0, 0, 0, 0x53},
            {0xFD06, 0x06E7, 0, 0, 7, 0, 0, 1},
            # Host index zero — `address/2` refuses to issue one.
            {0xFD06, 0x06E7, 0, 9, 4, 0, 0, 0},
            # The sixth hextet, which `address/2` always leaves at zero.
            {0xFD06, 0x06E7, 0, 9, 4, 1, 0, 1}
          ] do
        assert Prefix.locate(%Postgrex.INET{address: address, netmask: 128}) ==
                 {:error, :not_an_overlay_address}
      end
    end

    test "a network is not an address, whatever its host bits say" do
      # `address/2` issues a `/128` and nothing else, so anything wearing
      # another mask is a value this module did not produce. Without the mask
      # in the pattern a caller that had mixed up a network with an address
      # would be told which grant it named.
      for netmask <- [nil, 64, 80, 127] do
        assert Prefix.locate(%Postgrex.INET{
                 address: {0xFD06, 0x06E7, 0, 9, 4, 0, 0, 7},
                 netmask: netmask
               }) == {:error, :not_an_overlay_address}
      end
    end

    test "an address as written is read as a number, every spelling alike" do
      for spelling <- [
            "fd06:6e7:0:9:4::7",
            "FD06:06E7:0000:0009:0004:0000:0000:0007",
            "fd06:6e7:0:9:4:0:0:7"
          ] do
        assert Prefix.locate(spelling) == {:ok, @prefix, 7}
      end

      for written <- [
            "10.0.0.1",
            "::ffff:10.0.0.1",
            "fe80::1%utun4",
            "nonsense",
            "fd06:6e7:0:9:4::"
          ] do
        assert Prefix.locate(written) == {:error, :not_an_overlay_address}
      end
    end
  end

  describe "ensure/1" do
    test "the first organization to ask gets the first index past the reserved /64" do
      org = organization_fixture()

      assert {:ok, prefix} = Prefix.ensure(org)
      assert Prefix.index_of(prefix) == {:ok, @first}
      assert to_string(EctoNetwork.INET.decode(prefix)) == "fd06:6e7:0:1::/80"
      assert Repo.get!(Network, org.id).overlay_prefix == prefix
    end

    test "an allocation spends a slot, and the slot names the organization" do
      org = organization_fixture()

      {:ok, _prefix} = Prefix.ensure(org)

      assert %Slot{organization_id: organization_id} = Repo.get!(Slot, @first)
      assert organization_id == org.id
    end

    test "indices are sequential, so the second organization shares the first's /64" do
      first = organization_fixture()
      second = organization_fixture()

      {:ok, one} = Prefix.ensure(first)
      {:ok, two} = Prefix.ensure(second)

      assert Prefix.index_of(one) == {:ok, @first}
      assert Prefix.index_of(two) == {:ok, @first + 1}

      %Postgrex.INET{address: {a, b, c, d, 0, 0, 0, 0}} = one
      assert %Postgrex.INET{address: {^a, ^b, ^c, ^d, 1, 0, 0, 0}} = two
    end

    test "allocation carries on from an organization that held a whole /64" do
      # What the migration and the import leave: slot k * 65536, the first /80
      # of the old /64.
      Repo.insert!(%Slot{index: Prefix.legacy_index(7)})

      {:ok, prefix} = Prefix.ensure(organization_fixture())

      assert Prefix.index_of(prefix) == {:ok, 0x70001}
    end

    test "a reserved index is stepped over on the way through the database too" do
      # The last slot before 4via6's /64, spent by hand: the next allocation
      # must land past the whole of it.
      Repo.insert!(%Slot{index: 0x0B19FFFF})

      {:ok, prefix} = Prefix.ensure(organization_fixture())

      assert Prefix.index_of(prefix) == {:ok, 0x0B1B0000}
    end

    test "ensure is idempotent — an organization's prefix never moves" do
      org = organization_fixture()

      {:ok, first} = Prefix.ensure(org)
      # The struct in hand still says `nil`, so this second call runs the whole
      # allocation path and is stopped by the row it re-reads under the lock. It
      # must hand back the prefix the row already holds, and spend nothing.
      {:ok, again} = Prefix.ensure(org)

      assert first == again
      assert Repo.get!(Network, org.id).overlay_prefix == first
      assert Repo.aggregate(Slot, :count) == 1
    end

    test "an organization already holding a prefix is answered without a lock" do
      org = organization_fixture()
      {:ok, prefix} = Prefix.ensure(org)

      assert Prefix.ensure(Repo.get!(Network, org.id)) == {:ok, prefix}
    end

    test "a slot is never recycled — deleting the only prefixed organization still yields the next" do
      first = organization_fixture()
      {:ok, one} = Prefix.ensure(first)
      assert Prefix.index_of(one) == {:ok, @first}

      Repo.delete!(Repo.get!(Network, first.id))

      # The organization is gone; its slot is not. `overlay_prefixes` is the
      # high-water mark, and the row survives the organization it named — which
      # is what makes design §2's "never reused" true even in dev, where
      # `Sixnet.Dev.JourneySandbox` and `Sixnet.E2E.TestData` DO delete
      # organizations.
      assert %Slot{organization_id: nil} = Repo.get!(Slot, @first)

      {:ok, two} = Prefix.ensure(organization_fixture())
      assert Prefix.index_of(two) == {:ok, @first + 1}
    end
  end

  describe "reconciliation" do
    test "an organization holding a prefix no slot accounts for aborts the allocation" do
      prefix = Prefix.for_index(@first + 4)

      organization_fixture()
      |> Ecto.Changeset.change(overlay_prefix: prefix)
      |> Repo.update!()

      assert Prefix.ensure(organization_fixture()) == {:error, {:unregistered_prefix, prefix}}
    end

    test "an unrecognised stored prefix aborts the allocation rather than being skipped" do
      # A /48 rather than a /80: the shape the allocator does not issue. Nothing
      # about it is safe to step over, because it says the column has a writer
      # other than Sixnet.Overlay.
      prefix = %Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 0, 0, 0, 0, 0}, netmask: 48}

      organization_fixture()
      |> Ecto.Changeset.change(overlay_prefix: prefix)
      |> Repo.update!()

      assert Prefix.ensure(organization_fixture()) == {:error, {:unrecognised_prefix, prefix}}
    end

    test "a /64 left from before the /80 aborts the allocation: it was never migrated" do
      prefix = %Postgrex.INET{address: {0xFD06, 0x06E7, 0, 4, 0, 0, 0, 0}, netmask: 64}

      organization_fixture()
      |> Ecto.Changeset.change(overlay_prefix: prefix)
      |> Repo.update!()

      assert Prefix.ensure(organization_fixture()) == {:error, {:unrecognised_prefix, prefix}}
    end

    test "an organization whose prefix its own slot accounts for is no obstacle" do
      first = organization_fixture()
      {:ok, _prefix} = Prefix.ensure(first)

      assert {:ok, second} = Prefix.ensure(organization_fixture())
      assert Prefix.index_of(second) == {:ok, @first + 1}
    end
  end
end
