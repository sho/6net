defmodule Sixnet.Overlay.PolicyLimitsTest do
  @moduledoc """
  How much a policy may hold, and what one that is refused is told.

  Each limit is asked at its number and one past it. The number of openings is
  taken from `Limits.most/0`, so it is changed there and in the README, and
  nowhere here. What a document holds is counted by hand here, and the README's query, which names the stored policies
  that are over a limit, is held to the same counts.
  """

  use SixnetWeb.ConnCase, async: true

  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Limits
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Repo

  # As many in `acls` and `grants` together as in `exports`.
  @openings Limits.most().openings
  @half div(@openings, 2)

  setup do
    credential = credential!()
    id = network!(credential)
    %{credential: credential, network: Repo.get!(Network, id)}
  end

  # `count` ranges of one port, no two of which touch.
  defp ports(count), do: Enum.map_join(1..count, ",", &"#{&1 * 2}")

  defp acl(dsts, srcs \\ ["*"]),
    do: %{"action" => "accept", "proto" => "tcp", "src" => srcs, "dst" => dsts}

  defp grant(dsts, ips), do: %{"src" => ["*"], "dst" => dsts, "ip" => ips}
  defp ips(count), do: for(at <- 1..count, do: "tcp:#{at * 2}")
  defp members(count), do: for(at <- 1..count, do: "p#{at}@example.com")

  defp check(network, document), do: Policies.validate(network, Jason.encode!(document))

  defp refused(network, document) do
    assert {:error, {:invalid_policy, diagnostics}} = check(network, document)
    diagnostics
  end

  # Each shape at the most it may hold of one thing, the same with one more,
  # and where and what the refusal says.
  test "a policy may hold as much as each limit says, and no more", ctx do
    exported = &%{"to" => "other", "dst" => ["*"], "ip" => ips(&1)}

    # Ninety-nine members, named a hundred and one times, and the destination.
    named = fn more ->
      %{
        "groups" => %{"group:all" => members(99)},
        "acls" => [acl(["*:22"], List.duplicate("group:all", 101) ++ more)]
      }
    end

    # A hundred members, as a destination of each of the three.
    aimed = fn srcs ->
      %{
        "groups" => %{"group:all" => members(100)},
        "acls" => [acl(List.duplicate("group:all:22", 97), srcs)],
        "grants" => [grant(["group:all"], ips(1)), grant(List.duplicate("*", 97), ips(1))],
        "exports" => [%{"to" => "other", "dst" => ["group:all"], "ip" => ips(1)}]
      }
    end

    shapes = [
      {"openings of one acl", %{"acls" => [acl(["*:#{ports(@openings)}"])]},
       %{"acls" => [acl(["*:#{ports(@openings + 1)}"])]}, "$",
       "#{@openings} openings in acls and grants", @openings + 1},
      {"openings of one grant", %{"grants" => [grant(["*", "*"], ips(@half))]},
       %{"grants" => [grant(["*", "*"], ips(@half + 1))]}, "$",
       "#{@openings} openings in acls and grants", 2 * (@half + 1)},
      {"openings of both",
       %{
         "acls" => List.duplicate(acl(["*:22"]), @half),
         "grants" => [grant(["*"], ips(@openings - @half))]
       },
       %{
         "acls" => List.duplicate(acl(["*:22"]), @half + 1),
         "grants" => [grant(["*"], ips(@openings - @half))]
       }, "$", "#{@openings} openings in acls and grants", @openings + 1},
      {"openings of exports, beside as many of rules",
       %{
         "acls" => [acl(["*:#{ports(@openings)}"])],
         "exports" => [exported.(@half), exported.(@openings - @half)]
       }, %{"exports" => [exported.(@half), exported.(@openings - @half + 1)]}, "$.exports",
       "#{@openings} openings in exports", @openings + 1},
      {"look-ups", named.([]), named.(["*"]), "$", "10000 sources and destinations", 10_001},
      {"look-ups of destinations", aimed.(["*"]), aimed.(["*", "*"]), "$",
       "10000 sources and destinations", 10_001},
      {"entries of a group", %{"groups" => %{"group:all" => members(10_000)}},
       %{"groups" => %{"group:all" => members(10_001)}}, "$", "10000 entries", 10_001},
      {"entries of every list",
       %{
         "groups" => %{"group:all" => members(9_991)},
         "tagOwners" => %{"tag:a" => ["*"]},
         "grants" => [grant(["*"], ips(1))],
         "exports" => [exported.(1)],
         "tests" => [
           %{"src" => "nobody", "accept" => ["tag:a:2"], "deny" => ["tag:a:3", "tag:a:4"]}
         ]
       },
       %{
         "groups" => %{"group:all" => members(9_991)},
         "tagOwners" => %{"tag:a" => ["*"]},
         "grants" => [grant(["*"], ips(1))],
         "exports" => [exported.(1)],
         "tests" => [
           %{"src" => "nobody", "accept" => ["tag:a:2"], "deny" => List.duplicate("tag:a:3", 3)}
         ]
       }, "$", "10000 entries", 10_001}
    ]

    for {shape, most, past, path, limit, holds} <- shapes do
      assert {:ok, _checked} = check(ctx.network, most), shape
      assert [%{path: ^path, code: "too_large", message: message}] = refused(ctx.network, past)
      assert message =~ limit, shape
      assert message =~ ~r/; this one has #{holds}$/, shape
    end
  end

  test "ranges that touch are one opening, and an empty group is one look-up", ctx do
    touching = %{"acls" => [acl(["*:" <> Enum.map_join(1..3000, ",", &"#{&1}")])]}
    assert {:ok, _checked} = check(ctx.network, touching)

    {:ok, parsed} =
      Validator.validate(
        %{
          "groups" => %{"group:none" => [], "group:two" => ["a", "b"]},
          "acls" => [acl(["*:1,2,3,9"], ["group:none", "group:two", "group:two"])]
        },
        ctx.network.overlay_prefix
      )

    assert Limits.size(parsed) == %{entries: 6, openings: 2, export_openings: 0, lookups: 6}
  end

  test "every diagnostic says what kind of reason it is", ctx do
    many = fn count, name -> Map.new(1..count, &{"#{name}#{&1}", ["*"]}) end

    for {document, code} <- [
          {"{ /* oops", "invalid"},
          {"[]", "invalid"},
          {~s({"acls": [}), "invalid"},
          {Jason.encode!(%{"ssh" => []}), "invalid"},
          {Jason.encode!(%{"acls" => [acl(["*:0"])]}), "invalid"},
          {String.duplicate(" ", 256 * 1024 + 1), "too_large"},
          {Jason.encode!(%{"tagOwners" => many.(257, "tag:t")}), "too_large"},
          {Jason.encode!(%{"groups" => many.(257, "group:g")}), "too_large"},
          {Jason.encode!(%{"hosts" => many.(1001, "h")}), "too_large"},
          {Jason.encode!(%{"acls" => List.duplicate(acl(["*:1"]), 1001)}), "too_large"},
          {Jason.encode!(%{"grants" => List.duplicate(grant(["*"], ["*"]), 1001)}), "too_large"},
          {Jason.encode!(%{"exports" => List.duplicate(%{}, 257)}), "too_large"},
          {Jason.encode!(%{"tests" => List.duplicate(%{}, 257)}), "too_large"},
          {Jason.encode!(%{"tests" => [%{"src" => "a", "accept" => ["b:1"]}]}), "test_failed"},
          {Jason.encode!(%{
             "acls" => [acl(["*:*"])],
             "tests" => [%{"src" => "a", "deny" => ["b:1"]}]
           }), "test_failed"}
        ] do
      assert {:error, {:invalid_policy, [diagnostic]}} = Policies.validate(ctx.network, document)
      assert %{code: ^code, path: "$" <> _, message: message} = diagnostic
      assert is_binary(message)
    end
  end

  # A list of everything wrong is no help past a point, and its length is the
  # sender's to choose.
  test "a hundred diagnostics are listed, and then how many more there are", ctx do
    wrong = fn count -> %{"acls" => [acl(List.duplicate("x", count))]} end

    all = refused(ctx.network, wrong.(100))
    assert Enum.map(all, & &1.path) == for(at <- 0..99, do: "$.acls[0].dst[#{at}]")

    listed = refused(ctx.network, wrong.(9_999))
    assert Enum.take(listed, 100) == all

    assert Enum.drop(listed, 100) == [
             %{path: "$", message: "and 9899 more, not listed", code: "invalid"}
           ]

    failing = %{"tests" => [%{"src" => "a", "accept" => List.duplicate("b:1", 102)}]}

    assert [%{path: "$", message: "and 2 more, not listed", code: "test_failed"}] =
             ctx.network |> refused(failing) |> Enum.drop(100)
  end

  test "what is under a wrong name is not looked at, and a long name is not said whole", ctx do
    long = String.duplicate("a", 5_000)

    for section <- ["groups", "tagOwners"] do
      assert [%{path: path, code: "invalid"}] =
               refused(ctx.network, %{section => %{long => List.duplicate(7, 50)}})

      assert path == "$.#{section}.#{long}"
    end

    # Over the API it is refused as any other fault is.
    wrong = %{policy: Jason.encode!(%{"groups" => %{"wrong" => ["group:x"]}})}
    asked = "/networks/#{ctx.network.id}/policy"

    for {method, path} <- [{:put, asked}, {:post, asked <> "/validate"}] do
      assert %{"error" => "invalid_policy", "diagnostics" => [%{"path" => "$.groups.wrong"}]} =
               call!(ctx.credential, method, path, 422, wrong)
    end

    assert [%{message: message}, _second] =
             refused(ctx.network, %{"tests" => [%{"src" => long, "accept" => ["b:1", "b:2"]}]})

    assert byte_size(message) < 300
  end

  # Four times the entries is four times the work, right or wrong. Building a
  # list by adding to its end makes it nearer sixteen.
  test "the work of reading a list goes with its length", ctx do
    lists = %{
      "right members" => &%{"groups" => %{"group:g" => members(&1)}},
      "right owners" => &%{"tagOwners" => %{"tag:t" => members(&1)}},
      "right destinations" => &%{"acls" => [acl(List.duplicate("*:22", &1))]},
      "wrong destinations" => &%{"acls" => [acl(List.duplicate("x", &1))]},
      "wrong members" => &%{"groups" => %{"group:g" => List.duplicate(7, &1)}},
      "right targets" => &%{"tests" => [%{"src" => "a", "deny" => List.duplicate("b:1", &1)}]}
    }

    for {name, list} <- lists do
      work = fn count ->
        document = list.(count)
        reductions(fn -> Validator.validate(document, ctx.network.overlay_prefix) end)
      end

      assert work.(9_000) < 6 * work.(2_250), name
    end
  end

  defp reductions(run) do
    {:reductions, before} = Process.info(self(), :reductions)
    run.()
    {:reductions, later} = Process.info(self(), :reductions)
    later - before
  end

  test "a save past a limit writes nothing, over the API as here", ctx do
    path = "/networks/#{ctx.network.id}/policy"
    past = Jason.encode!(%{"acls" => [acl(["*:#{ports(@openings + 1)}"])]})

    for {method, path} <- [{:put, path}, {:post, path <> "/validate"}] do
      answer = call!(ctx.credential, method, path, 422, %{policy: past})

      assert %{
               "error" => "invalid_policy",
               "diagnostics" => [%{"path" => "$", "code" => "too_large", "message" => _}]
             } = answer
    end

    assert %{"policy" => nil, "revision" => 0} = call!(ctx.credential, :get, path, 200)
  end

  # ── What was stored before ────────────────────────────────────────────────

  # A policy as a release without these limits stored it.
  defp stored!(network, document) do
    sections = %{"groups" => %{}, "hosts" => %{}, "tagOwners" => %{}}
    lists = %{"acls" => [], "grants" => [], "exports" => [], "tests" => []}

    Repo.insert!(%NetworkPolicy{
      organization_id: network.id,
      raw_policy: Jason.encode!(document),
      parsed_policy: sections |> Map.merge(lists) |> Map.merge(document),
      etag: "stored",
      revision: 1
    })
  end

  defp ranges(count), do: for(at <- 1..count, do: [at * 2, at * 2])

  test "a stored policy past a limit is still what the network has, and is refused when saved",
       ctx do
    member = member!(ctx.credential, ctx.network.id)
    [one, two] = for _ <- 1..2, do: node!(ctx.network.id, %{user_id: member})
    target = %{"target" => "*", "port_ranges" => ranges(@openings + 1)}
    stored!(ctx.network, %{"acls" => [%{acl([target]) | "proto" => 6}]})

    asked =
      "/networks/#{ctx.network.id}/check?from=#{one}&to=#{two}&port=#{2 * (@openings + 1)}&proto=tcp"

    assert %{"allowed" => true} = call!(ctx.credential, :get, asked, 200)

    again = %{policy: Jason.encode!(%{"acls" => [acl(["*:#{ports(@openings + 1)}"])]})}

    assert %{"diagnostics" => [%{"code" => "too_large"}]} =
             call!(ctx.credential, :put, "/networks/#{ctx.network.id}/policy", 422, again)

    assert Policies.get(ctx.network.id).etag == "stored"
  end

  test "the README's query names the networks over a limit, with what `Limits` counts", ctx do
    query = readme_query()
    refute query =~ ~r/\b(insert|update|delete|alter|drop)\b/i

    acl = fn count, srcs ->
      %{acl([%{"target" => "*", "port_ranges" => ranges(count)}], srcs) | "proto" => 6}
    end

    rule = fn dsts, count ->
      %{"dst" => dsts, "ip" => [%{"proto" => 6, "port_ranges" => ranges(count)}]}
    end

    groups = %{"group:none" => [], "group:all" => members(100)}

    # Something of everything, and under every limit but the one it is over.
    all = %{
      "groups" => groups,
      "tagOwners" => %{"tag:a" => ["*", "x"]},
      "acls" => [
        acl.(3, ["group:none", "group:all", "x"]),
        %{acl.(1, ["*"]) | "dst" => [%{"target" => "group:all", "port_ranges" => ranges(2)}]}
      ],
      "grants" => [Map.put(rule.(["group:all", "*"], 4), "src", ["*"])],
      "exports" => [Map.put(rule.(["*", "x", "tag:a"], 5), "to", "other")],
      "tests" => [%{"src" => "a", "proto" => 6, "accept" => [%{}, %{}], "deny" => [%{}]}]
    }

    policies = %{
      "at every limit" => %{
        "groups" => %{"group:all" => members(99)},
        "acls" => [acl.(@openings, List.duplicate("group:all", 101))],
        "exports" => []
      },
      "nothing" => %{},
      "openings" => %{all | "acls" => [acl.(@openings, ["group:none", "group:all", "x"])]},
      "openings of exports" => %{
        all
        | "exports" => [Map.put(rule.(["*", "x"], @half + 1), "to", "other")]
      },
      "look-ups" => %{all | "acls" => [acl.(3, List.duplicate("group:all", 100))]},
      "entries" => %{
        all
        | "groups" => %{"group:all" => members(100), "group:b" => members(9_900)}
      }
    }

    expected =
      for {name, document} <- policies, reduce: [] do
        named ->
          network = Repo.get!(Network, network!(ctx.credential))
          size = Limits.size(stored!(network, document).parsed_policy)
          over? = Enum.any?(Limits.most(), fn {what, most} -> size[what] > most end)
          assert over? == name not in ["at every limit", "nothing"], name

          if over?,
            do: [
              [network.slug, size.entries, size.openings, size.export_openings, size.lookups]
              | named
            ],
            else: named
      end

    slugs = Enum.map(expected, &hd/1)
    %{rows: rows} = Repo.query!(query)
    # Another test's policy may be there too: this asks after these.
    rows =
      for [_id, slug | counts] <- rows, slug in slugs, do: [slug | Enum.map(counts, &whole/1)]

    assert Enum.sort(rows) == Enum.sort(expected)
    assert length(rows) == 4
  end

  defp whole(%Decimal{} = count), do: Decimal.to_integer(count)
  defp whole(count), do: count

  defp readme_query do
    [_before, rest] =
      "README.md"
      |> File.read!()
      |> String.split("### The limits on a policy, at the deploy that first has them", parts: 2)

    [_before, rest] = String.split(rest, "```sql\n", parts: 2)
    [query, _after] = String.split(rest, "```", parts: 2)
    query
  end

  test "the README gives the limits there are" do
    readme = File.read!("README.md")
    most = Map.new(Limits.most(), fn {what, count} -> {what, thousands(count)} end)

    for said <- [
          "**Openings: #{most.openings}** in `acls` and `grants` together, and " <>
            "#{most.export_openings} in `exports`",
          "**Entries: #{most.entries}**",
          "**Look-ups: #{most.lookups}**"
        ],
        do: assert(readme =~ said)
  end

  defp thousands(count) when count < 1_000, do: "#{count}"

  defp thousands(count),
    do: "#{div(count, 1_000)},#{count |> rem(1_000) |> to_string() |> String.pad_leading(3, "0")}"
end
