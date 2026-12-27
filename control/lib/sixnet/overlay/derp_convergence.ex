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

  Both are for an operator, through `Sixnet.Release`.
  """

  import Ecto.Query

  alias Sixnet.Overlay.DerpMap
  alias Sixnet.Overlay.DerpRegions
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Repo

  @type report :: %{
          current: [pos_integer()],
          active: non_neg_integer(),
          regions: %{pos_integer() => non_neg_integer()},
          behind: [Ecto.UUID.t()],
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
    one, in its regions or in its scores;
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
      behind: for({node_id, derp_map} <- worlds, derp_map != current, do: node_id),
      without_world: for({node_id, :none} <- stored, do: node_id)
    }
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
