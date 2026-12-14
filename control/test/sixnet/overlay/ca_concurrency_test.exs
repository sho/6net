defmodule Sixnet.Overlay.CAConcurrencyTest do
  @moduledoc """
  `CA.ensure_root/0` mints on real connections, not sandboxed ones.

  Minting is a check-then-act across a read and an insert, which is exactly
  what `pg_advisory_xact_lock('overlay:ca')` exists to serialise. Two callers
  arriving at once — a render and a gateway asking for its first certificate —
  would otherwise both find no root and both write one, and an installation
  with two roots is one where half the nodes pin a certificate the gateway does
  not present.

  A sandboxed test cannot see that: every process shares one connection, so the
  writers serialise for free and a missing lock passes. This runs unsandboxed,
  the way `Sixnet.Overlay.PrefixConcurrencyTest` does, and deletes the root
  it committed so the sandboxed tests in `Sixnet.Overlay.CATest` still start
  from an empty table.

  The second test is the other half of the same design: the lock is for the
  mint, not for the read. Once a root exists — which is every call after the
  first, for ten years — an ensure must not queue behind whoever happens to be
  holding `overlay:ca`, and the only way to see that is to hold it.
  """

  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Repo

  @writers 5

  setup do
    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> Repo.delete_all(CAKey) end)
    end)

    :ok
  end

  test "concurrent ensures produce exactly one root, and all of them see it" do
    results =
      1..@writers
      |> Enum.map(fn _writer ->
        Task.async(fn -> Sandbox.unboxed_run(Repo, fn -> CA.ensure_root() end) end)
      end)
      |> Task.await_many(30_000)

    failures = Enum.reject(results, &match?({:ok, %CAKey{}}, &1))

    assert failures == [],
           "#{length(failures)} of #{@writers} ensures failed; " <>
             "first: #{inspect(List.first(failures))}"

    ids = for {:ok, root} <- results, uniq: true, do: root.id

    assert length(ids) == 1,
           "#{@writers} concurrent ensures produced #{length(ids)} roots — " <>
             "the advisory lock is not being taken"

    assert Sandbox.unboxed_run(Repo, fn -> Repo.aggregate(CAKey, :count) end) == 1
  end

  test "an ensure that finds a root takes no lock, so a held one cannot block it" do
    {:ok, root} = Sandbox.unboxed_run(Repo, fn -> CA.ensure_root() end)

    # Someone else — a render, a first gateway boot on another node — holding
    # `overlay:ca` for as long as this test says so.
    test = self()

    holder =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.transact(
            fn ->
              Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))", [
                "overlay:ca"
              ])

              send(test, :holding)

              receive do
                :release -> {:ok, :released}
              end
            end,
            timeout: 30_000
          )
        end)
      end)

    assert_receive :holding, 5_000

    # The read comes first, so this answers while the lock is held. Without it
    # this call would sit on `pg_advisory_xact_lock` until the holder commits
    # and this await would time out.
    reader = Task.async(fn -> Sandbox.unboxed_run(Repo, fn -> CA.ensure_root() end) end)

    assert {:ok, read} = Task.await(reader, 5_000)
    assert read.id == root.id

    send(holder.pid, :release)
    Task.await(holder, 5_000)
  end
end
