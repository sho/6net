defmodule Sixnet.Overlay.Policy.Warnings do
  @moduledoc """
  Pure, high-signal non-fatal warnings for a validated network policy.

  Catches common Tailscale-style typo footguns (misspelled handles, missing
  `dns_label`s, empty groups, or `exports`/`link:` rules naming orgs without an
  active bilateral link) without blocking pre-staged policies, and an entry
  that opens nothing because what it names is the platform's: a destination
  that is the organization's gateway, and a destination or a source that is a
  machine of the platform's which is not the gateway.
  """

  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Validator

  @type warning :: %{path: String.t(), code: String.t(), message: String.t()}

  @doc """
  Computes non-fatal warnings for `parsed_policy` against the current org state:
    * `:grants` — active `NodeGrant`s in the org
    * `:subjects_by_handle` — `%{lowercased_handle => subject}` for live members
    * `:active_export_slugs` — `MapSet` of consumer org slugs with active outgoing links
    * `:active_import_slugs` — `MapSet` of provider org slugs with active incoming links
    * `:services` — as `Sixnet.Overlay.Policy.Compiler.compile/2` takes them,
      for which node is the gateway
    * `:platform_machines` — as `compile/2` takes it, for which nodes are the
      platform's
  """
  @spec check(map(), map()) :: [warning()]
  def check(%{} = policy, opts) do
    local_labels =
      opts
      |> Map.get(:grants, [])
      |> Enum.filter(&(&1.status == :active and is_nil(&1.link_id)))
      |> MapSet.new(& &1.dns_label)

    known_handles =
      opts
      |> Map.get(:subjects_by_handle, %{})
      |> Map.keys()
      |> MapSet.new()

    known_hosts = policy |> Map.get("hosts", %{}) |> Map.keys() |> MapSet.new()
    active_export_slugs = Map.get(opts, :active_export_slugs, MapSet.new())
    active_import_slugs = Map.get(opts, :active_import_slugs, MapSet.new())

    ctx = %{
      local_labels: local_labels,
      known_handles: known_handles,
      known_hosts: known_hosts,
      active_export_slugs: active_export_slugs,
      active_import_slugs: active_import_slugs
    }

    check_groups(Map.get(policy, "groups", %{}), ctx) ++
      check_acls(Map.get(policy, "acls", []), ctx) ++
      check_grants(Map.get(policy, "grants", []), ctx) ++
      check_exports(Map.get(policy, "exports", []), ctx) ++
      check_gateway(policy, opts) ++
      check_platform_machines(policy, opts)
  end

  # An entry that names a machine of the platform's which is not the gateway,
  # and nothing it opens anything at or from, opens nothing: the policy gives
  # such a machine nothing at either end (`Sixnet.Overlay.Policy.Compiler`).
  # It is the gateway's old node part way through a move, still named by an
  # address or a label a rule was written with.
  defp check_platform_machines(policy, opts) do
    for %{others: 0} = naming <-
          Compiler.naming_platform_machines(policy, Map.put_new(opts, :grants, [])) do
      %{
        path: naming.path,
        code: "platform_machine_#{end_of(naming.side)}",
        message: platform_machine(naming.selector) <> "; " <> opens_nothing(naming.side)
      }
    end
  end

  defp end_of(:dst), do: "destination"
  defp end_of(:src), do: "source"

  defp opens_nothing(:dst),
    do: "a policy opens nothing at it, so this destination opens nothing"

  defp opens_nothing(:src),
    do: "a policy opens nothing from it, so this source opens nothing"

  defp platform_machine("autogroup:self") do
    ~s("autogroup:self" reaches a machine of the platform's that is not this organization's ) <>
      "gateway, and no other device"
  end

  defp platform_machine(selector) do
    "#{inspect(selector)} is a machine of the platform's that is not this organization's gateway"
  end

  # A destination that names the gateway and nothing else opens nothing: no
  # rule opens anything at the gateway (`Sixnet.Overlay.Policy.Compiler`). One
  # that names other nodes too opens those, as `*` does, and is not a mistake.
  defp check_gateway(policy, opts) do
    for %{side: :dst, others: 0} = naming <-
          Compiler.naming_the_gateway(policy, Map.put_new(opts, :grants, [])) do
      %{
        path: naming.path,
        code: "gateway_destination",
        message:
          gateway(naming.selector) <>
            "; a policy opens nothing at the gateway, so this destination opens nothing"
      }
    end
  end

  # `autogroup:self` is no name for the gateway: it reaches it where a person
  # has a claim on the gateway's node, which the platform alone can make.
  defp gateway("autogroup:self"),
    do: ~s("autogroup:self" reaches this organization's gateway and no other device)

  defp gateway(selector), do: "#{inspect(selector)} is this organization's gateway"

  defp check_groups(groups, ctx) do
    Enum.flat_map(groups, fn {name, members} ->
      path = "$.groups.#{name}"

      if members == [] do
        [%{path: path, code: "empty_group", message: "#{name} has no members"}]
      else
        members
        |> Enum.with_index()
        |> Enum.flat_map(fn {member, idx} ->
          check_member_ref(member, "#{path}[#{idx}]", ctx)
        end)
      end
    end)
  end

  defp check_member_ref("user:" <> _uuid, _path, _ctx), do: []

  defp check_member_ref(member, path, ctx) do
    lower = String.downcase(member)

    if MapSet.member?(ctx.known_handles, lower) do
      []
    else
      [
        %{
          path: path,
          code: "unmatched_selector",
          message: "#{inspect(member)} does not match any current member in this organization"
        }
      ]
    end
  end

  defp check_acls(acls, ctx) do
    acls
    |> Enum.with_index()
    |> Enum.flat_map(fn {rule, idx} ->
      src_w =
        rule["src"]
        |> Enum.with_index()
        |> Enum.flat_map(fn {s, i} -> check_selector(s, "$.acls[#{idx}].src[#{i}]", ctx) end)

      dst_w =
        rule["dst"]
        |> Enum.with_index()
        |> Enum.flat_map(fn {d, i} ->
          check_selector(d["target"], "$.acls[#{idx}].dst[#{i}]", ctx)
        end)

      src_w ++ dst_w
    end)
  end

  defp check_grants(grants, ctx) do
    grants
    |> Enum.with_index()
    |> Enum.flat_map(fn {rule, idx} ->
      src_w =
        rule["src"]
        |> Enum.with_index()
        |> Enum.flat_map(fn {s, i} -> check_selector(s, "$.grants[#{idx}].src[#{i}]", ctx) end)

      dst_w =
        rule["dst"]
        |> Enum.with_index()
        |> Enum.flat_map(fn {d, i} -> check_selector(d, "$.grants[#{idx}].dst[#{i}]", ctx) end)

      src_w ++ dst_w
    end)
  end

  defp check_exports(exports, ctx) do
    exports
    |> Enum.with_index()
    |> Enum.flat_map(fn {rule, idx} ->
      to = rule["to"]

      to_w =
        if MapSet.member?(ctx.active_export_slugs, to) do
          []
        else
          [
            %{
              path: "$.exports[#{idx}].to",
              code: "unlinked_export_target",
              message: "no active link to #{inspect(to)}; export will take effect once linked"
            }
          ]
        end

      dst_w =
        rule["dst"]
        |> Enum.with_index()
        |> Enum.flat_map(fn {d, i} -> check_selector(d, "$.exports[#{idx}].dst[#{i}]", ctx) end)

      to_w ++ dst_w
    end)
  end

  defp check_selector("*", _path, _ctx), do: []
  defp check_selector("autogroup:" <> _, _path, _ctx), do: []
  defp check_selector("group:" <> _, _path, _ctx), do: []
  defp check_selector("tag:" <> _, _path, _ctx), do: []
  defp check_selector("user:" <> _, _path, _ctx), do: []

  defp check_selector("link:" <> _ = sel, path, ctx) do
    case Validator.parse_link_selector(sel) do
      {:ok, slug, _target} ->
        if MapSet.member?(ctx.active_import_slugs, slug) do
          []
        else
          [
            %{
              path: path,
              code: "unlinked_consumer_selector",
              message: "no active link from #{inspect(slug)}; rule will match once linked"
            }
          ]
        end

      :error ->
        []
    end
  end

  defp check_selector(sel, path, ctx) do
    lower = String.downcase(sel)

    cond do
      String.contains?(sel, ":") ->
        []

      MapSet.member?(ctx.known_hosts, sel) ->
        []

      MapSet.member?(ctx.known_handles, lower) ->
        []

      MapSet.member?(ctx.local_labels, lower) ->
        []

      true ->
        [
          %{
            path: path,
            code: "unmatched_selector",
            message:
              "#{inspect(sel)} does not match any current member, device, or host in this organization"
          }
        ]
    end
  end
end
