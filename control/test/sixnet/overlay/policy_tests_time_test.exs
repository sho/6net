defmodule Sixnet.Overlay.PolicyTestsTimeTest do
  @moduledoc """
  The tests of a policy have a time to run in, and a policy whose tests have
  not finished by then is refused.

  The time is told here by a clock the test hands in, so nothing waits. It
  stands still but where a test moves it, and it counts how often it is asked:
  a run asks wherever its work is repeated, and cannot stop anywhere else. How
  much it does between two readings is `Sixnet.Overlay.PolicyWithoutEdgesTest`'s
  to hold.
  """

  use SixnetWeb.ConnCase, async: false

  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Idempotency
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicyEvent
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.HuJSON
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Repo
  alias Sixnet.TracedCalls

  @budget Tester.budget_ms()

  setup do
    credential = credential!()
    network = Repo.get!(Network, network!(credential))
    start_clock()
    %{credential: credential, network: network}
  end

  # The clock. It is kept in this process, which is the one that asks it.

  defp start_clock do
    Process.put(:now, 0)
    Process.put(:asked, 0)
  end

  defp clock(move \\ fn _asked -> :ok end) do
    test = self()

    fn ->
      assert self() == test
      Process.put(:asked, asked() + 1)
      move.(asked())
      Process.get(:now)
    end
  end

  # A clock that stands at nothing and says `now` from its `at`th reading on.
  defp jumps(at, now), do: clock(fn asked -> if asked == at, do: Process.put(:now, now) end)

  defp asked, do: Process.get(:asked)

  # Nobody has joined, so each selector is given a device made for the test.
  # One tag reaches the other on 443 and on no other port.
  defp policy(tests) do
    Jason.encode!(%{
      "tagOwners" => %{"tag:from" => ["*"], "tag:to" => ["*"]},
      "acls" => [
        %{"action" => "accept", "proto" => "tcp", "src" => ["tag:from"], "dst" => ["tag:to:443"]}
      ],
      "tests" => tests
    })
  end

  defp passing, do: %{"src" => "tag:from", "accept" => ["tag:to:443"], "deny" => ["tag:to:22"]}
  defp failing, do: %{"src" => "tag:from", "accept" => ["tag:to:22"]}

  # A reading in the second of two tests like it.
  @second 1 + 12 + 3

  defp out_of_time(finished, count) do
    {:error,
     {:invalid_policy,
      [
        %{
          path: "$.tests",
          code: "tests_out_of_time",
          message:
            "the tests did not finish in the 8 seconds they are given: #{finished} of #{count} " <>
              "did. This is a limit on time, not a fault found in the policy. Fewer tests, or " <>
              "fewer targets in a test, finish sooner. The same policy may also be sent again, " <>
              "and may finish when the server is less busy"
        }
      ]}}
  end

  defp save(network, document, clock),
    do: Policies.set(Actor.system(:test), network, document, clock: clock)

  # The locks this connection holds for its transaction.
  defp locks do
    %{rows: [[held]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()"
      )

    held
  end

  # What `passing/0` asks the clock: once for itself, once for its one target's
  # place and once for the addresses that has, once for the one range of its rule, once for the look-up of
  # that rule's source and once for its destination's, once for the one device
  # it opens something at, once for what is opened there and twice for its
  # target's share of that, and once for each of its two answers.
  @a_test 12

  # Three tests, one after another. The run asks once to begin.
  test "a run is stopped at whichever reading finds the time gone, and at none before", ctx do
    document = policy([passing(), passing(), passing()])

    assert {:ok, %{tests_passed: 3}} = Policies.validate(ctx.network, document, clock: clock())
    readings = asked()
    assert readings == 1 + 3 * @a_test

    for at <- 2..readings do
      start_clock()

      assert Policies.validate(ctx.network, document, clock: jumps(at, @budget)) ==
               out_of_time(div(at - 2, @a_test), 3),
             "at reading #{at}"

      # It was the last thing the run did.
      assert asked() == at

      start_clock()

      assert {:ok, %{tests_passed: 3}} =
               Policies.validate(ctx.network, document, clock: jumps(at, @budget - 1)),
             "a millisecond short, at reading #{at}"
    end
  end

  test "one test with many targets is stopped among them", ctx do
    targets = for port <- 1..40, do: "tag:to:#{port}"
    names = for at <- 1..40, do: "user:#{UUIDv7.generate()}:#{at}"

    for {accept, deny} <- [{[], targets}, {[], names}, {["tag:to:443"], targets ++ names}] do
      test =
        Map.reject(%{"src" => "tag:from", "accept" => accept, "deny" => deny}, fn {_side, listed} ->
          listed == []
        end)

      start_clock()
      document = policy([test])
      assert {:ok, %{tests_passed: 1}} = Policies.validate(ctx.network, document, clock: clock())

      # At least once for each target, beside once to begin and once for the
      # test.
      assert asked() >= 1 + 1 + length(accept ++ deny)

      # At its last target it has still not finished.
      last = asked()
      start_clock()

      assert Policies.validate(ctx.network, document, clock: jumps(last, @budget)) ==
               out_of_time(0, 1)
    end
  end

  # What failed before the time ran out is not told: the one thing said is
  # that the run did not finish.
  test "a run that did not finish says nothing of the tests that failed", ctx do
    document = policy([failing(), passing()])

    assert {:error, {:invalid_policy, [%{path: "$.tests[0].accept"}]}} =
             Policies.validate(ctx.network, document, clock: clock())

    last = asked()
    start_clock()

    assert Policies.validate(ctx.network, document, clock: jumps(last, @budget)) ==
             out_of_time(1, 2)
  end

  test "a policy with no tests is told the time when it is read, and not again", ctx do
    assert {:ok, %{tests_passed: 0}} =
             Policies.validate(ctx.network, policy([]), clock: clock())

    assert asked() == 1
  end

  # The time is the whole answer's, so reading the document is in it: a clock
  # that is asked again only once the tests start finds what reading took.
  test "the time starts before the document is read", ctx do
    test = self()

    calls =
      TracedCalls.during([{HuJSON, :parse, 1}, {__MODULE__, :read_clock, 1}], fn ->
        clock = fn -> __MODULE__.read_clock(test) end
        assert {:ok, _checked} = Policies.validate(ctx.network, policy([passing()]), clock: clock)
      end)

    assert [{__MODULE__, :read_clock, 1}, {HuJSON, :parse, 1}, {__MODULE__, :read_clock, 1} | _] =
             Enum.map(calls, & &1.function)
  end

  @doc false
  def read_clock(test) when test == self(), do: 0

  test "a save that ran out of time writes nothing", ctx do
    assert {:ok, before, _meta} = save(ctx.network, policy([passing()]), clock())
    events = Repo.aggregate(NetworkPolicyEvent, :count)
    renders = Repo.aggregate(Oban.Job, :count)

    start_clock()
    document = policy([passing(), passing()])
    assert save(ctx.network, document, jumps(@second, @budget)) == out_of_time(1, 2)

    assert Policies.get(ctx.network.id) == before
    assert Repo.aggregate(NetworkPolicyEvent, :count) == events
    assert Repo.aggregate(Oban.Job, :count) == renders

    # The same document, sent again, finds the time it needs.
    start_clock()
    assert {:ok, saved, %{tests_passed: 2}} = save(ctx.network, document, clock())
    assert saved.revision == before.revision + 1
  end

  # A test is one transaction here, and keeps a lock it has once taken, so a
  # lock the save took and gave back would be seen too.
  test "a save takes no lock before its tests are done, and none where they are not", ctx do
    free = locks()
    document = policy([passing(), passing()])
    unlocked = fn _asked -> assert locks() == free end

    late =
      clock(fn asked ->
        unlocked.(asked)
        if asked == @second, do: Process.put(:now, @budget)
      end)

    assert save(ctx.network, document, late) == out_of_time(1, 2)
    assert asked() == @second
    assert locks() == free

    start_clock()
    assert {:ok, _policy, %{tests_passed: 2}} = save(ctx.network, document, clock(unlocked))
    assert asked() == 1 + 2 * @a_test
    assert locks() > free
  end

  test "a save that names another version than there is reads no document", ctx do
    assert {:ok, saved, _meta} = save(ctx.network, policy([]), clock())
    set = &Policies.set(Actor.system(:test), ctx.network, &1, clock: clock(), expected_etag: &2)

    start_clock()
    assert set.("not a policy", "another") == {:error, :etag_mismatch}
    assert asked() == 0

    assert {:error, {:invalid_policy, _said}} = set.("not a policy", saved.etag)
    assert asked() == 1
  end

  # A key that shared the save's transaction would open one before the tests.
  test "a save with a key claims it, and is answered from it", ctx do
    put = fn status, document, key ->
      path = "/networks/#{ctx.network.id}/policy"
      call!(ctx.credential, :put, path, status, %{policy: document}, %{"idempotency-key" => key})
    end

    calls =
      TracedCalls.during([{Idempotency, :run, 5}], fn ->
        assert %{"revision" => 1} = saved = put.(200, policy([passing()]), "one")
        assert put.(200, policy([passing()]), "one") == saved
      end)

    assert [:recorded, :recorded] = for(call <- calls, do: Enum.at(call.arguments, 3))
    assert Policies.get(ctx.network.id).revision == 1

    # A refusal does not spend the key.
    assert %{"error" => "invalid_policy"} = put.(422, policy([failing()]), "two")
    assert %{"revision" => 2} = put.(200, policy([]), "two")
  end

  # A run is done by whoever asked, so its answer is the end of it. A process
  # started for it could go on after.
  test "a run starts no process that could outlast its answer", ctx do
    document = policy([passing(), passing()])

    assert spawned(fn -> spawn(fn -> :ok end) end) == 1

    for ask <- [&Policies.validate(&1, &2, clock: &3), &save/3] do
      start_clock()

      assert spawned(fn ->
               assert ask.(ctx.network, document, jumps(@second, @budget)) == out_of_time(1, 2)
             end) == 0

      assert asked() == @second
    end
  end

  # How many processes this one starts while `run` runs.
  defp spawned(run) do
    test = self()
    tracer = spawn_link(fn -> count_spawned(test, 0) end)
    :erlang.trace(test, true, [:procs, {:tracer, tracer}])

    try do
      run.()
    after
      :erlang.trace(test, false, [:procs])
    end

    delivery = :erlang.trace_delivered(test)
    assert_receive {:trace_delivered, ^test, ^delivery}, 30_000
    send(tracer, :count)
    assert_receive {:spawned, count}, 30_000
    count
  end

  defp count_spawned(test, count) do
    receive do
      {:trace, ^test, :spawn, _pid, _mfa} -> count_spawned(test, count + 1)
      :count -> send(test, {:spawned, count})
      _other -> count_spawned(test, count)
    end
  end

  # A minute goes by at the question that takes the lock, as if another save
  # had held it that long. It is not the document's.
  test "the time a save waits for the lock is not its tests' time", ctx do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:sixnet, :repo, :query], &__MODULE__.wait_for_lock/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, _policy, %{tests_passed: 1}} = save(ctx.network, policy([passing()]), clock())
    assert Process.get(:now) >= 60_000
    assert asked() == 1 + @a_test
  end

  @doc false
  def wait_for_lock(_event, _measurements, %{query: query}, test) do
    if self() == test and query =~ "pg_advisory_xact_lock",
      do: Process.put(:now, Process.get(:now) + 60_000)
  end

  # A request hands in no clock. The machine's is asked then, as often as one
  # handed in is.
  test "with no clock handed in, a save and a check are timed by the machine's", ctx do
    document = policy([passing()])

    for ask <- [
          fn -> Policies.validate(ctx.network, document) end,
          fn -> Policies.set(Actor.system(:test), ctx.network, document, []) end
        ] do
      readings =
        for call <- TracedCalls.during([{Tester, :clock, 0}], ask), do: call.returned

      assert length(readings) == 1 + @a_test
      [first | _] = readings
      last = List.last(readings)
      assert first <= System.monotonic_time(:millisecond)
      assert last in first..(first + @budget)
    end
  end

  # The sign-in service stops waiting for a policy call after `@read_ms`, and
  # tells its caller to try again. A run stopped after that is heard by nobody.
  # The two seconds are for the rest of the call.
  test "the sign-in service waits two seconds longer than the tests may take" do
    source =
      File.read!(
        Path.expand("../../../../accounts/lib/sixnet_accounts/orgs/policies.ex", __DIR__)
      )

    assert [[_line, digits]] = Regex.scan(~r/^  @read_ms ([\d_]+)$/m, source)
    waits = digits |> String.replace("_", "") |> String.to_integer()

    # And that is what it gives every call it makes here.
    assert source =~ "Client.call(req, Keyword.put_new(opts, :timeout_ms, @read_ms))"
    assert length(Regex.scan(~r/timeout_ms/, source)) == 1

    assert @budget + 2_000 <= waits
  end

  test "the pages give the time the tests have" do
    seconds = "#{div(@budget, 1000)} seconds"
    for page <- ["../docs/policy.md", "README.md"], do: assert(File.read!(page) =~ seconds, page)
  end
end
