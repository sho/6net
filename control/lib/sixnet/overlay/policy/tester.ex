defmodule Sixnet.Overlay.Policy.Tester do
  @moduledoc """
  Evaluates the inline `tests` block of a validated network ACL policy.

  Runs against live organization grants AND synthesises ephemeral endpoints for
  users, `tag:*` selectors, `hosts` aliases, `link:` targets, or IPv6 literals
  named in a test that do not yet have an enrolled device.

  A test is a question about one source: is there an edge from one of its
  addresses to one of a target's, on this port. So each test's compile is
  asked for the edges at its source's addresses and no other
  (`Sixnet.Overlay.Policy.Compiler.compile/2`, `:touching`). The addresses are
  the strings an edge is written with: both are made from the same places,
  the devices a test synthesises among them, by the same call. A test's
  compile is its own because its synthesised devices are its own, and what it
  costs grows with the devices there are, not with the pairs of them.
  """

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix

  @type diagnostic :: %{path: String.t(), message: String.t()}

  @doc """
  Runs every entry in `parsed_policy["tests"]`.

  Returns `{:ok, passed_count}` or `{:error, [diagnostic]}`.
  """
  @spec run(map(), Network.t(), map()) :: {:ok, non_neg_integer()} | {:error, [diagnostic()]}
  def run(%{"tests" => []}, _network, _opts), do: {:ok, 0}

  def run(%{"tests" => tests} = policy, %Network{} = network, opts) when is_list(tests) do
    failures =
      tests
      |> Enum.with_index()
      |> Enum.flat_map(&run_one(&1, policy, network, opts))

    if failures == [] do
      {:ok, length(tests)}
    else
      {:error, failures}
    end
  end

  def run(_policy, _network, _opts), do: {:ok, 0}

  defp run_one(
         {%{"src" => src_sel, "proto" => proto, "accept" => accepts, "deny" => denies}, idx},
         policy,
         network,
         opts
       ) do
    {aug_opts, src_cidrs, target_map} =
      augment_for_test(src_sel, accepts ++ denies, policy, network, opts)

    # `allowed?/5` reads the edges whose source is one of `src_cidrs`, by the
    # same string, and no other edge: those are the ones built.
    edges = Compiler.compile(policy, Map.put(aug_opts, :touching, MapSet.new(src_cidrs)))

    accept_failures =
      Enum.flat_map(accepts, fn %{"raw" => raw, "target" => target, "port" => port} ->
        dst_cidrs = Map.fetch!(target_map, target)

        if src_cidrs != [] and dst_cidrs != [] and
             allowed?(edges, src_cidrs, dst_cidrs, proto, port) do
          []
        else
          [
            %{
              path: "$.tests[#{idx}].accept",
              message:
                "expected #{src_sel} -> #{raw} (proto #{proto}) to be accepted, but it was denied"
            }
          ]
        end
      end)

    deny_failures =
      Enum.flat_map(denies, fn %{"raw" => raw, "target" => target, "port" => port} ->
        dst_cidrs = Map.fetch!(target_map, target)

        if src_cidrs != [] and dst_cidrs != [] and
             allowed?(edges, src_cidrs, dst_cidrs, proto, port) do
          [
            %{
              path: "$.tests[#{idx}].deny",
              message:
                "expected #{src_sel} -> #{raw} (proto #{proto}) to be denied, but it was accepted"
            }
          ]
        else
          []
        end
      end)

    accept_failures ++ deny_failures
  end

  defp allowed?(edges, src_cidrs, dst_cidrs, proto, port) do
    src_set = MapSet.new(src_cidrs)
    dst_set = MapSet.new(dst_cidrs)

    Enum.any?(edges, fn {e_src, e_dst, e_proto, {first, last}} ->
      MapSet.member?(src_set, e_src) and
        MapSet.member?(dst_set, e_dst) and
        proto_matches?(e_proto, proto) and
        port >= first and port <= last
    end)
  end

  defp proto_matches?(nil, proto), do: proto in [6, 17, 58]
  defp proto_matches?(e_proto, proto), do: e_proto == proto

  defp augment_for_test(src_sel, targets, policy, network, opts) do
    base_grants = Enum.filter(opts.grants, &(&1.status == :active))
    base_claims = Map.get(opts, :claims, %{})
    subjects_by_handle = Map.get(opts, :subjects_by_handle, %{})
    links_by_id = Map.get(opts, :links_by_id, %{})
    link_ceilings = Map.get(opts, :link_ceilings, %{})
    hosts = Map.get(policy, "hosts", %{})

    used_indices = MapSet.new(base_grants, & &1.host_index)

    state = %{
      grants: base_grants,
      claims: base_claims,
      links_by_id: links_by_id,
      link_ceilings: link_ceilings,
      used_indices: used_indices,
      next_synthetic: 0xFFFF_0000,
      hosts: hosts,
      subjects_by_handle: subjects_by_handle,
      network: network
    }

    {src_cidrs, state} = ensure_endpoint(src_sel, :src, state)

    {target_map, state} =
      targets
      |> Enum.map(& &1["target"])
      |> Enum.uniq()
      |> Enum.reduce({%{}, state}, fn target, {map, st} ->
        {cidrs, st} = ensure_endpoint(target, {:dst, src_sel, src_cidrs}, st)
        {Map.put(map, target, cidrs), st}
      end)

    aug_opts =
      opts
      |> Map.put(:grants, state.grants)
      |> Map.put(:claims, state.claims)
      |> Map.put(:links_by_id, state.links_by_id)
      |> Map.put(:link_ceilings, state.link_ceilings)

    {aug_opts, src_cidrs, target_map}
  end

  defp ensure_endpoint(selector, role, state) do
    existing = matching_cidrs(selector, state)

    cond do
      match?({:dst, ^selector, [_single]}, role) and length(existing) == 1 and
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
    grants = state.grants
    claims = state.claims
    hosts = state.hosts
    links_by_id = state.links_by_id

    endpoints =
      Enum.map(grants, fn grant ->
        %Postgrex.INET{address: addr_tuple} =
          Prefix.address(grant.organization.overlay_prefix, grant.host_index)

        claim = Map.get(claims, grant.node_id, %{})
        link_info = grant.link_id && Map.get(links_by_id, grant.link_id)
        provider_slug = link_info && link_info.provider_slug

        source_label =
          if provider_slug,
            do: String.trim_trailing(grant.dns_label, "." <> provider_slug),
            else: nil

        %{
          dns_label: grant.dns_label,
          addr_tuple: addr_tuple,
          cidr: "#{:inet.ntoa(addr_tuple)}/128",
          user_id: if(is_nil(grant.link_id), do: Map.get(claim, :user_id), else: nil),
          handle:
            if(is_nil(grant.link_id),
              do: claim[:handle] && String.downcase(claim[:handle]),
              else: nil
            ),
          tags: MapSet.new(grant.tags || []),
          link_id: grant.link_id,
          link_provider_slug: provider_slug,
          link_source_label: source_label
        }
      end)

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

        local
        |> Enum.filter(&Validator.cidr_contains?(net_addr, mask, &1.addr_tuple))
        |> Enum.map(& &1.cidr)

      String.contains?(selector, ":") ->
        case Validator.parse_ipv6_cidr(selector) do
          {:ok, net_addr, mask} ->
            local
            |> Enum.filter(&Validator.cidr_contains?(net_addr, mask, &1.addr_tuple))
            |> Enum.map(& &1.cidr)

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

  defp add_synthetic_for_selector(selector, state) do
    cond do
      String.starts_with?(selector, "user:") ->
        uuid = String.trim_leading(selector, "user:")

        add_synthetic_grant(
          %{user_id: uuid, handle: nil, dns_label: "syn-u", tags: []},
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
            syn_user_id = deterministic_uuid(lower)

            add_synthetic_grant(
              %{user_id: syn_user_id, handle: lower, dns_label: lower, tags: []},
              nil,
              state
            )
        end
    end
  end

  defp add_synthetic_for_cidr(cidr_str, label, state) do
    case Validator.parse_ipv6_cidr(cidr_str) do
      {:ok, addr_tuple, _mask} ->
        case Prefix.locate(%Postgrex.INET{address: addr_tuple, netmask: 128}) do
          {:ok, _prefix, host_index} ->
            add_synthetic_grant(
              %{user_id: nil, handle: nil, dns_label: label, tags: []},
              host_index,
              state
            )

          {:error, _} ->
            {nil, state}
        end

      {:error, _} ->
        {nil, state}
    end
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

    %Postgrex.INET{address: addr_tuple} =
      Prefix.address(state.network.overlay_prefix, host_index)

    cidr = "#{:inet.ntoa(addr_tuple)}/128"

    claims =
      if claim_info.user_id || claim_info.handle do
        Map.put(state.claims, node_id, %{user_id: claim_info.user_id, handle: claim_info.handle})
      else
        state.claims
      end

    new_state = %{
      state
      | grants: [grant | state.grants],
        claims: claims,
        used_indices: used,
        next_synthetic: next_syn
    }

    {cidr, new_state}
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
