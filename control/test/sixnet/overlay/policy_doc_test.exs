defmodule Sixnet.Overlay.PolicyDocTest do
  @moduledoc """
  Holds `docs/policy.md` to the code: its worked example is accepted as the
  page says, and what it lists as refused or as matching nothing is.
  """

  use Sixnet.DataCase, async: true

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Policy.Warnings
  alias Sixnet.Overlay.Prefix

  @page Path.expand("../../../../docs/policy.md", __DIR__)
  @external_resource @page

  # The organization the page's example is written for: fd06:6e7:0:2::/80.
  defp acme do
    %Network{
      id: UUIDv7.generate(),
      name: "Acme",
      slug: "acme",
      overlay_prefix: Prefix.for_index(2 * 0x10000)
    }
  end

  defp example do
    [_before, rest] = @page |> File.read!() |> String.split("```jsonc\n", parts: 2)
    [block, _after] = String.split(rest, "\n```", parts: 2)
    block
  end

  defp refused?(policy),
    do: match?({:error, _}, Validator.validate(policy, acme().overlay_prefix))

  defp acl(fields),
    do: %{
      "acls" => [Map.merge(%{"action" => "accept", "src" => ["*"], "dst" => ["*:*"]}, fields)]
    }

  defp grant(fields),
    do: %{"grants" => [Map.merge(%{"src" => ["*"], "dst" => ["*"], "ip" => ["*"]}, fields)]}

  test "the worked example is accepted, and its tests pass" do
    org = acme()
    assert to_string(:inet.ntoa(org.overlay_prefix.address)) == "fd06:6e7:0:2::"

    assert {:ok, result} = Policies.validate(org, example())
    assert result.tests_passed == 3

    # Nobody has joined and nothing is linked, so each name that will match
    # later draws a warning now.
    assert Enum.map(result.warnings, &{&1.code, &1.path}) == [
             {"unmatched_selector", "$.groups.group:eng[0]"},
             {"unmatched_selector", "$.groups.group:eng[1]"},
             {"unmatched_selector", "$.groups.group:ops[0]"},
             {"unmatched_selector", "$.acls[1].dst[1]"},
             {"unlinked_consumer_selector", "$.grants[1].dst[0]"},
             {"unlinked_export_target", "$.exports[0].to"}
           ]
  end

  test "the example's tests are asked of its rules: one they contradict fails" do
    broken = String.replace(example(), ~s("deny": ["tag:db:22"]), ~s("deny": ["tag:db:5432"]))
    refute broken == example()

    assert {:error, {:invalid_policy, [%{path: "$.tests[0].deny"}]}} =
             Policies.validate(acme(), broken)
  end

  test "an empty policy is accepted" do
    assert {:ok, %{compiled_rules: 0}} = Policies.validate(acme(), "{}")
  end

  test "what the page lists as refused is refused" do
    top_level =
      ~w(ssh sshTests autoApprovers nodeAttrs postures ipsets derpMap disableIPv4
         OneCGNATRoute randomizeClientPort ACLs)

    for key <- top_level do
      assert refused?(%{key => []}), "top-level #{key} was accepted"
    end

    autogroups =
      ~w(autogroup:internet autogroup:tagged autogroup:admin autogroup:owner
         autogroup:shared autogroup:nonroot autogroup:danger-all)

    for autogroup <- autogroups do
      assert refused?(grant(%{"src" => [autogroup]})), "#{autogroup} was accepted"
    end

    for selector <- ~w(ipset:x svc:x host:x service:db localpart:*@example.com user:*@example.com) do
      assert refused?(grant(%{"src" => [selector]})), "#{selector} was accepted"
    end

    refused = %{
      "srcPosture in an ACL" => acl(%{"srcPosture" => ["posture:x"]}),
      "srcPosture in a grant" => grant(%{"srcPosture" => ["posture:x"]}),
      "srcPostureAttrs in a test" => %{
        "tests" => [%{"src" => "a@b.c", "srcPostureAttrs" => %{}, "accept" => ["web-1:22"]}]
      },
      "app in a grant" => grant(%{"app" => %{"example.com/cap" => []}}),
      "via in a grant" => grant(%{"via" => ["tag:x"]}),
      "users and ports" => %{
        "acls" => [%{"action" => "accept", "users" => ["*"], "ports" => ["*:*"]}]
      },
      "an action other than accept" => acl(%{"action" => "deny"}),
      "a tag that owns a tag" => %{
        "tagOwners" => %{"tag:a" => ["a@b.c"], "tag:b" => ["tag:a"]}
      },
      "an autogroup that owns a tag" => %{"tagOwners" => %{"tag:b" => ["autogroup:admin"]}},
      "a tag with no owners" => %{"tagOwners" => %{"tag:b" => []}},
      "a tag not in tagOwners" => grant(%{"dst" => ["tag:undeclared"]}),
      "a group inside a group" => %{
        "groups" => %{"group:a" => ["a@b.c"], "group:b" => ["group:a"]}
      },
      "a protocol by name" => acl(%{"proto" => "igmp"}),
      "port 0" => acl(%{"dst" => ["web-1:0"]}),
      "an unbracketed IPv6 destination in an ACL" => acl(%{"dst" => ["fd06:6e7:0:2::12:22"]}),
      "an IPv4 host" => %{"hosts" => %{"h" => "10.0.0.1"}},
      "another organization's address" => grant(%{"dst" => ["fd06:6e7:0:3::1"]}),
      "a prefix wider than the /80" => grant(%{"dst" => ["fd06:6e7:0:2::/64"]}),
      "ports on ICMPv6" => acl(%{"proto" => "icmpv6", "dst" => ["web-1:22"]}),
      "autogroup:self to another destination" => grant(%{"src" => ["autogroup:self"]}),
      "a link as a source" => grant(%{"src" => ["link:partner/*"]}),
      "a link in an export" => %{
        "exports" => [%{"to" => "partner", "dst" => ["link:other/*"], "ip" => ["*"]}]
      },
      "a group as a test's source" => %{
        "groups" => %{"group:a" => ["a@b.c"]},
        "tests" => [%{"src" => "group:a", "accept" => ["web-1:22"]}]
      },
      "a test with no target" => %{"tests" => [%{"src" => "a@b.c"}]}
    }

    for {what, policy} <- refused do
      assert refused?(policy), "#{what} was accepted"
    end
  end

  test "what the page lists as accepted and matching nothing is" do
    prefix = acme().overlay_prefix
    nobody = %{grants: [], subjects_by_handle: %{}, platform_machines: MapSet.new()}

    # An IPv4 address is read as a name: accepted, with a warning.
    assert {:ok, parsed} =
             Validator.validate(grant(%{"dst" => ["10.0.0.1", "10.0.0.0/24"]}), prefix)

    assert [
             %{code: "unmatched_selector", path: "$.grants[0].dst[0]"},
             %{code: "unmatched_selector", path: "$.grants[0].dst[1]"}
           ] = Warnings.check(parsed, nobody)

    # A group member that is `user:` and not an id: accepted, with none.
    assert {:ok, parsed} =
             Validator.validate(%{"groups" => %{"group:a" => ["user:*@example.com"]}}, prefix)

    assert Warnings.check(parsed, nobody) == []
  end
end
