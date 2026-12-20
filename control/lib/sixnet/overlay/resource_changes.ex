defmodule Sixnet.Overlay.ResourceChanges do
  @moduledoc """
  Overlay-owned invalidation hints, sent after commit and collapsed per table
  and organization. Consumers decide which lists to read again. Refusals keep
  their released table name; repeated attempts that only update counts do not
  call this module.

  `announce/3` also keeps the change in the tenant's events feed
  (`Sixnet.Events.Feed`), so call it in the transaction that made the change.
  `refusals_changed/1` does not: what it announces is a list that follows from
  a change already in the feed.
  """

  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.AfterCommit
  alias Sixnet.Events
  alias Sixnet.Events.Feed

  @hosts_tables ~w(nodes node_grants node_services reach_grants node_presence)

  # What the feed calls each table: the part of the control API to read again.
  @resources %{
    "nodes" => "nodes",
    "node_grants" => "nodes",
    "node_services" => "services",
    "reach_grants" => "reach",
    "org_egress" => "exit",
    "network_policies" => "policy",
    "org_links" => "links",
    "reach_refusals" => "refusals",
    "overlay_traffic" => "traffic"
  }

  @doc "Overlay tables whose changes invalidate a consumer's machine list."
  @spec hosts_tables() :: [String.t()]
  def hosts_tables, do: @hosts_tables

  @doc """
  Records a change to a table, and announces the table after commit, once per
  organization and transaction. `id` is what the control API finds the changed
  record by: the node for a grant, and `nil` where the change is not to one
  record.
  """
  @spec announce(Ecto.UUID.t(), String.t(), Ecto.UUID.t() | nil) :: :ok
  def announce(organization_id, table, id)
      when is_binary(organization_id) and is_map_key(@resources, table) do
    :ok = Feed.record(organization_id, Map.fetch!(@resources, table), id)
    hint(organization_id, table)
  end

  defp hint(organization_id, table) do
    AfterCommit.run(
      fn -> Events.changed(organization_id, table, :update) end,
      key: {table, organization_id}
    )
  end

  @doc """
  Announces a node change to every organization holding an active grant, or to
  those of one tenant for a change that is only that tenant's.
  """
  @spec node_changed(Ecto.UUID.t(), :every_tenant | NodeClaims.tenant_id()) :: :ok
  def node_changed(node_id, told \\ :every_tenant) do
    node_id
    |> Grants.active_organization_ids()
    |> Enum.filter(&(told == :every_tenant or NodeClaims.tenant_of(&1) == told))
    |> Enum.each(&announce(&1, "nodes", node_id))
  end

  @doc """
  Announces that a service, address or path changed which refusals are listed.
  A refusal recorded, muted or swept is `announce/3`'s.
  """
  @spec refusals_changed(Ecto.UUID.t()) :: :ok
  def refusals_changed(organization_id), do: hint(organization_id, "reach_refusals")
end
