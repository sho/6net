defmodule Sixnet.Overlay.Policy.Limits do
  @moduledoc """
  How much one policy may hold.

  A stored policy is compiled again for every device's document, so what it may
  hold is bounded when it is checked and when it is saved, whatever its tests
  are. Three things are counted, each a number the document itself gives:

    * **entries**: what is written in its lists. Every member of a group, owner
      of a tag, `src`, `dst` and `ip` of a rule, and `accept` and `deny` of a
      test is one.
    * **openings**: one destination with one range of ports. A destination of
      an `acls` rule has as many as it has ranges, and a rule of `grants` or
      `exports` as many as its destinations times the ranges in its `ip`.
      Ranges that touch are one range. `acls` and `grants` are counted
      together, and `exports` apart.
    * **look-ups**: every source and destination of a rule. A group is as many
      as it has members, each time a rule names it.

  They are the same for every network, and are not settings. A policy that was
  stored before is not asked: it is refused when it is next saved.
  """

  @most_entries 10_000
  @most_openings 250
  @most_lookups 10_000

  @listed %{
    "acls" => ~w(src dst),
    "grants" => ~w(src dst ip),
    "exports" => ~w(dst ip),
    "tests" => ~w(accept deny)
  }

  @type size :: %{
          entries: non_neg_integer(),
          openings: non_neg_integer(),
          export_openings: non_neg_integer(),
          lookups: non_neg_integer()
        }

  @type diagnostic :: %{path: String.t(), message: String.t(), code: String.t()}

  @doc "The most of each that a policy may hold."
  @spec most() :: size()
  def most do
    %{
      entries: @most_entries,
      openings: @most_openings,
      export_openings: @most_openings,
      lookups: @most_lookups
    }
  end

  @doc """
  What is over a limit in a document that has been decoded and not yet
  validated, so of any shape at all: its entries, which bound the work of
  validating it.
  """
  @spec written(map()) :: [diagnostic()]
  def written(%{} = document) do
    over(entries(document), @most_entries, "$", fn most ->
      "a policy may have #{most} entries in its lists, all together"
    end)
  end

  @doc "What is over a limit in a policy that `Validator.validate/2` has read."
  @spec parsed(map()) :: [diagnostic()]
  def parsed(%{} = policy) do
    size = size(policy)

    over(size.openings, @most_openings, "$", fn most ->
      "a policy may have #{most} openings in acls and grants together, each one destination " <>
        "with one range of ports"
    end) ++
      over(size.export_openings, @most_openings, "$.exports", fn most ->
        "a policy may have #{most} openings in exports, each one destination with one range " <>
          "of ports"
      end) ++
      over(size.lookups, @most_lookups, "$", fn most ->
        "a policy may name #{most} sources and destinations in its rules, a group counted as " <>
          "its members each time it is named"
      end)
  end

  @doc "How much a policy that `Validator.validate/2` has read holds."
  @spec size(map()) :: size()
  def size(%{} = policy) do
    %{
      entries: entries(policy),
      openings: sum(policy["acls"], &acl_openings/1) + sum(policy["grants"], &openings/1),
      export_openings: sum(policy["exports"], &openings/1),
      lookups: sum(policy["acls"] ++ policy["grants"] ++ policy["exports"], &lookups(&1, policy))
    }
  end

  defp over(count, most, _path, _rule) when count <= most, do: []

  defp over(count, most, path, rule),
    do: [%{path: path, message: "#{rule.(most)}; this one has #{count}", code: "too_large"}]

  defp entries(document) do
    held =
      for section <- ~w(groups tagOwners), %{} = lists <- [document[section]] do
        sum(Map.values(lists), &count/1)
      end

    listed =
      for {section, keys} <- @listed, rules when is_list(rules) <- [document[section]] do
        sum(rules, &rule_entries(&1, keys))
      end

    Enum.sum(held) + Enum.sum(listed)
  end

  defp rule_entries(%{} = rule, keys), do: sum(keys, &count(rule[&1]))
  defp rule_entries(_no_rule, _keys), do: 0

  defp count(list) when is_list(list), do: length(list)
  defp count(_no_list), do: 0

  defp acl_openings(%{"dst" => dsts}), do: sum(dsts, &length(&1["port_ranges"]))

  defp openings(%{"dst" => dsts, "ip" => ips}),
    do: length(dsts) * sum(ips, &length(&1["port_ranges"]))

  defp lookups(rule, %{"groups" => groups}) do
    sum(Map.get(rule, "src", []) ++ rule["dst"], fn entry ->
      entry = named(entry)

      case groups do
        %{^entry => members} -> max(length(members), 1)
        _no_group -> 1
      end
    end)
  end

  # A destination of an `acls` rule holds its ports beside what it names.
  defp named(%{"target" => target}), do: target
  defp named(selector), do: selector

  defp sum(list, count), do: Enum.reduce(list, 0, &(count.(&1) + &2))
end
