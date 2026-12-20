defmodule Sixnet.Overlay.Policy.Compiler do
  @moduledoc """
  Pure compiler from a validated per-organization JSON ACL policy to normalized
  overlay filter edges.

  Every edge stays strictly inside the organization's `/64`: only active
  `NodeGrant`s in this organization are matched, and any port belonging to a
  gateway-only service (`site_runtime`, `vmrunner`) is subtracted from every
  non-gateway source edge so a broad `* -> *:*` policy can never expose those
  listeners.
  """

  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.ReachGrants

  @type proto :: pos_integer() | nil
  @type port_range :: {non_neg_integer(), non_neg_integer()}
  @type edge :: {String.t(), String.t(), proto(), port_range()}

  @doc """
  Compiles `parsed_policy` for one organization into `{src_cidr, dst_cidr,
  proto, {first, last}}` edges.

  Inputs:
    * `parsed_policy` — normalized map produced by `Validator.validate/2` (or `nil`).
    * `opts` — a map containing:
      * `:grants` — active `NodeGrant` structs in this organization (with `:organization` preloaded).
      * `:claims` — `%{node_id => %{user_id: uuid | nil, handle: String.t() | nil}}` for nodes in this org.
      * `:services` — `NodeService` structs in this org (used to identify gateways and gateway-only ports).
  """
  @spec compile(map() | nil, map()) :: [edge()]
  def compile(nil, _opts), do: []

  def compile(%{"acls" => acls} = policy, opts) when is_list(acls) do
    grants = Enum.filter(opts.grants, &(&1.status == :active))
    claims = Map.get(opts, :claims, %{})
    services = Map.get(opts, :services, [])

    gateway_node_ids =
      services
      |> Enum.filter(&(&1.kind == :gateway and &1.status == :approved))
      |> MapSet.new(& &1.node_id)

    gateway_only_ports =
      services
      |> Enum.filter(&(&1.status == :approved and &1.kind in ReachGrants.gateway_only_kinds()))
      |> Enum.group_by(& &1.node_id, & &1.port)
      |> Map.new(fn {node_id, ports} -> {node_id, MapSet.new(ports)} end)

    endpoints =
      Enum.map(grants, fn %NodeGrant{} = grant ->
        %Postgrex.INET{address: addr_tuple} =
          Prefix.address(grant.organization.overlay_prefix, grant.host_index)

        addr_str = addr_tuple |> :inet.ntoa() |> to_string()
        claim = Map.get(claims, grant.node_id, %{})

        %{
          node_id: grant.node_id,
          dns_label: grant.dns_label,
          addr_tuple: addr_tuple,
          cidr: "#{addr_str}/128",
          user_id: Map.get(claim, :user_id),
          handle: normalize_handle(Map.get(claim, :handle)),
          gateway?: MapSet.member?(gateway_node_ids, grant.node_id)
        }
      end)

    groups = Map.get(policy, "groups", %{})
    hosts = parse_hosts(Map.get(policy, "hosts", %{}))

    ctx = %{
      endpoints: endpoints,
      groups: groups,
      hosts: hosts,
      gateway_only_ports: gateway_only_ports
    }

    Enum.flat_map(acls, &compile_rule(&1, ctx))
  end

  def compile(_other, _opts), do: []

  @doc """
  Sorts and coalesces overlapping or adjacent `{first, last}` port ranges.
  """
  @spec merge_port_ranges([port_range()]) :: [port_range()]
  def merge_port_ranges(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {first, last}, [] ->
        [{first, last}]

      {first, last}, [{prev_first, prev_last} | rest] when first <= prev_last + 1 ->
        [{prev_first, max(prev_last, last)} | rest]

      {first, last}, acc ->
        [{first, last} | acc]
    end)
    |> Enum.reverse()
  end

  @doc """
  Subtracts a set of forbidden single ports from a list of `{first, last}`
  port ranges, splitting ranges cleanly around each forbidden port.
  """
  @spec subtract_ports([port_range()], MapSet.t(non_neg_integer())) :: [port_range()]
  def subtract_ports(ranges, forbidden) do
    if MapSet.size(forbidden) == 0 do
      ranges
    else
      forbidden_list = forbidden |> MapSet.to_list() |> Enum.sort()

      Enum.reduce(forbidden_list, ranges, fn port, acc ->
        Enum.flat_map(acc, &split_around(&1, port))
      end)
    end
  end

  defp split_around({first, last}, port) when port < first or port > last, do: [{first, last}]
  defp split_around({port, port}, port), do: []
  defp split_around({port, last}, port), do: [{port + 1, last}]
  defp split_around({first, port}, port), do: [{first, port - 1}]
  defp split_around({first, last}, port), do: [{first, port - 1}, {port + 1, last}]

  # ── Rule compilation ──────────────────────────────────────────────────────

  defp compile_rule(%{"action" => "accept", "proto" => proto, "src" => srcs, "dst" => dsts}, ctx) do
    src_endpoints = resolve_selectors(srcs, ctx)

    Enum.flat_map(dsts, fn %{"target" => target, "port_ranges" => raw_ranges} ->
      ranges = Enum.map(raw_ranges, fn [a, b] -> {a, b} end)

      if target == "autogroup:self" do
        compile_self_dst(src_endpoints, srcs, ranges, proto, ctx)
      else
        dst_endpoints = resolve_selector(target, ctx)
        emit_pairs(src_endpoints, dst_endpoints, ranges, proto, ctx)
      end
    end)
  end

  defp compile_rule(_other, _ctx), do: []

  # When `dst` is `autogroup:self`:
  #   * If `src` includes `autogroup:self`, every user's devices reach that same
  #     user's other devices.
  #   * Otherwise, for every user-owned endpoint matched by `src`, it may reach
  #     every other endpoint owned by that SAME user.
  defp compile_self_dst(src_endpoints, srcs, ranges, proto, ctx) do
    sources =
      if Enum.member?(srcs, "autogroup:self") do
        Enum.filter(ctx.endpoints, &(not is_nil(&1.user_id) and not &1.gateway?))
      else
        Enum.filter(src_endpoints, &(not is_nil(&1.user_id)))
      end

    by_user =
      ctx.endpoints
      |> Enum.filter(&(not is_nil(&1.user_id)))
      |> Enum.group_by(& &1.user_id)

    for src <- sources,
        dst <- Map.get(by_user, src.user_id, []),
        src.node_id != dst.node_id,
        range <- allowed_ranges(src, dst, ranges, ctx) do
      {src.cidr, dst.cidr, proto, range}
    end
  end

  defp emit_pairs(src_endpoints, dst_endpoints, ranges, proto, ctx) do
    for src <- src_endpoints,
        dst <- dst_endpoints,
        src.node_id != dst.node_id,
        range <- allowed_ranges(src, dst, ranges, ctx) do
      {src.cidr, dst.cidr, proto, range}
    end
  end

  defp allowed_ranges(%{gateway?: true}, _dst, ranges, _ctx), do: ranges

  defp allowed_ranges(_src, %{node_id: dst_node_id}, ranges, ctx) do
    forbidden = Map.get(ctx.gateway_only_ports, dst_node_id, MapSet.new())
    subtract_ports(ranges, forbidden)
  end

  # ── Selector resolution ───────────────────────────────────────────────────

  defp resolve_selectors(selectors, ctx) do
    selectors
    |> Enum.flat_map(&resolve_selector(&1, ctx))
    |> Enum.uniq_by(& &1.node_id)
  end

  defp resolve_selector("*", ctx) do
    Enum.reject(ctx.endpoints, & &1.gateway?)
  end

  defp resolve_selector("autogroup:member", ctx) do
    Enum.filter(ctx.endpoints, &(not is_nil(&1.user_id) and not &1.gateway?))
  end

  defp resolve_selector("autogroup:self", ctx) do
    Enum.filter(ctx.endpoints, &(not is_nil(&1.user_id) and not &1.gateway?))
  end

  defp resolve_selector("group:" <> _ = group_name, ctx) do
    members = Map.get(ctx.groups, group_name, [])
    resolve_selectors(members, ctx)
  end

  defp resolve_selector("user:" <> uuid, ctx) do
    Enum.filter(ctx.endpoints, &(&1.user_id == uuid))
  end

  defp resolve_selector(selector, ctx) do
    cond do
      Map.has_key?(ctx.hosts, selector) ->
        {net_addr, mask} = Map.fetch!(ctx.hosts, selector)
        Enum.filter(ctx.endpoints, &Validator.cidr_contains?(net_addr, mask, &1.addr_tuple))

      String.contains?(selector, ":") ->
        case Validator.parse_ipv6_cidr(selector) do
          {:ok, net_addr, mask} ->
            Enum.filter(ctx.endpoints, &Validator.cidr_contains?(net_addr, mask, &1.addr_tuple))

          {:error, _} ->
            []
        end

      true ->
        lower = String.downcase(selector)

        # Match either a user handle or a node's dns_label in this org.
        by_handle = Enum.filter(ctx.endpoints, &(&1.handle == lower))

        if by_handle != [] do
          by_handle
        else
          Enum.filter(ctx.endpoints, &(&1.dns_label == lower))
        end
    end
  end

  defp parse_hosts(hosts) do
    Enum.reduce(hosts, %{}, fn {name, cidr}, acc ->
      case Validator.parse_ipv6_cidr(cidr) do
        {:ok, addr, mask} -> Map.put(acc, name, {addr, mask})
        {:error, _} -> acc
      end
    end)
  end

  defp normalize_handle(nil), do: nil
  defp normalize_handle(h) when is_binary(h), do: h |> String.trim() |> String.downcase()
end
