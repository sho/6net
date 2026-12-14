defmodule Sixnet.Overlay.PrefixConcurrencyTest do
  @moduledoc """
  `Prefix.ensure/1` allocates on real connections, not sandboxed ones.

  The allocator reads `max(index)` over `overlay_prefixes` and then writes one
  past it — a check-then-act across rows, which is exactly what
  `pg_advisory_xact_lock('overlay:prefix')` exists to serialise. Two
  organizations created at the same moment would otherwise read the same high
  water mark and be handed the same `/64`, and an address that names two
  organizations is the one thing the overlay's audit story cannot survive.

  A sandboxed test cannot see that: every process shares one connection, so the
  writers serialise for free and a missing lock passes. This runs unsandboxed,
  the way `Sixnet.Transcripts.AddMessageConcurrencyTest` does, and deletes
  the organizations it committed. Their slots outlive them, as a spent slot
  does, and so do any Oban jobs these writes queue: `Sixnet.Unboxed` takes
  both back out on exit. Another run's slots may still be in the table, which
  is why the assertions below are relative to the lowest index this run was
  handed rather than to 1, and why `Sixnet.Overlay.PrefixTest` clears the
  table inside its sandbox transaction.
  """

  use ExUnit.Case, async: false

  import Sixnet.AccountsFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Repo

  @writers 5

  setup do
    discard_commits_on_exit()

    organizations =
      Sandbox.unboxed_run(Repo, fn ->
        Enum.map(1..@writers, fn _writer -> organization_fixture() end)
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Enum.each(organizations, fn organization ->
          Repo.delete!(Repo.get!(Network, organization.id))
        end)
      end)
    end)

    %{organizations: organizations}
  end

  test "concurrent allocations hand out distinct, gapless indices", %{organizations: orgs} do
    results =
      orgs
      |> Enum.map(fn organization ->
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn -> Prefix.ensure(organization) end)
        end)
      end)
      |> Task.await_many(30_000)

    failures = Enum.reject(results, &match?({:ok, %Postgrex.INET{}}, &1))

    assert failures == [],
           "#{length(failures)} of #{@writers} allocations failed; " <>
             "first: #{inspect(List.first(failures))}"

    indices =
      for {:ok, prefix} <- results do
        {:ok, index} = Prefix.index_of(prefix)
        index
      end

    lowest = Enum.min(indices)

    assert Enum.sort(indices) == Enum.to_list(lowest..(lowest + @writers - 1)),
           "#{@writers} concurrent allocations produced #{inspect(Enum.sort(indices))} — " <>
             "duplicated or skipped a slot"

    stored =
      Sandbox.unboxed_run(Repo, fn ->
        for organization <- orgs do
          Repo.get!(Network, organization.id).overlay_prefix
        end
      end)

    assert Enum.sort(stored) == Enum.sort(for({:ok, prefix} <- results, do: prefix))
  end
end
