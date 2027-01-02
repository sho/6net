defmodule Sixnet.Overlay.PlatformNameTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.PlatformName

  # The client keeps the same table for its side of the rule, by these names.
  for {name, platform, base, under?} <- [
        {"defaults", "sixnet.internal", "overlay.internal", false},
        {"equal", "example.test", "example.test", true},
        {"child", "gw.example.test", "example.test", true},
        {"grandchild", "a.gw.example.test", "example.test", true},
        {"suffix_not_label", "team-example.test", "example.test", false},
        {"hyphen_before_base", "gentility-overlay.internal", "overlay.internal", false},
        {"parent", "example.test", "gw.example.test", false},
        {"sibling", "a.example.test", "b.example.test", false},
        {"name_upper", "GW.Example.Test", "example.test", true},
        {"base_upper", "gw.example.test", "EXAMPLE.TEST", true},
        {"name_final_dot", "gw.example.test.", "example.test", true},
        {"base_final_dot", "gw.example.test", "example.test.", true},
        {"base_only_dot", "gw.example.test", ".", true}
      ] do
    test "#{name}: #{platform} is #{unless under?, do: "not "}under #{base}" do
      assert PlatformName.under?(unquote(platform), unquote(base)) == unquote(under?)
    end
  end
end
