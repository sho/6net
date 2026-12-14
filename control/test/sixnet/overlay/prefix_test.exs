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

  describe "the pure index walk" do
    test "allocation starts at 1, never 0 — index 0 holds the ::53 service address" do
      assert Prefix.next_index(0) == {:ok, 1}
    end

    test "each reserved index is stepped over, not handed out" do
      # 0x0b1a = 2842 (4via6), 0xab12 = 43794 (CGNAT-mapped),
      # 0xefe3 = 61411 (ephemeral v6).
      assert Prefix.next_index(2841) == {:ok, 2843}
      assert Prefix.next_index(43_793) == {:ok, 43_795}
      assert Prefix.next_index(61_410) == {:ok, 61_412}
    end

    test "an ordinary index advances by one" do
      assert Prefix.next_index(7) == {:ok, 8}
      assert Prefix.next_index(65_534) == {:ok, 65_535}
    end

    test "the /48 runs out at 0xffff" do
      assert Prefix.next_index(65_535) == {:error, :prefix_space_exhausted}
    end
  end

  describe "index → prefix" do
    test "an index renders as a /64 inside 6net's range" do
      assert Prefix.for_index(1) ==
               %Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 1, 0, 0, 0, 0}, netmask: 64}

      assert Prefix.for_index(0xFFFF) ==
               %Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 0xFFFF, 0, 0, 0, 0}, netmask: 64}
    end

    test "a reserved or out-of-range index has no prefix" do
      assert Prefix.for_index(0) == {:error, :prefix_index_reserved}
      assert Prefix.for_index(0x0B1A) == {:error, :prefix_index_reserved}
      assert Prefix.for_index(0x10000) == {:error, :prefix_index_out_of_range}
    end

    test "index_of/1 is for_index/1 read backwards" do
      assert Prefix.index_of(Prefix.for_index(9)) == {:ok, 9}
    end

    test "an address outside the org /64 shape is not an org prefix" do
      assert Prefix.index_of(%Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 0, 0, 0, 0, 0x53}}) ==
               {:error, :not_an_org_prefix}
    end

    test "Tailscale's range is refused: 6net left it for fd06:6e7::/48" do
      assert Prefix.index_of(%Postgrex.INET{
               address: {0xFD7A, 0x115C, 0xA1E0, 2, 0, 0, 0, 0},
               netmask: 64
             }) ==
               {:error, :not_an_org_prefix}
    end
  end

  describe "host index → address" do
    @prefix %Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 9, 0, 0, 0, 0}, netmask: 64}

    test "a host index is a 32-bit slot in the interface id's low two hextets" do
      assert Prefix.address(@prefix, 1) ==
               %Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 9, 0, 0, 0, 1}, netmask: 128}

      # 0x10000 is the first index that needs the second hextet: the low 16
      # bits wrapped, so the high half carries.
      assert Prefix.address(@prefix, 0x10000) ==
               %Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 9, 0, 0, 1, 0}, netmask: 128}

      assert Prefix.address(@prefix, 0xDEADBEEF) ==
               %Postgrex.INET{
                 address: {0xFD06, 0x06E7, 0x0000, 9, 0, 0, 0xDEAD, 0xBEEF},
                 netmask: 128
               }
    end

    test "the whole 32-bit space is addressable and nothing beyond it is" do
      assert Prefix.max_host_index() == 0xFFFFFFFF

      assert Prefix.address(@prefix, 0xFFFFFFFF) ==
               %Postgrex.INET{
                 address: {0xFD06, 0x06E7, 0x0000, 9, 0, 0, 0xFFFF, 0xFFFF},
                 netmask: 128
               }

      assert Prefix.address(@prefix, 0x100000000) == {:error, :host_index_out_of_range}
      assert Prefix.address(@prefix, 0) == {:error, :host_index_out_of_range}
    end

    test "the organization's half of the address is untouched" do
      %Postgrex.INET{address: {a, b, c, d, e, f, _g, _h}} = Prefix.address(@prefix, 0xABCD1234)

      assert {a, b, c, d} == {0xFD06, 0x06E7, 0x0000, 9}
      assert {e, f} == {0, 0}
    end
  end

  describe "address → the pair that produced it" do
    @prefix %Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 9, 0, 0, 0, 0}, netmask: 64}

    test "locate/1 is address/2 read backwards" do
      for host_index <- [1, 0xFFFF, 0x10000, 0xDEADBEEF, 0xFFFFFFFF] do
        assert Prefix.locate(Prefix.address(@prefix, host_index)) ==
                 {:ok, @prefix, host_index}
      end
    end

    test "every organization index round-trips" do
      for index <- [1, 2, 0x0B19, 0x0B1B, 0xFFFF] do
        prefix = Prefix.for_index(index)

        assert {:ok, ^prefix, 7} = Prefix.locate(Prefix.address(prefix, 7))
      end
    end

    test "an address this scheme could not have issued is refused" do
      for address <- [
            # A different ULA.
            {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1},
            # Tailscale's range, which 6net left for its own.
            {0xFD7A, 0x115C, 0xA1E0, 2, 0, 0, 0, 1},
            # An organization index the library reserves.
            {0xFD06, 0x06E7, 0x0000, 0x0B1A, 0, 0, 0, 1},
            # Index zero, which is never allocated.
            {0xFD06, 0x06E7, 0x0000, 0, 0, 0, 0, 0x53},
            # Host index zero — `address/2` refuses to issue one.
            {0xFD06, 0x06E7, 0x0000, 9, 0, 0, 0, 0},
            # Something in the interface id's upper half, which `address/2`
            # always leaves at zero.
            {0xFD06, 0x06E7, 0x0000, 9, 0, 1, 0, 1}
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
      for netmask <- [nil, 64, 127] do
        assert Prefix.locate(%Postgrex.INET{
                 address: {0xFD06, 0x06E7, 0x0000, 9, 0, 0, 0, 7},
                 netmask: netmask
               }) == {:error, :not_an_overlay_address}
      end
    end

    test "an address as written is read as a number, every spelling alike" do
      for spelling <- [
            "fd06:6e7:0:9::7",
            "FD06:06E7:0000:0009:0000:0000:0000:0007",
            "fd06:6e7:0:9:0:0:0:7"
          ] do
        assert Prefix.locate(spelling) == {:ok, @prefix, 7}
      end

      for written <- [
            "10.0.0.1",
            "::ffff:10.0.0.1",
            "fe80::1%utun4",
            "nonsense",
            "fd06:6e7:0:9::"
          ] do
        assert Prefix.locate(written) == {:error, :not_an_overlay_address}
      end
    end
  end

  describe "ensure/1" do
    test "the first organization to ask gets index 1" do
      org = organization_fixture()

      assert {:ok, prefix} = Prefix.ensure(org)
      assert Prefix.index_of(prefix) == {:ok, 1}
      assert Repo.get!(Network, org.id).overlay_prefix == prefix
    end

    test "an allocation spends a slot, and the slot names the organization" do
      org = organization_fixture()

      {:ok, _prefix} = Prefix.ensure(org)

      assert %Slot{organization_id: organization_id} = Repo.get!(Slot, 1)
      assert organization_id == org.id
    end

    test "indices are sequential across organizations" do
      first = organization_fixture()
      second = organization_fixture()

      {:ok, one} = Prefix.ensure(first)
      {:ok, two} = Prefix.ensure(second)

      assert Prefix.index_of(one) == {:ok, 1}
      assert Prefix.index_of(two) == {:ok, 2}
    end

    test "a reserved index is stepped over on the way through the database too" do
      # The slot before 4via6's, spent by hand: the next allocation must land on
      # 0x0b1b, never on the reserved 0x0b1a.
      Repo.insert!(%Slot{index: 0x0B19})

      {:ok, prefix} = Prefix.ensure(organization_fixture())

      assert Prefix.index_of(prefix) == {:ok, 0x0B1B}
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

    test "a slot is never recycled — deleting the only prefixed organization still yields 2" do
      first = organization_fixture()
      {:ok, one} = Prefix.ensure(first)
      assert Prefix.index_of(one) == {:ok, 1}

      Repo.delete!(Repo.get!(Network, first.id))

      # The organization is gone; its slot is not. `overlay_prefixes` is the
      # high-water mark, and the row survives the organization it named — which
      # is what makes design §2's "never reused" true even in dev, where
      # `Sixnet.Dev.JourneySandbox` and `Sixnet.E2E.TestData` DO delete
      # organizations.
      assert %Slot{organization_id: nil} = Repo.get!(Slot, 1)

      {:ok, two} = Prefix.ensure(organization_fixture())
      assert Prefix.index_of(two) == {:ok, 2}
    end
  end

  describe "reconciliation" do
    test "an organization holding a prefix no slot accounts for aborts the allocation" do
      prefix = Prefix.for_index(4)

      organization_fixture()
      |> Ecto.Changeset.change(overlay_prefix: prefix)
      |> Repo.update!()

      assert Prefix.ensure(organization_fixture()) == {:error, {:unregistered_prefix, prefix}}
    end

    test "an unrecognised stored prefix aborts the allocation rather than being skipped" do
      # A /48 rather than a /64: the shape the allocator does not issue. Nothing
      # about it is safe to step over, because it says the column has a writer
      # other than Sixnet.Overlay.
      prefix = %Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 0, 0, 0, 0, 0}, netmask: 48}

      organization_fixture()
      |> Ecto.Changeset.change(overlay_prefix: prefix)
      |> Repo.update!()

      assert Prefix.ensure(organization_fixture()) == {:error, {:unrecognised_prefix, prefix}}
    end

    test "an organization whose prefix its own slot accounts for is no obstacle" do
      first = organization_fixture()
      {:ok, _prefix} = Prefix.ensure(first)

      assert {:ok, second} = Prefix.ensure(organization_fixture())
      assert Prefix.index_of(second) == {:ok, 2}
    end
  end
end
