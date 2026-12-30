defmodule Sixnet.CountedRules do
  @moduledoc """
  How many device-to-device rules a policy comes to, the long way: one for
  each source, each destination and each range of ports it is given there, and
  at a device that is there by a link one for each range asked for and each
  exported that have a port in common.

  To the organization's own devices they are the edges
  `Sixnet.Overlay.Policy.Compiler.compile/2` builds. It merges a link guest's,
  so of those it is asked only which devices a rule pairs, one range of one
  destination entry at a time and with every port exported. What each pair is
  then given is counted here.
  """

  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Render

  @spec count(map(), map()) :: non_neg_integer()
  def count(policy, opts) do
    exported = Map.get(opts, :link_ceilings, %{})

    guests =
      for %{link_id: link} = grant when not is_nil(link) <- opts.grants, into: %{} do
        {"#{Render.address(grant)}/128", Map.get(exported, {link, grant.node_id}, [])}
      end

    every_port =
      for %{link_id: link} = grant when not is_nil(link) <- opts.grants,
          into: %{},
          do: {{link, grant.node_id}, [{nil, {0, 65_535}}]}

    own = Compiler.compile(policy, Map.put(opts, :link_ceilings, %{}))

    to_guests =
      for {alone, cap} <- one_at_a_time(policy),
          {_src, dst, nil, {0, 65_535}} <-
            Compiler.compile(alone, Map.put(opts, :link_ceilings, every_port)),
          theirs <- Map.fetch!(guests, dst),
          in_common?(cap, theirs),
          do: {dst, cap, theirs}

    length(own) + length(to_guests)
  end

  # The policy with one destination entry and one of its ranges, opened on
  # every port, for each there is to a link.
  defp one_at_a_time(policy) do
    acls =
      for %{"action" => "accept"} = rule <- policy["acls"],
          %{"target" => "link:" <> _ = target, "port_ranges" => ranges} <- rule["dst"],
          range <- ranges,
          do: {rule, target, rule["proto"], range}

    grants =
      for rule <- policy["grants"],
          "link:" <> _ = target <- rule["dst"],
          %{"proto" => proto, "port_ranges" => ranges} <- rule["ip"],
          range <- ranges,
          do: {rule, target, proto, range}

    for {rule, target, proto, [first, last]} <- acls ++ grants do
      every = [%{"proto" => nil, "port_ranges" => [[0, 65_535]]}]
      alone = %{"src" => rule["src"], "dst" => [target], "ip" => every}

      {%{policy | "acls" => [], "grants" => [alone]}, {proto, {first, last}}}
    end
  end

  # No protocol is TCP, UDP and ICMPv6.
  defp in_common?({one, {a1, a2}}, {other, {b1, b2}}) do
    max(a1, b1) <= min(a2, b2) and
      (one == other or (is_nil(one) and other in [6, 17, 58]) or
         (is_nil(other) and one in [6, 17, 58]))
  end
end
