defmodule Sixnet.Overlay.DerpConvergence do
  @moduledoc """
  Getting a change to the relay map out to every node, and seeing that it got
  there.

  The relay map is configuration (`Sixnet.Overlay.DerpRegions`), so no ledger
  records a change to it and `Sixnet.Overlay.ReconcileWorker` never finds a
  node stale because of one. A node's World takes the new map at its next
  render, whenever something else causes one. `rerender/0` causes one for
  every active node, and `report/0` says how far it has got.

  Only the World carries the map. A node's config document names no relay.

  ## A node that cannot converge

  A render writes a World only for a node with a place in a network that has a
  gateway. One whose last render found no gateway, or no place, wrote nothing,
  and its stored World, if it has one from before, keeps the map it had. No
  number of renders changes that, and nothing is lost by it: the head is given
  no new World for the node and the node is not being served one. Rendering
  the map alone for such a node would mean writing a World with nothing else
  true in it, so this does not. The report says why each node is behind
  instead, so an operator can tell a node that will catch up from one that is
  waiting on something else.

  Both are for an operator, through `Sixnet.Release`.
  """

  import Ecto.Query

  alias Sixnet.Overlay.DerpMap
  alias Sixnet.Overlay.DerpRegions
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Repo

  @typedoc """
  Why a node's World does not carry the configured map:

  - `:queued`: a render is waiting or running. It will catch up;
  - `:retrying`: its render failed and will be tried again;
  - `:failed`: its render failed for the last time. Something is wrong with
    the node's facts, and the job's errors say what;
  - `:awaiting_gateway`: its last render found a network of its with no
    gateway, and wrote nothing. It converges once the gateway is placed;
  - `:ungranted`: its last render found it no place in any network, and wrote
    nothing. It converges if it is given one;
  - `:not_queued`: none of those. Run `rerender/0`.
  """
  @type reason :: :queued | :retrying | :failed | :awaiting_gateway | :ungranted | :not_queued

  @type report :: %{
          current: [pos_integer()],
          active: non_neg_integer(),
          regions: %{pos_integer() => non_neg_integer()},
          behind: [{Ecto.UUID.t(), reason()}],
          without_world: [Ecto.UUID.t()]
        }

  @doc """
  Queues a render of every active node, through `RenderWorker.enqueue/1`: one
  insert per node, so a node with a render already queued gets no second one.

  Answers how many nodes there are and how many of them had one queued
  already. A render that finds the World as it would write it writes nothing.
  """
  @spec rerender() :: {:ok, %{nodes: non_neg_integer(), already_queued: non_neg_integer()}}
  def rerender do
    {:ok, jobs} =
      from(node in Node, where: node.status == :active, order_by: node.id, select: node.id)
      |> Repo.all()
      |> RenderWorker.enqueue()

    {:ok, %{nodes: length(jobs), already_queued: Enum.count(jobs, & &1.conflict?)}}
  end

  @doc """
  Where the active nodes' newest stored Worlds stand against the map as it is
  configured now:

  - `current`: the regions the configured map names;
  - `active`: how many active nodes there are;
  - `regions`: for each region any of those Worlds names, how many do;
  - `behind`: the nodes whose World carries a map other than the configured
    one, in its regions or in its scores, each with why (`t:reason/0`);
  - `without_world`: the nodes nothing has rendered a World for. A node with
    no place in a network, or in one with no gateway yet, has none and is owed
    none.
  """
  @spec report() :: report()
  def report do
    current = DerpMap.build(DerpRegions.advertised())
    stored = stored()

    worlds = for {node_id, {:world, derp_map}} <- stored, do: {node_id, derp_map}

    %{
      current: region_ids(current),
      active: length(stored),
      regions:
        worlds
        |> Enum.flat_map(fn {_node_id, derp_map} -> region_ids(derp_map) end)
        |> Enum.frequencies(),
      behind: why(for({node_id, derp_map} <- worlds, derp_map != current, do: node_id)),
      without_world: for({node_id, :none} <- stored, do: node_id)
    }
  end

  # A render in hand says more than the last one's outcome, which it is about
  # to replace.
  defp why(node_ids) do
    jobs = jobs(node_ids)
    marks = marks(node_ids)

    for node_id <- node_ids do
      states = Map.get(jobs, node_id, [])

      reason =
        cond do
          Enum.any?(states, &(&1 in ~w(available scheduled executing))) -> :queued
          "retryable" in states -> :retrying
          marks[node_id] in [:awaiting_gateway, :ungranted] -> marks[node_id]
          List.first(states) == "discarded" -> :failed
          true -> :not_queued
        end

      {node_id, reason}
    end
  end

  # Each node's render jobs' states, newest first.
  defp jobs(node_ids) do
    from(job in Oban.Job,
      where: job.worker == ^inspect(RenderWorker),
      where: fragment("?->>'node_id'", job.args) in ^node_ids,
      order_by: [desc: job.id],
      select: {fragment("?->>'node_id'", job.args), job.state}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp marks(node_ids) do
    from(mark in RenderMark,
      where: mark.node_id in ^node_ids,
      select: {mark.node_id, mark.outcome}
    )
    |> Repo.all()
    |> Map.new()
  end

  # Each active node and the map in its newest World, or `:none` where it has
  # no World.
  defp stored do
    newest =
      from(world in WorldRevision,
        distinct: world.node_id,
        order_by: [asc: world.node_id, desc: world.revision],
        select: %{node_id: world.node_id, derp_map: fragment("?->'derp_map'", world.rendered)}
      )

    Repo.all(
      from(node in Node,
        left_join: world in subquery(newest),
        on: world.node_id == node.id,
        where: node.status == :active,
        order_by: node.id,
        select: {node.id, world.node_id, world.derp_map}
      )
    )
    |> Enum.map(fn
      {node_id, nil, _none} -> {node_id, :none}
      {node_id, _world, derp_map} -> {node_id, {:world, derp_map}}
    end)
  end

  defp region_ids(%{"Regions" => %{} = regions}),
    do: regions |> Map.keys() |> Enum.map(&String.to_integer/1) |> Enum.sort()

  defp region_ids(_none), do: []
end
