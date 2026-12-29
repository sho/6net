defmodule Sixnet.Overlay.ServiceKindsConcurrencyTest do
  @moduledoc """
  Two definitions for one tenant at once, on connections of their own.

  The count of a tenant's kinds and the insert of one more are one decision
  (`Sixnet.Overlay.ServiceKinds.define/3`), and each definition takes the
  tenant's lock for it. A lock is only seen to hold between two connections,
  so this test takes three: one that holds the lock, one that defines for the
  same tenant, and one that asks the database who is waiting.

  It is `async: false` for that. The tests that run beside one another each
  hold a connection of the pool, and a test that needs several more waits for
  them in a queue it can be dropped from. A module that is not async runs
  when those are over, with the pool to itself.

  Every connection here is a sandboxed one, so nothing is committed and there
  is nothing to remove afterwards.
  """

  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.ServiceKind
  alias Sixnet.Overlay.ServiceKinds
  alias Sixnet.Repo
  alias Sixnet.Tenants.Tenant

  @timeout_ms 15_000

  # A definition waiting for the lock. `pg_locks` is cluster-wide, so the
  # question is put about this connection's own database: another run on the
  # same server has its own. Nothing else in this run holds an advisory lock
  # while a module that is not async runs, so the one that waits is ours.
  @waiting """
  SELECT count(*) FROM pg_locks
  WHERE locktype = 'advisory'
    AND NOT granted
    AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
  """

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  test "a definition waits for the tenant's lock, so two at once cannot both be the last" do
    [tenant, other] = for _ <- 1..2, do: %Tenant{id: Ecto.UUID.generate()}
    test = self()

    holder =
      spawn_link(fn ->
        :ok = Sandbox.checkout(Repo)

        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))", [
          "service_kinds:" <> tenant.id
        ])

        send(test, :held)

        receive do
          :let_go -> Sandbox.checkin(Repo)
        end
      end)

    assert_receive :held, @timeout_ms

    define = fn tenant ->
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo)
        ServiceKinds.define(tenant, "printer", %{"reach" => "open"})
      end)
    end

    # Another tenant's lock is another lock.
    assert {:ok, %ServiceKind{name: "printer"}} = Task.await(define.(other), @timeout_ms)

    waiting = define.(tenant)
    assert :waiting = waiting_or_done(waiting)

    send(holder, :let_go)
    assert {:ok, %ServiceKind{name: "printer"}} = Task.await(waiting, @timeout_ms)
  end

  # Which comes first: the definition is seen waiting for a lock, or it ends.
  # One that took no lock ends, and the test says with what.
  defp waiting_or_done(task, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @timeout_ms

    cond do
      result = Task.yield(task, 20) ->
        {:done, result}

      Repo.query!(@waiting).rows == [[1]] ->
        :waiting

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the definition neither ended nor waited for a lock")

      true ->
        waiting_or_done(task, deadline)
    end
  end
end
