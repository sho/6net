defmodule Sixnet.Overlay.Policy.Validator do
  @moduledoc """
  Pure schema and semantic validator for a parsed Tailscale-style network ACL
  policy, scoped to one organization's `/64` prefix.

  Supports both classic `acls` and modern `grants` (`src`, `dst`, `ip`),
  orthogonal org-scoped `tagOwners`/`tag:*`, bilateral provider `exports`,
  consumer `link:<provider-slug>/<label|*>`, and inline `tests`.

  Unknown top-level keys and unknown rule keys are rejected (fail-closed).
  """

  import Bitwise

  @allowed_top_keys ~w(groups hosts tagOwners acls grants exports tests)
  @allowed_acl_keys ~w(action proto src dst)
  @allowed_grant_keys ~w(src dst ip)
  @allowed_export_keys ~w(to dst ip)
  @allowed_test_keys ~w(src proto accept deny)

  @max_groups 256
  @max_hosts 1_000
  @max_tags 256
  @max_acls 1_000
  @max_grants 1_000
  @max_exports 256
  @max_tests 256

  @group_name_re ~r/\Agroup:[a-z0-9][a-z0-9._-]{0,62}\z/
  @tag_name_re ~r/\Atag:[a-z0-9][a-z0-9._-]{0,62}\z/
  @host_name_re ~r/\A[a-z0-9][a-z0-9._-]{0,62}\z/
  @slug_re ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/
  @link_selector_re ~r/\Alink:([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)\/(\*|[a-z0-9-]+(?:\.[a-z0-9-]+)*)\z/
  @reserved_host_prefixes ~w(group: tag: autogroup: user: service: link:)

  @named_protos %{
    "tcp" => 6,
    "udp" => 17,
    "icmp" => 58,
    "icmpv6" => 58,
    "sctp" => 132
  }

  # Protocols that do not carry TCP/UDP-style L4 ports: port spec must be "*".
  @portless_protos [1, 58]

  @type diagnostic :: %{path: String.t(), message: String.t()}

  @doc "Named IP protocol numbers accepted in policy rules and tests."
  @spec named_protos() :: %{String.t() => pos_integer()}
  def named_protos, do: @named_protos

  @doc "Regex for a valid org-scoped tag name (`tag:<name>`)."
  @spec valid_tag?(term()) :: boolean()
  def valid_tag?(tag) when is_binary(tag), do: Regex.match?(@tag_name_re, tag)
  def valid_tag?(_), do: false

  @doc "Parses `link:<provider-slug>/<target>` into `{:ok, provider_slug, target}` or `:error`."
  @spec parse_link_selector(String.t()) :: {:ok, String.t(), String.t()} | :error
  def parse_link_selector(str) when is_binary(str) do
    case Regex.run(@link_selector_re, str) do
      [_all, slug, target] -> {:ok, slug, target}
      nil -> :error
    end
  end

  @doc """
  Validates a decoded policy map against the organization's `/64` prefix.

  Returns `{:ok, normalized_policy}` or `{:error, [diagnostic]}`.
  """
  @spec validate(map(), Postgrex.INET.t()) :: {:ok, map()} | {:error, [diagnostic()]}
  def validate(%{} = policy, %Postgrex.INET{netmask: 64} = org_prefix) do
    unknown_errs = check_allowed_keys(policy, @allowed_top_keys, "$")

    {groups, group_errs} = validate_groups(Map.get(policy, "groups"))
    {hosts, host_errs} = validate_hosts(Map.get(policy, "hosts"), org_prefix)

    group_names = MapSet.new(Map.keys(groups))
    {tag_owners, tag_errs} = validate_tag_owners(Map.get(policy, "tagOwners"), group_names)

    ctx = %{
      org_prefix: org_prefix,
      group_names: group_names,
      host_names: MapSet.new(Map.keys(hosts)),
      tag_names: MapSet.new(Map.keys(tag_owners))
    }

    {acls, acl_errs} = validate_acls(Map.get(policy, "acls"), ctx)
    {grants, grant_errs} = validate_grants(Map.get(policy, "grants"), ctx)
    {exports, export_errs} = validate_exports(Map.get(policy, "exports"), ctx)
    {tests, test_errs} = validate_tests(Map.get(policy, "tests"), ctx)

    errors =
      unknown_errs ++
        group_errs ++
        host_errs ++ tag_errs ++ acl_errs ++ grant_errs ++ export_errs ++ test_errs

    if errors == [] do
      {:ok,
       %{
         "groups" => groups,
         "hosts" => hosts,
         "tagOwners" => tag_owners,
         "acls" => acls,
         "grants" => grants,
         "exports" => exports,
         "tests" => tests
       }}
    else
      {:error, errors}
    end
  end

  # ── Top-level sections: groups, hosts, tagOwners ──────────────────────────

  defp validate_groups(nil), do: {%{}, []}

  defp validate_groups(%{} = groups) when map_size(groups) > @max_groups do
    {%{}, [%{path: "$.groups", message: "at most #{@max_groups} groups are allowed"}]}
  end

  defp validate_groups(%{} = groups) do
    Enum.reduce(groups, {%{}, []}, fn {name, members}, {acc, errs} ->
      path = "$.groups.#{name}"

      name_errs =
        if is_binary(name) and Regex.match?(@group_name_re, name) do
          []
        else
          [
            %{
              path: path,
              message: "group name must match group:<name> (lowercase alphanumeric, ., _, -)"
            }
          ]
        end

      {norm_members, member_errs} = validate_group_members(members, path)

      if name_errs == [] and member_errs == [] do
        {Map.put(acc, name, norm_members), errs}
      else
        {acc, errs ++ name_errs ++ member_errs}
      end
    end)
  end

  defp validate_groups(_other),
    do: {%{}, [%{path: "$.groups", message: "groups must be a JSON object"}]}

  defp validate_group_members(members, path) when is_list(members) do
    members
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {member, idx}, {acc, errs} ->
      mpath = "#{path}[#{idx}]"

      cond do
        not is_binary(member) or String.trim(member) == "" ->
          {acc, errs ++ [%{path: mpath, message: "group member must be a non-empty string"}]}

        String.starts_with?(member, "group:") ->
          {acc, errs ++ [%{path: mpath, message: "nested groups are not supported"}]}

        String.starts_with?(member, "autogroup:") or String.starts_with?(member, "tag:") or
            String.starts_with?(member, "link:") ->
          {acc, errs ++ [%{path: mpath, message: "group members must be user identifiers"}]}

        true ->
          {acc ++ [String.trim(member)], errs}
      end
    end)
  end

  defp validate_group_members(_other, path),
    do: {[], [%{path: path, message: "group value must be a list of user identifiers"}]}

  defp validate_hosts(nil, _org_prefix), do: {%{}, []}

  defp validate_hosts(%{} = hosts, _org_prefix) when map_size(hosts) > @max_hosts do
    {%{}, [%{path: "$.hosts", message: "at most #{@max_hosts} hosts are allowed"}]}
  end

  defp validate_hosts(%{} = hosts, org_prefix) do
    Enum.reduce(hosts, {%{}, []}, fn {name, addr}, {acc, errs} ->
      path = "$.hosts.#{name}"

      name_errs =
        cond do
          not is_binary(name) or not Regex.match?(@host_name_re, name) ->
            [%{path: path, message: "host name must be lowercase alphanumeric with ., _, or -"}]

          Enum.any?(@reserved_host_prefixes, &String.starts_with?(name, &1)) ->
            [%{path: path, message: "host name may not use a reserved prefix"}]

          true ->
            []
        end

      addr_res = parse_org_cidr(addr, org_prefix)

      case {name_errs, addr_res} do
        {[], {:ok, canonical}} ->
          {Map.put(acc, name, canonical), errs}

        {_, {:error, msg}} ->
          {acc, errs ++ name_errs ++ [%{path: path, message: msg}]}

        {_, {:ok, _}} ->
          {acc, errs ++ name_errs}
      end
    end)
  end

  defp validate_hosts(_other, _org_prefix),
    do: {%{}, [%{path: "$.hosts", message: "hosts must be a JSON object"}]}

  defp validate_tag_owners(nil, _group_names), do: {%{}, []}

  defp validate_tag_owners(%{} = tag_owners, _group_names)
       when map_size(tag_owners) > @max_tags do
    {%{}, [%{path: "$.tagOwners", message: "at most #{@max_tags} tags are allowed"}]}
  end

  defp validate_tag_owners(%{} = tag_owners, group_names) do
    Enum.reduce(tag_owners, {%{}, []}, fn {tag, owners}, {acc, errs} ->
      path = "$.tagOwners.#{tag}"

      name_errs =
        if valid_tag?(tag) do
          []
        else
          [
            %{
              path: path,
              message: "tag name must match tag:<name> (lowercase alphanumeric, ., _, -)"
            }
          ]
        end

      {norm_owners, owner_errs} = validate_tag_owner_list(owners, path, group_names)

      if name_errs == [] and owner_errs == [] do
        {Map.put(acc, tag, norm_owners), errs}
      else
        {acc, errs ++ name_errs ++ owner_errs}
      end
    end)
  end

  defp validate_tag_owners(_other, _group_names),
    do: {%{}, [%{path: "$.tagOwners", message: "tagOwners must be a JSON object"}]}

  defp validate_tag_owner_list(owners, path, group_names) when is_list(owners) and owners != [] do
    owners
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {owner, idx}, {acc, errs} ->
      opath = "#{path}[#{idx}]"

      cond do
        not is_binary(owner) or String.trim(owner) == "" ->
          {acc, errs ++ [%{path: opath, message: "tag owner must be a non-empty string"}]}

        String.trim(owner) == "*" ->
          {acc ++ ["*"], errs}

        String.starts_with?(String.trim(owner), "group:") ->
          trimmed = String.trim(owner)

          if MapSet.member?(group_names, trimmed) do
            {acc ++ [trimmed], errs}
          else
            {acc, errs ++ [%{path: opath, message: "undefined group #{inspect(trimmed)}"}]}
          end

        String.starts_with?(String.trim(owner), "user:") ->
          rest = owner |> String.trim() |> String.trim_leading("user:")

          case Ecto.UUID.cast(rest) do
            {:ok, uuid} ->
              {acc ++ ["user:" <> uuid], errs}

            :error ->
              {acc, errs ++ [%{path: opath, message: "user: owner must contain a valid UUID"}]}
          end

        String.starts_with?(String.trim(owner), "tag:") or
          String.starts_with?(String.trim(owner), "autogroup:") or
            String.starts_with?(String.trim(owner), "link:") ->
          {acc,
           errs ++
             [%{path: opath, message: "tag owners must be a group, user identifier, or \"*\""}]}

        true ->
          {acc ++ [String.trim(owner)], errs}
      end
    end)
  end

  defp validate_tag_owner_list(_other, path, _group_names),
    do: {[], [%{path: path, message: "tagOwners value must be a non-empty list of owners"}]}

  # ── Classic `acls` rules ──────────────────────────────────────────────────

  defp validate_acls(nil, _ctx), do: {[], []}

  defp validate_acls(acls, _ctx) when is_list(acls) and length(acls) > @max_acls do
    {[], [%{path: "$.acls", message: "at most #{@max_acls} ACL rules are allowed"}]}
  end

  defp validate_acls(acls, ctx) when is_list(acls) do
    acls
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {rule, idx}, {acc, errs} ->
      case validate_acl_rule(rule, idx, ctx) do
        {:ok, norm} -> {acc ++ [norm], errs}
        {:error, r_errs} -> {acc, errs ++ r_errs}
      end
    end)
  end

  defp validate_acls(_other, _ctx),
    do: {[], [%{path: "$.acls", message: "acls must be a list of rules"}]}

  defp validate_acl_rule(%{} = rule, idx, ctx) do
    path = "$.acls[#{idx}]"
    key_errs = check_allowed_keys(rule, @allowed_acl_keys, path)

    action_errs =
      case Map.get(rule, "action") do
        "accept" ->
          []

        nil ->
          [%{path: "#{path}.action", message: "action is required and must be \"accept\""}]

        other ->
          [
            %{
              path: "#{path}.action",
              message: "unsupported action #{inspect(other)}; only \"accept\" is allowed"
            }
          ]
      end

    {proto, proto_errs} = parse_proto(Map.get(rule, "proto"), "#{path}.proto")
    {srcs, src_errs} = validate_selector_list(Map.get(rule, "src"), "#{path}.src", ctx, :src)
    {dsts, dst_errs} = validate_acl_dst_list(Map.get(rule, "dst"), "#{path}.dst", proto, ctx)

    self_errs = validate_autogroup_self(srcs, Enum.map(dsts, & &1["target"]), path)

    errs = key_errs ++ action_errs ++ proto_errs ++ src_errs ++ dst_errs ++ self_errs

    if errs == [] do
      {:ok,
       %{
         "action" => "accept",
         "proto" => proto,
         "src" => srcs,
         "dst" => dsts
       }}
    else
      {:error, errs}
    end
  end

  defp validate_acl_rule(_other, idx, _ctx) do
    {:error, [%{path: "$.acls[#{idx}]", message: "ACL rule must be a JSON object"}]}
  end

  defp validate_acl_dst_list(dsts, path, proto, ctx) when is_list(dsts) and dsts != [] do
    dsts
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {entry, idx}, {acc, errs} ->
      epath = "#{path}[#{idx}]"

      case parse_acl_dst(entry, proto, ctx) do
        {:ok, norm} -> {acc ++ [norm], errs}
        {:error, msg} -> {acc, errs ++ [%{path: epath, message: msg}]}
      end
    end)
  end

  defp validate_acl_dst_list(_other, path, _proto, _ctx),
    do: {[], [%{path: path, message: "dst must be a non-empty list"}]}

  # ── Modern `grants` rules ─────────────────────────────────────────────────

  defp validate_grants(nil, _ctx), do: {[], []}

  defp validate_grants(grants, _ctx) when is_list(grants) and length(grants) > @max_grants do
    {[], [%{path: "$.grants", message: "at most #{@max_grants} grant rules are allowed"}]}
  end

  defp validate_grants(grants, ctx) when is_list(grants) do
    grants
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {rule, idx}, {acc, errs} ->
      case validate_grant_rule(rule, idx, ctx) do
        {:ok, norm} -> {acc ++ [norm], errs}
        {:error, r_errs} -> {acc, errs ++ r_errs}
      end
    end)
  end

  defp validate_grants(_other, _ctx),
    do: {[], [%{path: "$.grants", message: "grants must be a list of rules"}]}

  defp validate_grant_rule(%{} = rule, idx, ctx) do
    path = "$.grants[#{idx}]"
    key_errs = check_allowed_keys(rule, @allowed_grant_keys, path)

    {srcs, src_errs} = validate_selector_list(Map.get(rule, "src"), "#{path}.src", ctx, :src)
    {dsts, dst_errs} = validate_selector_list(Map.get(rule, "dst"), "#{path}.dst", ctx, :dst)
    {ips, ip_errs} = validate_ip_list(Map.get(rule, "ip"), "#{path}.ip")

    self_errs = validate_autogroup_self(srcs, dsts, path)

    errs = key_errs ++ src_errs ++ dst_errs ++ ip_errs ++ self_errs

    if errs == [] do
      {:ok, %{"src" => srcs, "dst" => dsts, "ip" => ips}}
    else
      {:error, errs}
    end
  end

  defp validate_grant_rule(_other, idx, _ctx) do
    {:error, [%{path: "$.grants[#{idx}]", message: "grant rule must be a JSON object"}]}
  end

  # ── Bilateral provider `exports` rules ────────────────────────────────────

  defp validate_exports(nil, _ctx), do: {[], []}

  defp validate_exports(exports, _ctx) when is_list(exports) and length(exports) > @max_exports do
    {[], [%{path: "$.exports", message: "at most #{@max_exports} export rules are allowed"}]}
  end

  defp validate_exports(exports, ctx) when is_list(exports) do
    exports
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {rule, idx}, {acc, errs} ->
      case validate_export_rule(rule, idx, ctx) do
        {:ok, norm} -> {acc ++ [norm], errs}
        {:error, r_errs} -> {acc, errs ++ r_errs}
      end
    end)
  end

  defp validate_exports(_other, _ctx),
    do: {[], [%{path: "$.exports", message: "exports must be a list of rules"}]}

  defp validate_export_rule(%{} = rule, idx, ctx) do
    path = "$.exports[#{idx}]"
    key_errs = check_allowed_keys(rule, @allowed_export_keys, path)

    {to, to_errs} =
      case Map.get(rule, "to") do
        slug when is_binary(slug) ->
          trimmed = String.trim(slug)

          if Regex.match?(@slug_re, trimmed) do
            {trimmed, []}
          else
            {nil,
             [%{path: "#{path}.to", message: "export target must be a valid organization slug"}]}
          end

        _other ->
          {nil, [%{path: "#{path}.to", message: "export target `to` is required"}]}
      end

    {dsts, dst_errs} = validate_selector_list(Map.get(rule, "dst"), "#{path}.dst", ctx, :export)
    {ips, ip_errs} = validate_ip_list(Map.get(rule, "ip"), "#{path}.ip")

    errs = key_errs ++ to_errs ++ dst_errs ++ ip_errs

    if errs == [] do
      {:ok, %{"to" => to, "dst" => dsts, "ip" => ips}}
    else
      {:error, errs}
    end
  end

  defp validate_export_rule(_other, idx, _ctx) do
    {:error, [%{path: "$.exports[#{idx}]", message: "export rule must be a JSON object"}]}
  end

  # ── `ip` spec list for `grants` and `exports` ─────────────────────────────

  defp validate_ip_list(ips, path) when is_list(ips) and ips != [] do
    ips
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {entry, idx}, {acc, errs} ->
      epath = "#{path}[#{idx}]"

      case parse_ip_spec(entry) do
        {:ok, norm} -> {acc ++ [norm], errs}
        {:error, msg} -> {acc, errs ++ [%{path: epath, message: msg}]}
      end
    end)
  end

  defp validate_ip_list(_other, path),
    do: {[], [%{path: path, message: "ip must be a non-empty list (e.g. [\"tcp:443\", \"*\"])"}]}

  defp parse_ip_spec(entry) when is_binary(entry) do
    trimmed = String.trim(entry)

    case String.split(trimmed, ":", parts: 2) do
      [ports_only] ->
        with {:ok, ranges} <- parse_ports(ports_only, nil) do
          {:ok, %{"proto" => nil, "port_ranges" => ranges}}
        end

      [proto_str, ports_str] ->
        case parse_proto(proto_str, "") do
          {nil, []} ->
            {:error, "invalid protocol in ip spec #{inspect(entry)}"}

          {proto, []} ->
            with {:ok, ranges} <- parse_ports(ports_str, proto) do
              {:ok, %{"proto" => proto, "port_ranges" => ranges}}
            end

          {_proto, [%{message: msg} | _]} ->
            {:error, msg}
        end
    end
  end

  defp parse_ip_spec(_other), do: {:error, "ip spec must be a string"}

  # ── Shared selector list & autogroup:self validation ──────────────────────

  defp validate_selector_list(list, path, ctx, role) when is_list(list) and list != [] do
    list
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {entry, idx}, {acc, errs} ->
      epath = "#{path}[#{idx}]"

      case validate_selector(entry, ctx, role) do
        {:ok, norm} -> {acc ++ [norm], errs}
        {:error, msg} -> {acc, errs ++ [%{path: epath, message: msg}]}
      end
    end)
  end

  defp validate_selector_list(_other, path, _ctx, _role),
    do: {[], [%{path: path, message: "must be a non-empty list"}]}

  defp validate_autogroup_self(srcs, dst_targets, path) do
    src_has_self? = Enum.any?(srcs, &(&1 == "autogroup:self"))
    dst_all_self? = dst_targets != [] and Enum.all?(dst_targets, &(&1 == "autogroup:self"))

    if src_has_self? and not dst_all_self? do
      [
        %{
          path: path,
          message: "autogroup:self in src may only target autogroup:self in dst"
        }
      ]
    else
      []
    end
  end

  # ── Inline tests ──────────────────────────────────────────────────────────

  defp validate_tests(nil, _ctx), do: {[], []}

  defp validate_tests(tests, _ctx) when is_list(tests) and length(tests) > @max_tests do
    {[], [%{path: "$.tests", message: "at most #{@max_tests} tests are allowed"}]}
  end

  defp validate_tests(tests, ctx) when is_list(tests) do
    tests
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {test, idx}, {acc, errs} ->
      case validate_test(test, idx, ctx) do
        {:ok, norm} -> {acc ++ [norm], errs}
        {:error, t_errs} -> {acc, errs ++ t_errs}
      end
    end)
  end

  defp validate_tests(_other, _ctx),
    do: {[], [%{path: "$.tests", message: "tests must be a list"}]}

  defp validate_test(%{} = test, idx, ctx) do
    path = "$.tests[#{idx}]"
    key_errs = check_allowed_keys(test, @allowed_test_keys, path)

    {src, src_errs} =
      case Map.get(test, "src") do
        s when is_binary(s) and s != "" ->
          case validate_test_src(s, ctx) do
            {:ok, norm} -> {norm, []}
            {:error, msg} -> {nil, [%{path: "#{path}.src", message: msg}]}
          end

        _other ->
          {nil, [%{path: "#{path}.src", message: "test src must be a non-empty string"}]}
      end

    raw_proto = Map.get(test, "proto", "tcp")
    {proto, proto_errs} = parse_proto(raw_proto, "#{path}.proto")

    {accept, accept_errs} =
      validate_test_targets(Map.get(test, "accept"), "#{path}.accept", proto, ctx)

    {deny, deny_errs} =
      validate_test_targets(Map.get(test, "deny"), "#{path}.deny", proto, ctx)

    empty_errs =
      if accept == [] and deny == [] and accept_errs == [] and deny_errs == [] do
        [%{path: path, message: "test must include at least one accept or deny entry"}]
      else
        []
      end

    errs = key_errs ++ src_errs ++ proto_errs ++ accept_errs ++ deny_errs ++ empty_errs

    if errs == [] do
      {:ok,
       %{
         "src" => src,
         "proto" => proto || 6,
         "accept" => accept,
         "deny" => deny
       }}
    else
      {:error, errs}
    end
  end

  defp validate_test(_other, idx, _ctx) do
    {:error, [%{path: "$.tests[#{idx}]", message: "test entry must be a JSON object"}]}
  end

  defp validate_test_src(src, ctx) do
    cond do
      src == "*" or String.starts_with?(src, "group:") or String.starts_with?(src, "autogroup:") or
          String.starts_with?(src, "link:") ->
        {:error, "test src must name a specific user, tag, host, dns_label, or IPv6 address"}

      true ->
        validate_selector(src, ctx, :src)
    end
  end

  defp validate_test_targets(nil, _path, _proto, _ctx), do: {[], []}

  defp validate_test_targets(list, path, proto, ctx) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {entry, idx}, {acc, errs} ->
      epath = "#{path}[#{idx}]"

      case parse_test_target(entry, proto, ctx) do
        {:ok, norm} -> {acc ++ [norm], errs}
        {:error, msg} -> {acc, errs ++ [%{path: epath, message: msg}]}
      end
    end)
  end

  defp validate_test_targets(_other, path, _proto, _ctx),
    do: {[], [%{path: path, message: "must be a list of <dst>:<port> targets"}]}

  defp parse_test_target(entry, proto, ctx) when is_binary(entry) do
    with {:ok, %{target: target, ports: ranges}} <- split_dst_and_ports(entry, proto, ctx) do
      cond do
        target == "*" or String.starts_with?(target, "group:") or
            String.starts_with?(target, "autogroup:") ->
          {:error,
           "test target must name a specific user, tag, host, dns_label, link, or IPv6 address"}

        proto in @portless_protos ->
          {:ok, %{"raw" => entry, "target" => target, "port" => 0}}

        true ->
          case ranges do
            [[p, p]] when p >= 1 ->
              {:ok, %{"raw" => entry, "target" => target, "port" => p}}

            _other ->
              {:error, "test target must specify a single port (e.g. host:443)"}
          end
      end
    end
  end

  defp parse_test_target(_other, _proto, _ctx),
    do: {:error, "test target must be a string"}

  # ── Selectors, dst, ports, protocols, IPv6 CIDRs ──────────────────────────

  defp validate_selector(entry, _ctx, _role) when not is_binary(entry),
    do: {:error, "selector must be a string"}

  defp validate_selector(entry, ctx, role) do
    entry = String.trim(entry)

    cond do
      entry == "" ->
        {:error, "selector must not be empty"}

      entry == "*" ->
        {:ok, "*"}

      entry == "autogroup:member" ->
        {:ok, entry}

      entry == "autogroup:self" ->
        if role == :export do
          {:error, "autogroup:self is not allowed in exports"}
        else
          {:ok, entry}
        end

      String.starts_with?(entry, "autogroup:") ->
        {:error,
         "unsupported autogroup #{inspect(entry)}; supported: autogroup:member, autogroup:self"}

      String.starts_with?(entry, "tag:") ->
        cond do
          not valid_tag?(entry) ->
            {:error, "invalid tag name #{inspect(entry)}"}

          not MapSet.member?(ctx.tag_names, entry) ->
            {:error, "tag #{inspect(entry)} must be declared in tagOwners before use"}

          true ->
            {:ok, entry}
        end

      String.starts_with?(entry, "link:") ->
        cond do
          role != :dst ->
            {:error, "link: selectors are only allowed in dst (not in #{role})"}

          parse_link_selector(entry) == :error ->
            {:error,
             "invalid link selector #{inspect(entry)}; expected link:<org-slug>/<label|*>"}

          true ->
            {:ok, entry}
        end

      String.starts_with?(entry, "service:") ->
        {:error, "service selectors (#{entry}) are not supported yet"}

      String.starts_with?(entry, "group:") ->
        if MapSet.member?(ctx.group_names, entry) do
          {:ok, entry}
        else
          {:error, "undefined group #{inspect(entry)}"}
        end

      String.starts_with?(entry, "user:") ->
        rest = String.trim_leading(entry, "user:")

        case Ecto.UUID.cast(rest) do
          {:ok, uuid} -> {:ok, "user:" <> uuid}
          :error -> {:error, "user: selector must contain a valid UUID"}
        end

      looks_like_ipv6?(entry) ->
        parse_org_cidr(entry, ctx.org_prefix)

      String.contains?(entry, ":") ->
        {:error, "invalid selector #{inspect(entry)}"}

      true ->
        {:ok, entry}
    end
  end

  defp parse_acl_dst(entry, proto, ctx) when is_binary(entry) do
    with {:ok, %{target: target, ports: ranges}} <- split_dst_and_ports(entry, proto, ctx) do
      {:ok, %{"target" => target, "port_ranges" => ranges}}
    end
  end

  defp parse_acl_dst(_other, _proto, _ctx), do: {:error, "dst entry must be a string"}

  defp split_dst_and_ports(entry, proto, ctx) do
    entry = String.trim(entry)

    with {:ok, raw_target, raw_ports} <- split_target_ports(entry),
         {:ok, target} <- validate_selector(raw_target, ctx, :dst),
         {:ok, ranges} <- parse_ports(raw_ports, proto) do
      {:ok, %{target: target, ports: ranges}}
    end
  end

  defp split_target_ports("[" <> rest) do
    case String.split(rest, "]:", parts: 2) do
      [target, ports] when target != "" and ports != "" ->
        {:ok, target, ports}

      _other ->
        {:error, "bracketed IPv6 destination must be formatted as [<ipv6>]:<ports>"}
    end
  end

  defp split_target_ports(entry) do
    case :binary.matches(entry, ":") do
      [] ->
        {:error, "destination #{inspect(entry)} must include :<ports> (e.g. #{entry}:*)"}

      matches ->
        {last_pos, 1} = List.last(matches)
        target = binary_part(entry, 0, last_pos)
        ports = binary_part(entry, last_pos + 1, byte_size(entry) - last_pos - 1)

        cond do
          target == "" or ports == "" ->
            {:error, "destination #{inspect(entry)} must be formatted as <target>:<ports>"}

          looks_like_ipv6?(target) ->
            {:error, "IPv6 destinations must be bracketed, e.g. [#{target}]:#{ports}"}

          true ->
            {:ok, target, ports}
        end
    end
  end

  defp parse_ports("*", _proto), do: {:ok, [[0, 65_535]]}

  defp parse_ports(_raw, proto) when proto in @portless_protos do
    {:error, "protocol #{proto} does not use ports; destination port must be \"*\""}
  end

  defp parse_ports(raw, _proto) do
    parts = String.split(raw, ",")

    parts
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case parse_single_port_expr(String.trim(part)) do
        {:ok, range} -> {:cont, {:ok, [range | acc]}}
        {:error, msg} -> {:halt, {:error, msg}}
      end
    end)
    |> case do
      {:ok, ranges} -> {:ok, ranges |> Enum.reverse() |> merge_ranges()}
      error -> error
    end
  end

  defp parse_single_port_expr("*"), do: {:ok, [0, 65_535]}

  defp parse_single_port_expr(expr) do
    case String.split(expr, "-") do
      [single] ->
        with {:ok, p} <- parse_port_int(single), do: {:ok, [p, p]}

      [first_str, last_str] ->
        with {:ok, first} <- parse_port_int(first_str),
             {:ok, last} <- parse_port_int(last_str) do
          if first <= last do
            {:ok, [first, last]}
          else
            {:error, "invalid port range #{inspect(expr)}: start must be <= end"}
          end
        end

      _other ->
        {:error, "invalid port specification #{inspect(expr)}"}
    end
  end

  defp parse_port_int(str) do
    case Integer.parse(str) do
      {n, ""} when n >= 1 and n <= 65_535 -> {:ok, n}
      _other -> {:error, "invalid port #{inspect(str)}; must be 1..65535 or *"}
    end
  end

  defp parse_proto(nil, _path), do: {nil, []}
  defp parse_proto("", _path), do: {nil, []}

  defp parse_proto(proto, path) when is_integer(proto) do
    if proto >= 1 and proto <= 255 do
      {proto, []}
    else
      {nil, [%{path: path, message: "protocol number must be between 1 and 255"}]}
    end
  end

  defp parse_proto(proto, path) when is_binary(proto) do
    lower = proto |> String.trim() |> String.downcase()

    cond do
      lower == "" ->
        {nil, []}

      Map.has_key?(@named_protos, lower) ->
        {Map.fetch!(@named_protos, lower), []}

      true ->
        case Integer.parse(lower) do
          {n, ""} when n >= 1 and n <= 255 ->
            {n, []}

          _other ->
            {nil,
             [
               %{
                 path: path,
                 message:
                   "unsupported protocol #{inspect(proto)}; use tcp, udp, icmpv6, sctp, or 1..255"
               }
             ]}
        end
    end
  end

  defp parse_proto(_other, path),
    do: {nil, [%{path: path, message: "proto must be a protocol name or integer 1..255"}]}

  # ── IPv6 / org-prefix containment ─────────────────────────────────────────

  defp looks_like_ipv6?(str) do
    length(:binary.matches(str, ":")) >= 2
  end

  @doc """
  Parses an IPv6 literal or CIDR and checks that it falls strictly inside
  `org_prefix` (a `/64`). Returns canonical `"<ip>/<len>"`.
  """
  @spec parse_org_cidr(term(), Postgrex.INET.t()) :: {:ok, String.t()} | {:error, String.t()}
  def parse_org_cidr(value, %Postgrex.INET{address: org_addr, netmask: 64})
      when is_binary(value) do
    with {:ok, addr, mask} <- parse_ipv6_cidr(String.trim(value)) do
      cond do
        mask < 64 ->
          {:error, "prefix #{value} is wider than the organization's /64"}

        not same_org_64?(addr, org_addr) ->
          {:error, "address #{value} is outside this organization's /64 prefix"}

        true ->
          masked = mask_ipv6(addr, mask)
          {:ok, "#{:inet.ntoa(masked)}/#{mask}"}
      end
    end
  end

  def parse_org_cidr(_other, _org_prefix),
    do: {:error, "host address must be an IPv6 address or CIDR string"}

  @doc false
  @spec parse_ipv6_cidr(String.t()) :: {:ok, tuple(), non_neg_integer()} | {:error, String.t()}
  def parse_ipv6_cidr(str) do
    case String.split(str, "/", parts: 2) do
      [ip_str] ->
        case ip_str |> String.to_charlist() |> :inet.parse_ipv6strict_address() do
          {:ok, addr} -> {:ok, addr, 128}
          {:error, :einval} -> {:error, "invalid IPv6 address #{inspect(str)}"}
        end

      [ip_str, mask_str] ->
        with {:ok, addr} <- parse_ipv6_strict(ip_str, str),
             {mask, ""} when mask >= 0 and mask <= 128 <- Integer.parse(mask_str) do
          {:ok, addr, mask}
        else
          {:error, msg} -> {:error, msg}
          _bad_mask -> {:error, "invalid IPv6 prefix length in #{inspect(str)}"}
        end
    end
  end

  defp parse_ipv6_strict(ip_str, raw) do
    case ip_str |> String.to_charlist() |> :inet.parse_ipv6strict_address() do
      {:ok, addr} -> {:ok, addr}
      {:error, :einval} -> {:error, "invalid IPv6 address #{inspect(raw)}"}
    end
  end

  @doc false
  @spec cidr_contains?(tuple(), non_neg_integer(), tuple()) :: boolean()
  def cidr_contains?(net_addr, mask, ip_addr) do
    ipv6_to_int(mask_ipv6(ip_addr, mask)) == ipv6_to_int(mask_ipv6(net_addr, mask))
  end

  defp same_org_64?({a, b, c, d, _, _, _, _}, {a, b, c, d, _, _, _, _}), do: true
  defp same_org_64?(_a, _b), do: false

  defp mask_ipv6(addr, 128), do: addr

  defp mask_ipv6(addr, mask) when mask >= 0 and mask < 128 do
    shift = 128 - mask
    masked_int = (ipv6_to_int(addr) >>> shift) <<< shift
    int_to_ipv6(masked_int)
  end

  defp ipv6_to_int({a, b, c, d, e, f, g, h}) do
    a <<< 112 ||| b <<< 96 ||| c <<< 80 ||| d <<< 64 |||
      e <<< 48 ||| f <<< 32 ||| g <<< 16 ||| h
  end

  defp int_to_ipv6(n) do
    {
      n >>> 112 &&& 0xFFFF,
      n >>> 96 &&& 0xFFFF,
      n >>> 80 &&& 0xFFFF,
      n >>> 64 &&& 0xFFFF,
      n >>> 48 &&& 0xFFFF,
      n >>> 32 &&& 0xFFFF,
      n >>> 16 &&& 0xFFFF,
      n &&& 0xFFFF
    }
  end

  # ── Utilities ─────────────────────────────────────────────────────────────

  defp check_allowed_keys(map, allowed, path) do
    map
    |> Map.keys()
    |> Enum.reject(&(&1 in allowed))
    |> Enum.sort()
    |> Enum.map(fn key ->
      %{path: "#{path}.#{key}", message: "unsupported field #{inspect(key)}"}
    end)
  end

  defp merge_ranges(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      [first, last], [] ->
        [[first, last]]

      [first, last], [[prev_first, prev_last] | rest] when first <= prev_last + 1 ->
        [[prev_first, max(prev_last, last)] | rest]

      [first, last], acc ->
        [[first, last] | acc]
    end)
    |> Enum.reverse()
  end
end
