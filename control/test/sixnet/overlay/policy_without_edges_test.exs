defmodule Sixnet.Overlay.PolicyWithoutEdgesTest do
  @moduledoc """
  A policy is counted and its tests are answered without an edge being built,
  and what comes out is what the edges say.

  `Sixnet.Overlay.Policy.Compiler.compile/2` builds the edges, and is the
  comparison here: `count/2` is held to how many it gives, with those to a
  link's devices counted before they are merged (`Sixnet.CountedRules`), and
  `Sixnet.Overlay.Policy.Tester` to whether it gives one from a test's source
  to a target. Both on networks and policies made at random
  (`Sixnet.RandomPolicy`), whose rules overlap and repeat, and then on the
  repeats themselves.

  The rest is of what it costs, in work and not in time: the VM counts a
  process's work, and it is the same however busy the machine is. A rule from
  every device to every device is one a check may be sent, and its cost must go
  with the devices and not with the pairs of them. Nor may a run do much
  between two readings of its clock, since that is how late it can stop.
  """

  use ExUnit.Case, async: false

  alias Sixnet.CountedRules
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Limits
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Policy.Warnings
  alias Sixnet.Overlay.Prefix
  alias Sixnet.RandomPolicy
  alias Sixnet.TracedCalls

  describe "the same as the edges" do
    test "the count is how many edges the rules give, on random policies" do
      seen =
        for seed <- 1..1_500, as_named? <- [false, true] do
          %{policy: policy, opts: opts, document: document} = RandomPolicy.build(seed)
          opts = Map.put(opts, :gateway_as_named, as_named?)
          edges = Compiler.compile(policy, opts)

          counted = CountedRules.count(policy, opts)

          assert Compiler.count(policy, opts) == counted,
                 "seed #{seed}, as named #{as_named?}: #{inspect(document, limit: :infinity)}"

          # Its rules to a group alone, which an `acls` rule names with ports.
          to_groups = to_groups(policy)
          grouped = CountedRules.count(to_groups, opts)
          assert Compiler.count(to_groups, opts) == grouped, "seed #{seed}, to groups"

          own = &length(Compiler.compile(&1, %{opts | link_ceilings: %{}}))

          to_guests = {counted - own.(policy), grouped - own.(to_groups)}
          {length(edges), length(Enum.uniq(edges)), grouped, to_guests}
        end

      # Not an empty agreement: many have edges, and in many of those the same
      # edge comes more than once, which a count of what is open would miss.
      assert Enum.count(seen, fn {edges, _, _, _} -> edges > 0 end) > 1_500
      assert Enum.count(seen, fn {edges, unlike, _, _} -> unlike < edges end) > 500
      assert Enum.count(seen, fn {_, _, grouped, _} -> grouped > 0 end) > 200
      assert Enum.count(seen, fn {_, _, _, {to_guests, _}} -> to_guests > 0 end) > 200
      assert Enum.count(seen, fn {_, _, _, {_, by_group}} -> by_group > 0 end) == 0
      assert Compiler.count(nil, %{}) == 0
    end

    # Each target by itself, so that what the tester asked is that target's:
    # the devices it made, the source's addresses and the target's. The edges
    # are compiled with those devices and searched, as an answer of a compile.
    test "each target's answer is whether a compile has an edge for it, on random policies" do
      answers =
        for seed <- 1..400,
            %{policy: policy, opts: opts, network: network} = RandomPolicy.build(seed),
            test <- policy["tests"],
            {side, target} <-
              Enum.map(test["accept"], &{"accept", &1}) ++ Enum.map(test["deny"], &{"deny", &1}) do
          alone = %{test | "accept" => [], "deny" => []} |> Map.put(side, [target])

          [%{arguments: [_prepared, made, asked, _step]}] =
            TracedCalls.during([{Compiler, :opened_from, 4}], fn ->
              send(self(), {:said, Tester.run(%{policy | "tests" => [alone]}, network, opts)})
            end)

          assert_received {:said, said}
          open? = match?({:ok, 1}, said) == (side == "accept")

          assert open? == edge?(policy, opts, made, asked, target["port"]),
                 "seed #{seed}: #{inspect(alone)}"

          open?
        end

      assert Enum.count(answers, & &1) > 300
      assert Enum.count(answers, &(not &1)) > 300
    end

    # And together: a test's failures are those of its targets.
    test "a random policy's tests fail at the targets that fail alone" do
      for seed <- 1..400 do
        %{policy: policy, opts: opts, network: network} = RandomPolicy.build(seed)
        run = &Tester.run(%{policy | "tests" => &1}, network, opts)

        apart =
          for test <- policy["tests"] do
            case run.([test]) do
              {:ok, 1} -> []
              {:error, failures} -> Enum.map(failures, & &1.message)
            end
          end

        case run.(policy["tests"]) do
          {:ok, count} ->
            assert count == length(apart) and Enum.concat(apart) == []

          {:error, failures} ->
            assert Enum.map(failures, & &1.message) == Enum.concat(apart), "seed #{seed}"
        end
      end
    end
  end

  # What `autogroup:self` names beside the gateway, or beside a machine of the
  # platform's, is what its rule opens something at.
  test "`autogroup:self` names the devices an edge goes to, on random policies" do
    seen =
      for seed <- 1..1_500,
          %{policy: policy, opts: opts} = RandomPolicy.build(seed),
          policy = to_self(policy),
          %{selector: "autogroup:self", side: :dst} = naming <-
            Compiler.naming_the_gateway(policy, opts) ++
              Compiler.naming_platform_machines(policy, opts) do
        [_, at] = Regex.run(~r/^\$\.acls\[(\d+)\]/, naming.path)
        rule = Enum.at(policy["acls"], String.to_integer(at))

        opened =
          for {_src, dst, _proto, _range} <- Compiler.compile(%{policy | "acls" => [rule]}, opts),
              uniq: true,
              do: dst

        assert naming.others == length(opened), "seed #{seed}: #{inspect(rule)}"
        naming.others
      end

    assert Enum.count(seen, &(&1 > 0)) > 50
    assert Enum.count(seen, &(&1 == 0)) > 50
  end

  test "what names the gateway or a machine of the platform's is one answer, on random policies" do
    seen =
      for seed <- 1..1_500, own? <- [false, true] do
        %{policy: policy, opts: opts} = RandomPolicy.build(seed)
        policy = if own?, do: to_self(policy), else: policy

        gateway =
          policy |> Compiler.naming_the_gateway(opts) |> Enum.map(&Map.delete(&1, :at_gateway))

        machines = Compiler.naming_platform_machines(policy, opts)

        assert Compiler.naming_the_platforms(policy, opts) == %{
                 gateway: gateway,
                 machines: machines
               },
               "seed #{seed}"

        {gateway != [], machines != []}
      end

    for both <- [{true, false}, {false, true}, {true, true}, {false, false}],
        do: assert(Enum.count(seen, &(&1 == both)) > 100, inspect(both))
  end

  # The policy with each rule of its `acls` to `autogroup:self` on every port,
  # and no grant.
  defp to_self(policy) do
    own = %{"target" => "autogroup:self", "port_ranges" => [[0, 65_535]]}

    %{
      policy
      | "acls" => for(rule <- policy["acls"], do: %{rule | "dst" => [own]}),
        "grants" => []
    }
  end

  # The policy with no `acls` destination but a group, and no grant.
  defp to_groups(policy) do
    acls =
      for %{"dst" => dst} = rule <- policy["acls"],
          do: %{rule | "dst" => Enum.filter(dst, &String.starts_with?(&1["target"], "group:"))}

    %{policy | "acls" => acls, "grants" => []}
  end

  # Whether the edges, compiled with the devices the test made beside the
  # network's, have one from the source to the target.
  defp edge?(policy, opts, made, asked, port) do
    opts = %{
      opts
      | grants: made.grants ++ opts.grants,
        claims: Map.merge(opts.claims, made.claims)
    }

    policy
    |> Compiler.compile(opts)
    |> Enum.any?(fn {src, dst, proto, {first, last}} ->
      src in asked.from and dst in asked.to and port in first..last and
        (proto == asked.proto or (is_nil(proto) and asked.proto in [6, 17, 58]))
    end)
  end

  # ── Repeats ───────────────────────────────────────────────────────────────

  # Four devices, the last two of one person. What each document comes to is
  # counted by hand.
  test "what is written twice is counted as a compile builds it" do
    network = network()
    opts = devices(network, 4, fn at -> if at > 2, do: "ada@example.com" end)
    d1 = RandomPolicy.address(network, 1)

    for {what, count, document} <- [
          {"every device to every other", 12, [acl(["*"], ["*:1"])]},
          {"a source by three names is one", 3, [acl(["d1", d1, "#{d1}/128"], ["*:1"])]},
          {"a source named twice in a group and beside it is one", 6,
           [acl(["group:ada", "ada@example.com"], ["*:1"])]},
          {"a group is the devices of its members, as a destination too", 6,
           [acl(["*"], ["group:ada:1"])]},
          {"a group and one of its members are two destinations", 4,
           [acl(["d1"], ["group:ada:1", "ada@example.com:1"])]},
          {"a destination by two names is two", 6, [acl(["*"], ["d1:1", "[#{d1}]:1"])]},
          {"a rule written twice is two", 24, [acl(["*"], ["*:1"]), acl(["*"], ["*:1"])]},
          {"two rules that overlap are counted for each", 15,
           [acl(["*"], ["*:1"]), acl(["d1"], ["*:1-5"])]},
          {"ranges that touch are one, and that do not are two", 24, [acl(["*"], ["*:1,2,9"])]},
          {"a device is not opened to itself", 0, [acl(["d1"], ["d1:1"])]},
          {"a person's devices to each other", 2, [acl(["*"], ["autogroup:self:1"])]},
          {"a person's devices to each other, as a source too", 2,
           [acl(["autogroup:self"], ["autogroup:self:1"])]},
          {"a name nobody has", 0, [acl(["nobody"], ["*:1"])]}
        ] do
      policy = policy(network, %{"acls" => document})
      assert length(Compiler.compile(policy, opts)) == count, what
      assert Compiler.count(policy, opts) == count, what
    end

    # `ip` entries may say one thing twice, and each is given.
    grant = %{"src" => ["d1"], "dst" => ["*"], "ip" => ["tcp:1", "tcp:1-3", "*"]}
    policy = policy(network, %{"grants" => [grant]})
    assert length(Compiler.compile(policy, opts)) == 9
    assert Compiler.count(policy, opts) == 9
  end

  # ── What it costs ─────────────────────────────────────────────────────────

  # Twice the devices is twice the work, and four times the pairs. Every shape
  # is from every device to every device on as many ports as a policy may open.
  test "the work of a count, and of a test from every device, goes with the devices" do
    openings = Limits.most().openings
    ports = Enum.map_join(1..openings, ",", &"#{&1 * 2}")

    for {what, dst} <- [{"to every device", "*"}, {"to one's own devices", "autogroup:self"}] do
      work = fn devices ->
        network = network()
        opts = devices(network, devices, fn _at -> "ada@example.com" end)

        policy =
          policy(network, %{
            "acls" => [acl(["*"], ["#{dst}:#{ports}"])],
            "tests" => [
              %{"src" => whole(network), "accept" => ["d1:2"], "deny" => ["d1:3", "d2:5"]}
            ]
          })

        count = fn ->
          assert Compiler.count(policy, opts) == devices * (devices - 1) * openings
        end

        run = fn -> assert Tester.run(policy, network, opts) == {:ok, 1} end
        {reductions(count), reductions(run)}
      end

      {count, run} = work.(100)
      {twice_count, twice_run} = work.(200)
      edges = 200 * 199 * openings

      for {part, once, twice} <- [{"count", count, twice_count}, {"test", run, twice_run}] do
        assert twice < 3 * once, "a #{part} #{what}: #{once}, then #{twice}"
        assert twice < edges / 10, "a #{part} #{what}: #{twice}, of #{edges} edges"
      end
    end
  end

  # A warning says what an entry names, and not each pair it would open.
  test "the work of the warnings on a person's own devices goes with the devices" do
    work = fn devices ->
      network = network()
      opts = devices(network, devices, fn _at -> "ada@example.com" end)

      policy =
        policy(network, %{
          "groups" => %{},
          "acls" => [acl(["*"], ["autogroup:self:1", "autogroup:self:2"])]
        })

      # One of them is on the gateway's node, which the entries name too.
      gateway = %NodeService{
        id: UUIDv7.generate(),
        node_id: hd(opts.grants).node_id,
        kind: :gateway,
        port: 8443,
        status: :approved
      }

      opts =
        Map.merge(opts, %{
          services: [gateway],
          platform_machines: MapSet.new([gateway.node_id]),
          subjects_by_handle: %{"ada@example.com" => %{}}
        })

      assert [%{others: others}, %{}] = Compiler.naming_the_gateway(policy, opts)
      assert others == devices - 1

      reductions(fn -> assert Warnings.check(policy, opts) == [] end)
    end

    once = work.(200)
    twice = work.(400)
    assert twice < 3 * once, "#{once}, then #{twice}"
  end

  # Four devices, and three prefixes of them all in a group that five rules name.
  test "the warnings look a selector up once, and none where there is nothing to name" do
    network = network()
    opts = Map.put(devices(network, 4, fn _at -> nil end), :subjects_by_handle, %{})
    address = :inet.ntoa(network.overlay_prefix.address)
    [widest | _] = prefixes = for length <- [80, 90, 100], do: "#{address}/#{length}"

    policy =
      policy(network, %{
        "groups" => %{"group:all" => prefixes},
        "acls" =>
          for(port <- 1..5, do: acl(["group:all"], ["group:all:#{port}", "[#{widest}]:#{port}"]))
      })

    # A prefix is made a range each time it is looked up.
    asked = fn opts ->
      TracedCalls.during([{Validator, :cidr_range, 2}], fn ->
        send(self(), {:warned, Enum.map(Warnings.check(policy, opts), & &1.code)})
      end)
      |> length()
    end

    assert asked.(opts) == 0
    assert_received {:warned, before}

    # The group on either side, and a prefix as a destination.
    [first | _] = opts.grants
    gateway = %NodeService{node_id: first.node_id, kind: :gateway, port: 8443, status: :approved}

    for services <- [[gateway], []] do
      opts =
        Map.merge(opts, %{services: services, platform_machines: MapSet.new([first.node_id])})

      assert asked.(opts) == 3 + 3 + 1
      assert_received {:warned, ^before}
    end
  end

  # And what it holds: a process that is ended when it holds more than a few
  # megabytes answers all the same. The edges are hundreds.
  test "neither holds more than the devices" do
    network = network()
    opts = devices(network, 200, fn _at -> nil end)
    ports = Enum.map_join(1..Limits.most().openings, ",", &"#{&1 * 2}")

    policy =
      policy(network, %{
        "acls" => [acl(["*"], ["*:#{ports}"])],
        "tests" => [%{"src" => whole(network), "accept" => ["d1:2"]}]
      })

    assert within_words(2_000_000, fn -> Compiler.count(policy, opts) end) ==
             200 * 199 * Limits.most().openings

    assert within_words(2_000_000, fn -> Tester.run(policy, network, opts) end) == {:ok, 1}
    assert within_words(2_000_000, fn -> length(Compiler.compile(policy, opts)) end) == :killed
  end

  # A selector that names every device, written as often as a list may hold it,
  # is looked up once.
  test "a source written again is not looked up again" do
    network = network()
    opts = devices(network, 20, fn _at -> nil end)

    readings = fn sources ->
      policy =
        policy(network, %{
          "acls" => [acl(sources, ["*:1"])],
          "tests" => [%{"src" => "d1", "accept" => ["d2:1"]}]
        })

      length(work_between_readings(policy, network, opts))
    end

    assert readings.(["*"]) == readings.(List.duplicate("*", 9_000))
  end

  # ── How late a run can stop ───────────────────────────────────────────────

  # A run that is out of time says so at its next reading of the clock, so the
  # most it does between two is how late it is. Each shape has a part that is
  # long, and none may have it unread: the longest step is a look at every
  # device, whatever the policy holds and whatever a test's source names.
  test "between two readings of the clock is no more than a look at every device" do
    openings = Limits.most().openings
    ports = Enum.map_join(1..openings, ",", &"#{&1 * 2}")

    shapes = %{
      "one test, from every device to every device" => fn network ->
        %{
          "acls" => [acl(["*"], ["*:#{ports}"])],
          "tests" => [%{"src" => whole(network), "deny" => ["[#{whole(network)}]:3"]}]
        }
      end,
      "as many destinations as there may be" => fn network ->
        %{
          "acls" => [acl(["*"], for(port <- 1..openings, do: "*:#{port * 2}"))],
          "tests" => [%{"src" => whole(network), "accept" => ["[#{whole(network)}]:4"]}]
        }
      end,
      "sources that are each looked up" => fn network ->
        sources = for at <- 1..2_000, do: "#{RandomPolicy.address(network, at * 256)}/120"

        %{
          "acls" => [acl(sources, ["*:1"])],
          "tests" => [%{"src" => "d1", "deny" => ["d2:1"]}]
        }
      end,
      "a group of many members" => fn _network ->
        %{
          "groups" => %{"group:g" => for(at <- 1..2_000, do: "d#{at}")},
          "acls" => [acl(["group:g"], ["group:g:1"])],
          "tests" => [%{"src" => "d1", "accept" => ["d2:1"]}]
        }
      end,
      "as many ports asked about as there may be" => fn _network ->
        %{
          "acls" => [acl(["*"], ["*:#{ports}"])],
          "tests" => [
            %{"src" => "d1", "deny" => for(at <- 1..9_900, do: "d2:#{2 * (openings + at) + 1}")}
          ]
        }
      end,
      "targets that each name every device" => fn network ->
        hosts = Map.new(1..500, &{"h#{&1}", whole(network)})

        %{
          "hosts" => hosts,
          "acls" => [acl(["*"], ["*:#{ports}"])],
          "tests" => [%{"src" => "d1", "accept" => for(at <- 1..500, do: "h#{at}:2")}]
        }
      end
    }

    for {shape, document} <- shapes do
      most = fn devices ->
        network = network()
        opts = devices(network, devices, fn _at -> nil end)
        between = work_between_readings(policy(network, document.(network)), network, opts)
        {Enum.max(between), Enum.sum(between)}
      end

      {longest, _whole} = most.(200)
      {twice_longest, twice_whole} = most.(400)
      assert twice_longest < 3 * longest, "#{shape}: #{longest}, then #{twice_longest}"
      # What reading a place takes, a few times over, for each device.
      assert twice_longest < 600 * 400, "#{shape}: #{twice_longest} of #{twice_whole}"
    end
  end

  # ── Networks ──────────────────────────────────────────────────────────────

  defp network do
    %Network{
      id: UUIDv7.generate(),
      slug: "acme",
      name: "acme",
      overlay_prefix: Prefix.for_index(2 * 0x10000)
    }
  end

  # Devices `d1` to `d<count>`, each the person's `whose` says, or nobody's.
  defp devices(network, count, whose) do
    rows =
      for at <- 1..count do
        node = UUIDv7.generate()

        grant = %NodeGrant{
          id: UUIDv7.generate(),
          node_id: node,
          organization_id: network.id,
          organization: network,
          host_index: at,
          dns_label: "d#{at}",
          tags: [],
          status: :active
        }

        handle = whose.(at)

        {grant,
         {node, %{handle: handle, user_id: handle && "0195f3a0-0000-7000-8000-000000000001"}}}
      end

    %{
      grants: Enum.map(rows, &elem(&1, 0)),
      claims: Map.new(rows, &elem(&1, 1)),
      services: [],
      platform_machines: MapSet.new()
    }
  end

  defp policy(network, document) do
    document = Map.put_new(document, "groups", %{"group:ada" => ["ada@example.com", "d3"]})
    {:ok, policy} = Validator.validate(document, network.overlay_prefix)
    policy
  end

  defp acl(src, dst), do: %{"action" => "accept", "proto" => "tcp", "src" => src, "dst" => dst}
  defp whole(network), do: "#{:inet.ntoa(network.overlay_prefix.address)}/80"

  # ── Work ──────────────────────────────────────────────────────────────────

  defp reductions(run) do
    before = work()
    run.()
    work() - before
  end

  defp work do
    {:reductions, work} = Process.info(self(), :reductions)
    work
  end

  # The work a run does from each reading of its clock to the next, and from
  # the last to its end.
  defp work_between_readings(policy, network, opts) do
    test = self()
    readings = :counters.new(1, [])
    kept = :ets.new(:readings, [:ordered_set])

    clock = fn ->
      assert self() == test
      :counters.add(readings, 1, 1)
      :ets.insert(kept, {:counters.get(readings, 1), work()})
      0
    end

    assert {:ok, 1} = Tester.run(policy, network, Map.put(opts, :clock, clock))
    at = Enum.map(:ets.tab2list(kept), &elem(&1, 1)) ++ [work()]
    Enum.zip_with(at, tl(at), &(&2 - &1))
  end

  # What `run` answers in a process that may hold so many words, or `:killed`.
  defp within_words(words, run) do
    test = self()

    {pid, ref} =
      :erlang.spawn_opt(fn -> send(test, {self(), run.()}) end, [
        :monitor,
        max_heap_size: %{size: words, kill: true, error_logger: false}
      ])

    receive do
      {^pid, answer} -> answer
      {:DOWN, ^ref, :process, ^pid, reason} -> reason
    end
  end
end
