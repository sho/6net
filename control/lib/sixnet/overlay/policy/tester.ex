defmodule Sixnet.Overlay.Policy.Tester do
  @moduledoc """
  Evaluates the inline `tests` block of a validated network ACL policy.

  Runs against live organization grants AND synthesises ephemeral endpoints for
  users, `tag:*` selectors, `hosts` aliases, device names, or IPv6 literals
  named in a test that do not yet have an enrolled device. A `link:` target is
  answered by the devices the link brings, and is given none.

  A test is a question about one source: does a rule open this port from one of
  its addresses to one of a target's. It is asked of the rules, and no edge is
  built to answer it (`Sixnet.Overlay.Policy.Compiler.opened_from/4`). What
  comes back is the ports that are open at each address the test's targets
  name, and each target is answered from those. The addresses are the strings
  an edge is written with: both are made from the same places, the devices a
  test synthesises among them, by the same call. The compiler reads the policy
  and the places once a run (`prepare/2`), and is asked once a test, since a
  test's synthesised devices are its own. What a test costs grows with the
  selectors of the rules on its ports and the devices there are, not with the
  pairs of devices, whatever its source names.

  A device synthesised for the source is found by every target that covers
  it, as the source. One synthesised for a target is found by no other target,
  so a target is answered as it would be alone in the test, with two
  exceptions. Two targets that come to one address, at least one of them by a
  synthesised device, share an answer: it is asked by address, so an edge to
  either answers both. And every synthesised device is in the test's one
  compile, so a rule that names one by its label or its address is resolved
  among them all.

  A person is one person by either name: a device synthesised for a member's
  `user:<id>` carries their handle, as one synthesised for the handle carries
  their id, and a rule that names them either way opens it.

  No device is synthesised in the place of one that is there by a link. A
  policy opens nothing at such a device but by a `link:` rule, within what the
  other side exports, and nothing from it. So its address, a `hosts` alias of
  that address and its own name there are answered as the device itself is: by
  what is opened at it, and that is nothing once its place has ended. An
  ended place keeps its address and its name, and neither is another device's,
  so they stay that device's then. A place that becomes the device's own, as its
  person joins, is a device of the organization's own from then on, under its own
  name. A range names none of these devices, in a test as in a rule: one that no
  other device is in is given a device at an address in it that no link's device
  has, and none if there is no such address.

  Nor is one synthesised in the place of a device whose claim has lapsed
  (`Sixnet.Overlay.ClaimExpiry`). The device keeps its address and its name for
  the renewal, and nothing is opened at it until then, so a test that names it
  by either is answered so. A tag or a person whose devices have all lapsed is
  given a device as one that has none is.

  ## The time a run has

  A run has eight seconds (`budget_ms/0`). What it costs grows with the tests,
  their targets, the rules and the devices. The time is counted from when the
  policy starts to be read (`:started_at`). A save runs it before it takes the
  organization's policy lock (`Sixnet.Overlay.Policies.set/4`), so nobody waits
  for it but whoever asked, and none of it is spent waiting for that lock.

  Whoever sent the policy has to be there still when the answer comes. 6net's
  sign-in service waits ten seconds for it, so eight leaves two for the rest of
  the call (`Sixnet.Overlay.PolicyTestsTimeTest` holds the two together).

  The clock is asked wherever a run's work is repeated: before each test, each
  look-up of a selector among the devices, a test's or a rule's, each range of
  ports a rule asks for, each destination it opens, and each target's answer.
  So a run goes over by one of those and no more, or by the one reading of the
  network's places it starts with. Each is one look at every device, whatever
  the policy holds and whatever a test's source names
  (`Sixnet.Overlay.PolicyWithoutEdgesTest`). A run that has finished is
  answered as it came out, however long it took. One that has not says how many
  of its tests did, and nothing of those: neither that they passed nor what
  failed. It is a limit on time and finds no fault in the policy, which may
  finish when the machine has less to do.

  All of it is done in the process that asked, so nothing is left running once
  it has answered.
  """

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix

  @type diagnostic :: %{path: String.t(), message: String.t(), code: String.t()}

  @budget_ms 8_000

  @doc "How long the tests of one policy may run, in milliseconds."
  @spec budget_ms() :: pos_integer()
  def budget_ms, do: @budget_ms

  @doc "What tells the time where a caller hands in nothing that does."
  @spec clock() :: integer()
  def clock, do: System.monotonic_time(:millisecond)

  @doc """
  Runs every entry in `parsed_policy["tests"]`.

  `opts` are `Sixnet.Overlay.Policy.Compiler.prepare/2`'s, where a grant that is
  not active is a place whose claim has lapsed, and with them:
    * `:subjects_by_handle` — `%{lowercased_handle => subject}` for live members.
    * `:link_places` — the `:host_index` and `:dns_label` of every place a link
      has made here, those that have ended among them.
    * `:clock` — what tells the time, in milliseconds: a function of no
      arguments. The monotonic clock unless one is given.
    * `:started_at` — when the policy started to be read, by that clock. Now
      unless it is given.

  Returns `{:ok, passed_count}` or `{:error, [diagnostic]}`. Tests that did not
  finish in `budget_ms/0` are one diagnostic, at `$.tests`.
  """
  @spec run(map(), Network.t(), map()) :: {:ok, non_neg_integer()} | {:error, [diagnostic()]}
  def run(%{"tests" => []}, _network, _opts), do: {:ok, 0}

  def run(%{"tests" => tests} = policy, %Network{} = network, opts) when is_list(tests) do
    clock = Map.get(opts, :clock, &clock/0)
    ends_at = Map.get_lazy(opts, :started_at, clock) + @budget_ms
    in_time! = fn -> if clock.() >= ends_at, do: throw(:out_of_time) end

    places = places(policy, network, opts)
    prepared = Compiler.prepare(policy, opts)

    tests
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {_test, finished} = test, {:ok, failures} ->
      case run_one(test, prepared, places, in_time!) do
        {:ok, failed} -> {:cont, {:ok, [failed | failures]}}
        :out_of_time -> {:halt, {:out_of_time, finished}}
      end
    end)
    |> case do
      {:ok, failures} -> verdict(failures |> Enum.reverse() |> Enum.concat(), length(tests))
      {:out_of_time, finished} -> {:error, [out_of_time(finished, length(tests))]}
    end
  end

  def run(_policy, _network, _opts), do: {:ok, 0}

  defp verdict([], count), do: {:ok, count}
  defp verdict(failures, _count), do: {:error, failures}

  # How long a run takes hangs on what else the machine is doing, so this
  # finds no fault in the document.
  defp out_of_time(finished, count) do
    %{
      path: "$.tests",
      code: "tests_out_of_time",
      message:
        "the tests did not finish in the #{div(@budget_ms, 1000)} seconds they are given: " <>
          "#{finished} of #{count} did. This is a limit on time, not a fault found in the policy. " <>
          "Fewer tests, or fewer targets in a test, finish sooner. The same policy may also be " <>
          "sent again, and may finish when the server is less busy"
    }
  end

  # One test's failures, or that the time ran out before it had them all.
  defp run_one(test, prepared, places, in_time!) do
    in_time!.()
    {:ok, failures(test, prepared, places, in_time!)}
  catch
    :throw, :out_of_time -> :out_of_time
  end

  defp failures(
         {%{"src" => src_sel, "proto" => proto, "accept" => accepts, "deny" => denies}, idx},
         prepared,
         places,
         in_time!
       ) do
    {made, src_cidrs, target_map} =
      augment_for_test(src_sel, accepts ++ denies, places, in_time!)

    # What the source is opened at each address a target names, by the strings
    # an edge is written with.
    opened =
      Compiler.opened_from(
        prepared,
        made,
        %{
          from: MapSet.new(src_cidrs),
          to: addresses(target_map, in_time!),
          proto: proto,
          ports: Enum.map(accepts ++ denies, & &1["port"])
        },
        in_time!
      )

    open = open_by_target(opened, target_map, in_time!)

    accept_failures =
      Enum.flat_map(accepts, fn %{"raw" => raw, "target" => target, "port" => port} ->
        in_time!.()

        if open?(open, target, port) do
          []
        else
          [
            %{
              path: "$.tests[#{idx}].accept",
              code: "test_failed",
              message:
                "expected #{shown(src_sel)} -> #{raw} (proto #{proto}) to be accepted, but it was denied"
            }
          ]
        end
      end)

    deny_failures =
      Enum.flat_map(denies, fn %{"raw" => raw, "target" => target, "port" => port} ->
        in_time!.()

        if open?(open, target, port) do
          [
            %{
              path: "$.tests[#{idx}].deny",
              code: "test_failed",
              message:
                "expected #{shown(src_sel)} -> #{raw} (proto #{proto}) to be denied, but it was accepted"
            }
          ]
        else
          []
        end
      end)

    accept_failures ++ deny_failures
  end

  # A test says its source again with every target that failed, so one that is
  # longer than any name is not said whole.
  defp shown(selector) when byte_size(selector) <= 200, do: selector
  defp shown(selector), do: String.slice(selector, 0, 100) <> "…"

  # Every address a target names, once.
  defp addresses(target_map, in_time!) do
    for {_target, cidrs} <- target_map, reduce: MapSet.new() do
      addresses ->
        in_time!.()
        Enum.into(cidrs, addresses)
    end
  end

  # The ports open at any of the addresses each target names. Many addresses
  # are opened the same ports, so each opening is read once for a target
  # however many of its addresses have it.
  defp open_by_target(opened, target_map, in_time!) do
    by_number = opened |> Enum.with_index() |> Map.new(fn {{ranges, _at}, n} -> {n, ranges} end)

    numbers =
      for {{_ranges, at}, n} <- Enum.with_index(opened), cidr <- at, into: %{}, do: {cidr, n}

    Map.new(target_map, fn {target, cidrs} ->
      in_time!.()

      ranges =
        for n <- cidrs |> Enum.map(&numbers[&1]) |> Enum.uniq(), n != nil, reduce: [] do
          ranges ->
            in_time!.()
            Compiler.merge_port_ranges(by_number[n] ++ ranges)
        end

      {target, ranges}
    end)
  end

  defp open?(open, target, port),
    do: open |> Map.fetch!(target) |> Enum.any?(fn {first, last} -> port in first..last//1 end)

  # What every test starts from: the organization's places, each as a test's
  # selectors read it. It is the same for every test of a run, so it is made
  # once. A test adds the devices it synthesises to its own copy, and no test
  # sees another's. `made` is those devices, as the compiler takes them.
  defp places(policy, network, opts) do
    {grants, lapsed} = Enum.split_with(opts.grants, &(&1.status == :active))
    claims = Map.get(opts, :claims, %{})
    links_by_id = Map.get(opts, :links_by_id, %{})

    # The places whose address and name are never a synthesised device's.
    kept = Enum.filter(grants, & &1.link_id) ++ Map.get(opts, :link_places, []) ++ lapsed

    %{
      made: %{grants: [], claims: %{}},
      endpoints: Enum.map(grants, &endpoint(&1, claims, links_by_id)),
      links_by_id: links_by_id,
      used_indices: MapSet.new(grants, & &1.host_index),
      kept_indices: MapSet.new(kept, & &1.host_index),
      kept_names: Map.new(kept, &{&1.dns_label, &1.host_index}),
      next_synthetic: 0xFFFF_0000,
      hosts: Map.get(policy, "hosts", %{}),
      subjects_by_handle: Map.get(opts, :subjects_by_handle, %{}),
      network: network
    }
  end

  defp augment_for_test(src_sel, targets, state, in_time!) do
    {src_cidrs, state} = ensure_endpoint(src_sel, :src, state)

    # Every target is looked up among the places and what was made for the
    # source: no target finds a device made for another. The device is still
    # one of the test's, and is compiled with the rest, so a rule that names a
    # made device by its label or its address is resolved among them all.
    {target_map, state} =
      targets
      |> Enum.map(& &1["target"])
      |> Enum.uniq()
      |> Enum.reduce({%{}, state}, fn target, {map, st} ->
        in_time!.()
        {cidrs, st} = ensure_endpoint(target, {:dst, src_sel, src_cidrs}, st)
        {Map.put(map, target, cidrs), %{st | endpoints: state.endpoints}}
      end)

    {state.made, src_cidrs, target_map}
  end

  defp ensure_endpoint(selector, role, state) do
    existing = matching_cidrs(selector, state)

    cond do
      match?({:dst, ^selector, [_single]}, role) and
          (user_selector?(selector, state) or String.starts_with?(selector, "tag:")) ->
        {cidr, state} = add_synthetic_for_selector(selector, state)
        {[cidr], state}

      existing != [] ->
        {existing, state}

      true ->
        {cidr, state} = add_synthetic_for_selector(selector, state)
        {if(cidr, do: [cidr], else: []), state}
    end
  end

  defp user_selector?("user:" <> _, _state), do: true

  defp user_selector?(selector, state) do
    not Map.has_key?(state.hosts, selector) and not String.contains?(selector, ":") and
      (Map.has_key?(state.subjects_by_handle, String.downcase(selector)) or
         String.contains?(selector, "@"))
  end

  defp matching_cidrs(selector, state) do
    endpoints = state.endpoints
    hosts = state.hosts

    local = Enum.filter(endpoints, &is_nil(&1.link_id))

    cond do
      String.starts_with?(selector, "user:") ->
        uuid = String.trim_leading(selector, "user:")
        local |> Enum.filter(&(&1.user_id == uuid)) |> Enum.map(& &1.cidr)

      String.starts_with?(selector, "tag:") ->
        local |> Enum.filter(&MapSet.member?(&1.tags, selector)) |> Enum.map(& &1.cidr)

      String.starts_with?(selector, "link:") ->
        case Validator.parse_link_selector(selector) do
          {:ok, slug, "*"} ->
            endpoints |> Enum.filter(&(&1.link_provider_slug == slug)) |> Enum.map(& &1.cidr)

          {:ok, slug, label} ->
            endpoints
            |> Enum.filter(&(&1.link_provider_slug == slug and &1.link_source_label == label))
            |> Enum.map(& &1.cidr)

          :error ->
            []
        end

      Map.has_key?(hosts, selector) ->
        {:ok, net_addr, mask} = Validator.parse_ipv6_cidr(Map.fetch!(hosts, selector))

        inside(local, Validator.cidr_range(net_addr, mask))

      String.contains?(selector, ":") ->
        case Validator.parse_ipv6_cidr(selector) do
          {:ok, net_addr, mask} ->
            inside(local, Validator.cidr_range(net_addr, mask))

          {:error, _} ->
            []
        end

      true ->
        lower = String.downcase(selector)
        by_handle = Enum.filter(local, &(&1.handle == lower))

        matched =
          if by_handle != [], do: by_handle, else: Enum.filter(local, &(&1.dns_label == lower))

        Enum.map(matched, & &1.cidr)
    end
  end

  # The addresses in a prefix, as an edge writes them.
  defp inside(endpoints, {first, last}) do
    for %{address: address, cidr: cidr} <- endpoints,
        address >= first and address <= last,
        do: cidr
  end

  # A place as a test's selectors read it: its address as an edge writes it
  # and as a number, whose it is, its tags, and the link that brought it.
  defp endpoint(%NodeGrant{} = grant, claims, links_by_id) do
    %Postgrex.INET{address: addr_tuple} =
      Prefix.address(grant.organization.overlay_prefix, grant.host_index)

    claim = Map.get(claims, grant.node_id, %{})
    link_info = grant.link_id && Map.get(links_by_id, grant.link_id)
    provider_slug = link_info && link_info.provider_slug

    source_label = provider_slug && NodeGrant.source_label(grant, provider_slug)

    %{
      dns_label: grant.dns_label,
      address: Validator.address_number(addr_tuple),
      cidr: "#{:inet.ntoa(addr_tuple)}/128",
      user_id: if(is_nil(grant.link_id), do: Map.get(claim, :user_id), else: nil),
      handle:
        if(is_nil(grant.link_id),
          do: claim[:handle] && String.downcase(claim[:handle]),
          else: nil
        ),
      # No tag names a link's place in any case; its tags are asked for as
      # everywhere else.
      tags: MapSet.new(NodeGrant.tags(grant)),
      link_id: grant.link_id,
      link_provider_slug: provider_slug,
      link_source_label: source_label
    }
  end

  defp add_synthetic_for_selector(selector, state) do
    cond do
      String.starts_with?(selector, "user:") ->
        uuid = String.trim_leading(selector, "user:")

        add_synthetic_grant(
          %{user_id: uuid, handle: handle_of(uuid, state), dns_label: "syn-u", tags: []},
          nil,
          state
        )

      String.starts_with?(selector, "tag:") ->
        add_synthetic_grant(
          %{user_id: nil, handle: nil, dns_label: "syn-tag", tags: [selector]},
          nil,
          state
        )

      String.starts_with?(selector, "link:") ->
        # A test targeting a link that isn't currently live/exported has no live
        # provider ceiling; leave unmatched so accept fails honestly unless linked.
        {nil, state}

      Map.has_key?(state.hosts, selector) ->
        cidr_str = Map.fetch!(state.hosts, selector)
        add_synthetic_for_cidr(cidr_str, selector, state)

      String.contains?(selector, ":") ->
        add_synthetic_for_cidr(selector, "syn-ip", state)

      true ->
        lower = String.downcase(selector)

        case Map.get(state.subjects_by_handle, lower) do
          %{id: user_id} ->
            add_synthetic_grant(
              %{user_id: user_id, handle: lower, dns_label: "syn-u", tags: []},
              nil,
              state
            )

          nil ->
            add_synthetic_for_name(lower, state)
        end
    end
  end

  # A member's handle, by their id: `nil` for a person with none, and for an id
  # that is no member's.
  defp handle_of(uuid, state) do
    Enum.find_value(state.subjects_by_handle, fn {handle, %{id: id}} -> id == uuid && handle end)
  end

  # A name that is no member's and no device's of the organization's own.
  defp add_synthetic_for_name(name, state) do
    case state.kept_names do
      %{^name => host_index} ->
        {kept_cidr(host_index, state), state}

      _no_device ->
        add_synthetic_grant(
          %{user_id: deterministic_uuid(name), handle: name, dns_label: name, tags: []},
          nil,
          state
        )
    end
  end

  defp add_synthetic_for_cidr(cidr_str, label, state) do
    with {:ok, addr_tuple, mask} <- Validator.parse_ipv6_cidr(cidr_str),
         {:ok, _prefix, first} <-
           Prefix.locate(%Postgrex.INET{address: first_in(addr_tuple, mask), netmask: 128}) do
      free = Enum.find(first..last_in(first, mask), &(&1 not in state.kept_indices))

      cond do
        free ->
          add_synthetic_grant(
            %{user_id: nil, handle: nil, dns_label: label, tags: []},
            free,
            state
          )

        mask == 128 ->
          {kept_cidr(first, state), state}

        true ->
          {nil, state}
      end
    else
      {:error, _} -> {nil, state}
    end
  end

  # The first address of a range that a device could have. Host index 0 is
  # nobody's, so a range that starts at the organization's own prefix starts
  # at 1.
  defp first_in({_, _, _, _, _, _, 0, 0} = address, mask) when mask < 128,
    do: put_elem(address, 7, 1)

  defp first_in(address, _mask), do: address

  # The last host index of the range `mask` long that `index` is in.
  defp last_in(index, mask) do
    size = Integer.pow(2, 128 - mask)
    min(index - rem(index, size) + size - 1, Prefix.max_host_index())
  end

  # The address of a place that is kept for its device, as an edge writes it.
  defp kept_cidr(host_index, state) do
    %Postgrex.INET{address: address} = Prefix.address(state.network.overlay_prefix, host_index)
    "#{:inet.ntoa(address)}/128"
  end

  defp add_synthetic_grant(claim_info, forced_index, state) do
    {host_index, used, next_syn} =
      case forced_index do
        idx when is_integer(idx) and idx > 0 ->
          {idx, MapSet.put(state.used_indices, idx), state.next_synthetic}

        nil ->
          idx = find_free_index(state.next_synthetic, state.used_indices)
          {idx, MapSet.put(state.used_indices, idx), idx + 1}
      end

    node_id = UUIDv7.generate()

    grant = %NodeGrant{
      id: UUIDv7.generate(),
      node_id: node_id,
      organization_id: state.network.id,
      organization: state.network,
      host_index: host_index,
      dns_label: claim_info.dns_label,
      tags: claim_info.tags || [],
      status: :active
    }

    claims =
      if claim_info.user_id || claim_info.handle do
        Map.put(state.made.claims, node_id, %{
          user_id: claim_info.user_id,
          handle: claim_info.handle
        })
      else
        state.made.claims
      end

    # The new device is read as the places are, with the claim just made for
    # it, and stands ahead of them as its grant does.
    endpoint = endpoint(grant, claims, state.links_by_id)

    new_state = %{
      state
      | made: %{grants: [grant | state.made.grants], claims: claims},
        endpoints: [endpoint | state.endpoints],
        used_indices: used,
        next_synthetic: next_syn
    }

    {endpoint.cidr, new_state}
  end

  defp find_free_index(idx, used) do
    if MapSet.member?(used, idx), do: find_free_index(idx + 1, used), else: idx
  end

  defp deterministic_uuid(name) do
    <<a::32, b::16, c::16, d::16, e::48, _rest::binary>> =
      :crypto.hash(:sha256, "6net:test:" <> name)

    Enum.join(
      [hex(a, 8), hex(b, 4), hex(c, 4), hex(d, 4), hex(e, 12)],
      "-"
    )
  end

  defp hex(int, width) do
    int
    |> Integer.to_string(16)
    |> String.downcase()
    |> String.pad_leading(width, "0")
  end
end
