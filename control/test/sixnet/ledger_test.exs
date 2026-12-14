defmodule Sixnet.LedgerTest do
  use Sixnet.DataCase, async: true

  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Events
  alias Sixnet.Ledger
  alias Sixnet.Ledger.Registry
  alias Sixnet.LedgerFixture.Counter
  alias Sixnet.LedgerFixture.Event

  setup do
    %{spec: Event.ledger_spec(), counter: UUIDv7.generate(), org: UUIDv7.generate()}
  end

  defp add(ctx, amounts, actor \\ nil, opts \\ []) do
    events = Enum.map(amounts, &%{kind: "added", amount: &1})
    opts = Keyword.put_new(opts, :organization_id, ctx.org)
    Ledger.append_now(Repo, ctx.spec, ctx.counter, actor, events, opts)
  end

  describe "append" do
    test "numbers events per subject and continues the stream", ctx do
      assert {:ok, [first, second]} = add(ctx, [1, 2])
      assert {:ok, [third]} = add(ctx, [3])

      assert Enum.map([first, second, third], & &1.seq) == [1, 2, 3]
      assert Enum.map(Ledger.stream(ctx.spec, ctx.counter), & &1.amount) == [1, 2, 3]
    end

    test "numbers events across the organisation as well", ctx do
      other = %{ctx | counter: UUIDv7.generate()}

      assert {:ok, [a]} = add(ctx, [1])
      assert {:ok, [b]} = add(other, [1])

      assert {a.seq, a.org_seq} == {1, 1}
      assert {b.seq, b.org_seq} == {1, 2}
    end

    test "stores a snapshot of the actor beside each event", ctx do
      actor =
        Actor.new(:user,
          id: 42,
          display: "Ada",
          correlation_id: UUIDv7.generate(),
          causation_id: UUIDv7.generate(),
          detail: %{"via" => "console"}
        )

      assert {:ok, [event]} = add(ctx, [1], actor)

      assert event.actor_kind == "user"
      assert event.actor_subject_id == "42"
      assert event.actor_display == "Ada"

      assert event.actor_principal == %{
               "kind" => "user",
               "id" => "42",
               "display" => "Ada",
               "detail" => %{"via" => "console"}
             }

      assert event.correlation_id == actor.correlation_id
      assert event.causation_id == actor.causation_id
    end

    test "an append with no actor leaves the actor columns empty", ctx do
      assert {:ok, [event]} = add(ctx, [1])

      assert {event.actor_kind, event.actor_subject_id, event.actor_principal} == {nil, nil, nil}
      assert {event.correlation_id, event.causation_id} == {nil, nil}
    end

    test "a causality option overrides the actor's", ctx do
      actor = Actor.new(:user, correlation_id: UUIDv7.generate())
      override = UUIDv7.generate()

      assert {:ok, [event]} = add(ctx, [1], actor, correlation_id: override)
      assert event.correlation_id == override
    end

    test "refuses an event that sets a column the ledger owns", ctx do
      for owned <- [:seq, :org_seq, :counter_id, :organization_id, :actor_kind, :correlation_id] do
        assert_raise ArgumentError, fn ->
          Ledger.append_now(
            Repo,
            ctx.spec,
            ctx.counter,
            nil,
            [Map.put(%{kind: "added", amount: 1}, owned, 1)],
            organization_id: ctx.org
          )
        end
      end
    end

    test "refuses to append without the organisation", ctx do
      assert_raise KeyError, fn ->
        Ledger.append_now(Repo, ctx.spec, ctx.counter, nil, [%{kind: "added", amount: 1}])
      end
    end

    test "writes the projection in the same transaction", ctx do
      assert {:ok, _events} = add(ctx, [2, 3])
      assert Repo.get!(Counter, ctx.counter).total == 5
    end

    test "a projection that fails takes its events down with it", ctx do
      assert {:ok, _events} = add(ctx, [2])

      assert {:error, :refused} =
               Ledger.append_now(Repo, ctx.spec, ctx.counter, nil, [%{kind: "refused"}],
                 organization_id: ctx.org
               )
    end
  end

  describe "the hint" do
    test "is sent once per subject, after the commit, with the cursor", ctx do
      :ok = Events.subscribe(ctx.org)

      {:ok, _} =
        AfterCommit.transact(fn ->
          {:ok, _} = add(ctx, [1, 2])
          {:ok, _} = add(ctx, [3])
          refute_received {:resource_changed, _}
          {:ok, :done}
        end)

      assert_received {:resource_changed, %Events{} = event}
      refute_received {:resource_changed, _}

      assert event.organization_id == ctx.org
      assert event.table == "test_counter_events"
      assert event.operation == "insert"
      assert event.id == ctx.counter
      assert event.metadata == %{cursor: 3}
    end

    test "broadcast: false sends nothing", ctx do
      :ok = Events.subscribe(ctx.org)
      assert {:ok, _events} = add(ctx, [1], nil, broadcast: false)
      refute_received {:resource_changed, _}
    end
  end

  describe "replay and rebuild" do
    test "replay folds the stream through the reducer", ctx do
      {:ok, _} = add(ctx, [2, 3])
      assert Ledger.replay(ctx.spec, ctx.counter) == 5
    end

    test "rebuild writes the projection back from the stream", ctx do
      {:ok, _} = add(ctx, [2, 3])
      Repo.update_all(Counter, set: [total: 99])

      assert {:ok, _} = Ledger.rebuild(ctx.spec, ctx.counter, organization_id: ctx.org)
      assert Repo.get!(Counter, ctx.counter).total == 5
    end
  end

  test "the registry finds the ledger by its key" do
    assert {:ok, {:test_counters, Event, %Ledger.Spec{}}} = Registry.fetch(:test_counters)
  end
end
