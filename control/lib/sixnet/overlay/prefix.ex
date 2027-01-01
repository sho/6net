defmodule Sixnet.Overlay.Prefix do
  @moduledoc """
  One `/80` per organization, inside 6net's range.

  `fd06:6e7::/48` is ours: a ULA chosen so 6net never shares a route with an
  installed Tailscale, whose client claims a /48 of its own. An organization's
  index is the 32 bits between the range and its `/80` — the fourth and fifth
  hextets, high half first — so the scheme addresses 2^32 organizations, and
  an organization's prefixes sort the way its indices do.

      fd06:6e7:0 : <org index, 32 bits> : 0 : <host index, 32 bits>

  The range is a `/48`, the size RFC 4193 gives a site, and it is the one
  route a node installs: an address in an organization the node is not in
  still goes into the tunnel and is refused there, never out of the default
  route.

  ## Organizations share a `/64`

  65,536 consecutive indices sit in one `/64`. Nothing may take a `/64` for an
  organization: a node in two of them is told apart by all 80 bits, which is
  what an operating system's own source address selection does with the
  `/128`s the client gives its interface. That was measured on Linux, macOS
  and Windows before this layout was adopted.

  An organization addressed before the `/80` held the whole `/64`
  `fd06:6e7:0:<k>::/64`. It is now the first `/80` of that `/64`, index
  `k * 65536`, and every address it issued reads the same: the fifth hextet of
  those was always zero. `legacy/1` is that reading, for the migration and the
  Gentility import.

  ## How far allocation goes

  This module reads the whole 32 bits (`max_encodable_index/0`) and hands out
  the lower half (`max_index/0`), which is what the `overlay_prefixes.index`
  column, a signed 32-bit `integer`, stores. The column is left as it is
  because the Gentility import (`Sixnet.Import.Gentility`) holds the table to
  the source's columns.

  ## What the library keeps

  Four `/64`s belong to the client library, not to us:

    * `0x0000` — holds the `fd06:6e7::53` service address
    * `0x0b1a` — `TailscaleViaRange`, 4via6
    * `0xab12` — `Tailscale4To6Range`, CGNAT-mapped addresses
    * `0xefe3` — `TailscaleEphemeral6Range`

  Each is a block of 65,536 indices — every index whose high half is that
  number — and the whole block is skipped, so allocation starts at index
  `0x10000`, `fd06:6e7:0:1::/80`. The skip list is **not trusted on its
  word**: the client's contract generator reads the ranges off the pinned
  library into `priv/connector/pinned/tsaddr_reserved.json` and
  `Sixnet.Overlay.PrefixParityTest` compares the two. A client upgrade that
  reserves a fifth range fails that test rather than quietly handing an
  organization an address the library will steal.

  ## Allocation

  Sequential from the first index past the first reserved block, under `pg_advisory_xact_lock(hashtextextended(
  'overlay:prefix', 0))` taken inside the transaction that writes the row. The
  lock is the whole of the concurrency story: two organizations created at once
  serialise, and at our volumes that is free. The write itself is a guarded
  `update_all` — `where overlay_prefix is nil` — so even a writer that somehow
  arrived without the lock cannot overwrite an address that is already in use.

  The high-water mark is `max(index)` over `overlay_prefixes`
  (`Sixnet.Overlay.Prefix.Slot`), one row per index ever issued. The row
  outlives the organization — the FK nilifies on delete — so a slot is spent
  the moment it is handed out and is never returned, which is what makes design
  §2's "never reused" literally true. It matters in dev, where
  `Sixnet.Dev.JourneySandbox.remove_existing/2` and
  `Sixnet.E2E.TestData.cleanup/1` really do delete organizations; deriving
  the mark from the organizations that still hold a prefix would recycle an
  address behind them.

  Before it allocates, the walk reconciles the two tables: an organization
  holding a prefix that no slot accounts for means `overlay_prefix` has a
  writer other than this module, and the allocation aborts —
  `{:error, {:unregistered_prefix, prefix}}`, or
  `{:error, {:unrecognised_prefix, prefix}}` if the stored address is not an
  org `/80` at all. Neither is skipped over: a second writer invalidates the
  high-water mark, and handing out an address on top of it is the one thing the
  overlay's audit story cannot survive.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Prefix.Slot
  alias Sixnet.Repo

  # The /64s the pinned library keeps, as the high half of the org indices in
  # them. Read off genscale v1.101.0-pre.6net.10 net/tsaddr/tsaddr.go; generated
  # into priv/connector/pinned/tsaddr_reserved.json and compared there by
  # Sixnet.Overlay.PrefixParityTest, which reads this attribute through
  # `reserved_blocks/0`.
  @reserved_blocks [0x0000, 0x0B1A, 0xAB12, 0xEFE3]
  @prefix_bits 80
  # The org index is 32 bits: the fourth and fifth hextets, high half first.
  @max_encodable_index 0xFFFFFFFF
  # The most that can be handed out: what `overlay_prefixes.index`, a
  # signed 32-bit `integer`, can store.
  @max_index 0x7FFFFFFF
  # The host index is a 32-bit sequential slot living in the interface id's LOW
  # TWO hextets; the upper half of the interface id stays zero, so an address
  # reads as its org's prefix with two groups appended. 4 billion lifetime
  # nodes per organization, and widening it is a change to `address/2` alone —
  # nothing else knows where the bits sit.
  @max_host_index 0xFFFFFFFF
  @hextet 0x10000
  @base {0xFD06, 0x06E7, 0, 0, 0, 0, 0, 0}
  @lock_key "overlay:prefix"

  @doc "The length of an organization's prefix: 80."
  @spec prefix_bits() :: pos_integer()
  def prefix_bits, do: @prefix_bits

  @doc """
  The `/64`s the pinned `tsaddr` reserves, ascending, each as the high half of
  the 65,536 org indices inside it.
  """
  @spec reserved_blocks() :: [non_neg_integer()]
  def reserved_blocks, do: @reserved_blocks

  @doc "Whether an org index sits in a `/64` the pinned library keeps."
  @spec reserved?(non_neg_integer()) :: boolean()
  def reserved?(index) when is_integer(index) and index >= 0,
    do: div(index, @hextet) in @reserved_blocks

  @doc "The highest org index the address scheme can express — 32 bits."
  @spec max_encodable_index() :: pos_integer()
  def max_encodable_index, do: @max_encodable_index

  @doc "The highest org index allocation hands out (moduledoc, \"How far allocation goes\")."
  @spec max_index() :: pos_integer()
  def max_index, do: @max_index

  @doc """
  The first allocatable index strictly greater than `index`, no higher than
  `ceiling`. A reserved block is stepped over whole.

  Pure, and the reason the walk is testable without a database.
  """
  @spec next_index(non_neg_integer(), pos_integer()) ::
          {:ok, pos_integer()} | {:error, :prefix_space_exhausted}
  def next_index(index, ceiling \\ @max_index)

  def next_index(index, ceiling)
      when is_integer(index) and index >= 0 and is_integer(ceiling) do
    candidate = index + 1

    cond do
      candidate > ceiling ->
        {:error, :prefix_space_exhausted}

      # Land on the block's last index, so the next step is the block after.
      reserved?(candidate) ->
        next_index(candidate - rem(candidate, @hextet) + @hextet - 1, ceiling)

      true ->
        {:ok, candidate}
    end
  end

  @doc "Renders an org index as its `/80`."
  @spec for_index(integer()) ::
          Postgrex.INET.t() | {:error, :prefix_index_reserved | :prefix_index_out_of_range}
  def for_index(index)
      when is_integer(index) and index >= 0 and index <= @max_encodable_index do
    if reserved?(index),
      do: {:error, :prefix_index_reserved},
      else: %Postgrex.INET{address: network(index), netmask: @prefix_bits}
  end

  def for_index(index) when is_integer(index), do: {:error, :prefix_index_out_of_range}

  @doc """
  Reads an organization's prefix as it was before the `/80`: the `/64`
  `fd06:6e7:0:<k>::/64` becomes `{:ok, prefix, index}`, the first `/80` of
  that `/64` and its index, `k * 65536`. Every address the `/64` issued is in
  that `/80`.

  `{:error, :not_a_legacy_prefix}` for anything else, a `/64` the library
  keeps included.
  """
  @spec legacy(Postgrex.INET.t()) ::
          {:ok, Postgrex.INET.t(), pos_integer()} | {:error, :not_a_legacy_prefix}
  def legacy(%Postgrex.INET{address: {0xFD06, 0x06E7, 0, block, 0, 0, 0, 0}, netmask: 64})
      when block in 0..0xFFFF and block not in @reserved_blocks do
    index = block * @hextet
    {:ok, %Postgrex.INET{address: network(index), netmask: @prefix_bits}, index}
  end

  def legacy(%Postgrex.INET{}), do: {:error, :not_a_legacy_prefix}

  @doc """
  An org index as it was before the `/80`, which numbered the `/64`s, read as
  the index it is now. The two cannot be confused: the old ones end at
  `0xFFFF`, and that whole first block is reserved here.
  """
  @spec legacy_index(non_neg_integer()) :: non_neg_integer()
  def legacy_index(index) when index in 0..0xFFFF, do: index * @hextet
  def legacy_index(index) when is_integer(index) and index > 0xFFFF, do: index

  @doc "The highest allocatable host index inside an org's `/80` — 32 bits."
  @spec max_host_index() :: pos_integer()
  def max_host_index, do: @max_host_index

  @doc """
  The address a host index names inside an organization's `/80`.

  This is the whole of overlay addressing: an address is an org's prefix plus
  a grant's `host_index` (`Sixnet.Overlay.NodeGrant`), derived on every read
  rather than stored, so an org's prefix and a node's address cannot disagree.
  Nothing else may re-derive it.

  The index is 32 bits wide and lands in the address's last two hextets,
  high half first; the hextet before them stays zero. This function is the only place that knows that, which is
  what makes widening the field later a one-line change here rather than a
  migration of every stored address — there are none.
  """
  @spec address(Postgrex.INET.t(), integer()) ::
          Postgrex.INET.t() | {:error, :host_index_out_of_range}
  def address(%Postgrex.INET{address: address, netmask: @prefix_bits}, host_index)
      when is_integer(host_index) and host_index > 0 and host_index <= @max_host_index do
    interface_id =
      address
      |> put_elem(6, div(host_index, @hextet))
      |> put_elem(7, rem(host_index, @hextet))

    %Postgrex.INET{address: interface_id, netmask: 128}
  end

  def address(%Postgrex.INET{netmask: @prefix_bits}, host_index) when is_integer(host_index),
    do: {:error, :host_index_out_of_range}

  @doc """
  Reads an overlay address back into the `/80` it belongs to and the host index
  it spent: `{:ok, prefix, host_index}`.

  The exact inverse of `address/2`, and here for the same reason `address/2` is
  — this module is the only place that knows where the bits sit, so the two
  directions cannot disagree about it. `Sixnet.Overlay.Ingress` is the
  caller: the gateway attributes an address and the node it names is found by
  turning it back into the pair that produced it.

  `{:error, :not_an_overlay_address}` for anything that is not a `/128` inside
  an org `/80` this scheme could have issued: a wrong ULA, a reserved org
  index, a host index of zero (never allocated — they start at 1), or anything
  in the third or sixth hextet, which are always zero.

  The `/128` is matched, not assumed. `address/2` issues a `/128` and nothing
  else, so a prefix arriving here with any other mask is a value this module
  did not produce — a `/80` whose host bits happen to be non-zero would
  otherwise be read as a host address, and a caller that had mixed up a network
  with an address would be told which grant it named.

  An address as written — a string a node or a relay sent — is read as a
  number first, with `:inet.parse_ipv6strict_address/1`, so every spelling of
  one address locates alike; IPv4 spellings, zone suffixes and anything that
  does not parse are `{:error, :not_an_overlay_address}`.
  """
  @spec locate(Postgrex.INET.t() | String.t()) ::
          {:ok, Postgrex.INET.t(), pos_integer()} | {:error, :not_an_overlay_address}
  def locate(address) when is_binary(address) do
    case address |> String.to_charlist() |> :inet.parse_ipv6strict_address() do
      {:ok, tuple} -> locate(%Postgrex.INET{address: tuple, netmask: 128})
      {:error, :einval} -> {:error, :not_an_overlay_address}
    end
  end

  def locate(%Postgrex.INET{
        address: {0xFD06, 0x06E7, 0, index_high, index_low, 0, high, low},
        netmask: 128
      })
      when index_high in 0..0xFFFF and index_low in 0..0xFFFF and
             high in 0..0xFFFF and low in 0..0xFFFF and
             index_high not in @reserved_blocks and (high > 0 or low > 0) do
    index = index_high * @hextet + index_low

    {:ok, %Postgrex.INET{address: network(index), netmask: @prefix_bits}, high * @hextet + low}
  end

  def locate(%Postgrex.INET{}), do: {:error, :not_an_overlay_address}

  @doc """
  Reads an org index back out of a `/80`.

  Any `/80` the scheme can express reads, a reserved one included: this is
  what tells a prefix nobody registered from one that is not a prefix at all.
  `for_index/1` is what refuses to issue a reserved one.
  """
  @spec index_of(Postgrex.INET.t()) :: {:ok, pos_integer()} | {:error, :not_an_org_prefix}
  def index_of(%Postgrex.INET{
        address: {0xFD06, 0x06E7, 0, index_high, index_low, 0, 0, 0},
        netmask: @prefix_bits
      })
      when index_high in 0..0xFFFF and index_low in 0..0xFFFF and
             (index_high > 0 or index_low > 0),
      do: {:ok, index_high * @hextet + index_low}

  def index_of(%Postgrex.INET{}), do: {:error, :not_an_org_prefix}

  @doc """
  The organization's `/80`, allocating one if it has none.

  Idempotent twice over. An organization whose struct already carries a prefix
  is answered without taking the lock, because its prefix is immutable and
  nothing can change the answer. An organization whose struct is stale re-reads
  its row under the lock, finds the address already there and hands that one
  back — a second allocation for the same organization is a no-op, never a
  second address and never a spent slot.
  """
  @spec ensure(Network.ref()) :: {:ok, Postgrex.INET.t()} | {:error, term()}
  def ensure(%{overlay_prefix: %Postgrex.INET{} = prefix}), do: {:ok, prefix}

  def ensure(%{id: organization_id}) do
    Repo.transact(fn ->
      with :ok <- lock(),
           :unallocated <- stored(organization_id) do
        allocate(organization_id)
      end
    end)
  end

  # An org index laid into the range: its high half in the fourth hextet, its
  # low half in the fifth. The only place that knows where the bits sit.
  defp network(index) do
    @base
    |> put_elem(3, div(index, @hextet))
    |> put_elem(4, rem(index, @hextet))
  end

  defp lock do
    case Ecto.Adapters.SQL.query(
           Repo,
           "SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))",
           [@lock_key]
         ) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # The organization's own row, read under the lock — the answer for a caller
  # holding a stale struct, and the reason a repeat call spends no slot.
  defp stored(organization_id) do
    case Repo.get(Network, organization_id) do
      %{overlay_prefix: %Postgrex.INET{} = prefix} -> {:ok, prefix}
      %{overlay_prefix: nil} -> :unallocated
      nil -> {:error, :organization_not_found}
    end
  end

  # The whole walk, under the lock: reconcile, take the next index past the
  # high-water mark, spend its slot, then address the organization.
  #
  # `%Postgrex.INET{} = prefix` is load-bearing rather than decorative: it is
  # what stops a `for_index/1` error tuple — a reserved or out-of-range index —
  # from reaching `update_all` as a value to store.
  defp allocate(organization_id) do
    with :ok <- reconciled(),
         {:ok, index} <- next_index(high_water()),
         %Postgrex.INET{} = prefix <- for_index(index),
         {:ok, _slot} <- spend(index, organization_id) do
      assign(organization_id, prefix)
    end
  end

  # The one organization whose prefix `overlay_prefixes` cannot account for, if
  # there is one. The join key is the organization rather than the index, so
  # the check is an indexed lookup rather than a scan that decodes every stored
  # address: a prefix this module wrote always left a slot naming the same
  # organization, so anything without one had another writer.
  defp reconciled do
    query =
      from(organization in Network,
        left_join: slot in Slot,
        on: slot.organization_id == organization.id,
        where: not is_nil(organization.overlay_prefix) and is_nil(slot.index),
        select: organization.overlay_prefix,
        limit: 1
      )

    case Repo.one(query) do
      nil -> :ok
      prefix -> {:error, {unaccounted_for(prefix), prefix}}
    end
  end

  defp unaccounted_for(prefix) do
    case index_of(prefix) do
      {:ok, _index} -> :unregistered_prefix
      {:error, :not_an_org_prefix} -> :unrecognised_prefix
    end
  end

  # `max` rather than a row count: the skip list creates gaps, and only the
  # high-water mark keeps the walk monotone across them.
  defp high_water do
    Repo.one(from(slot in Slot, select: coalesce(max(slot.index), 0)))
  end

  defp spend(index, organization_id) do
    Repo.insert(%Slot{index: index, organization_id: organization_id})
  end

  # A guarded update: the row only takes a prefix if it still has none.
  defp assign(organization_id, prefix) do
    query =
      from(organization in Network,
        where: organization.id == ^organization_id and is_nil(organization.overlay_prefix)
      )

    case Repo.update_all(query, set: [overlay_prefix: prefix, updated_at: DateTime.utc_now()]) do
      {1, _rows} -> {:ok, prefix}
      {0, _rows} -> addressed_without_the_lock(organization_id)
    end
  end

  # We read this row as unallocated moments ago and we hold the lock, so
  # reaching here means the column was written by a writer that did not take
  # it. Hand back the address the row holds — the caller asked for the
  # organization's prefix, and it has one — and let the match fail loudly if
  # even that is untrue. The slot just spent stays spent: slots are never
  # returned.
  defp addressed_without_the_lock(organization_id) do
    %{overlay_prefix: %Postgrex.INET{} = prefix} =
      Repo.get!(Network, organization_id)

    {:ok, prefix}
  end
end
