defmodule Sixnet.Overlay.ResourceChanges do
  @moduledoc """
  Overlay-owned invalidation hints, sent after commit and collapsed per table
  and organization. Consumers decide which lists to read again. Refusals keep
  their released table name; repeated attempts that only update counts do not
  call this module.
  """

  alias Sixnet.Overlay.Grants
  alias Sixnet.AfterCommit
  alias Sixnet.Events

  @hosts_tables ~w(nodes node_grants node_services reach_grants node_presence)
  @tables @hosts_tables ++ ["reach_refusals"]

  @doc "Overlay tables whose changes invalidate a consumer's machine list."
  @spec hosts_tables() :: [String.t()]
  def hosts_tables, do: @hosts_tables

  @doc "Announces a table after commit, once per organization and transaction."
  @spec announce(Ecto.UUID.t(), String.t()) :: :ok
  def announce(organization_id, table) when is_binary(organization_id) and table in @tables do
    AfterCommit.run(
      fn -> Events.changed(organization_id, table, :update) end,
      key: {table, organization_id}
    )
  end

  @doc "Announces a node change to every organization holding an active grant."
  @spec node_changed(Ecto.UUID.t()) :: :ok
  def node_changed(node_id) do
    node_id |> Grants.active_organization_ids() |> Enum.each(&announce(&1, "nodes"))
  end

  @doc "Announces a visible refusal-list change using its released table name."
  @spec refusals_changed(Ecto.UUID.t()) :: :ok
  def refusals_changed(organization_id), do: announce(organization_id, "reach_refusals")
end
