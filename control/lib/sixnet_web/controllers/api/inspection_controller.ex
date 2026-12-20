defmodule SixnetWeb.Api.InspectionController do
  @moduledoc "The control API's calls that say how a tenant's networks are doing."

  use SixnetWeb.Api.Reply

  alias Sixnet.Api.Inspection
  alias Sixnet.Api.Nodes

  def show_node(conn, %{"network_id" => network_id, "node_id" => id}) do
    answer(Nodes.in_network(conn.assigns.tenant, network_id, id), & &1)
  end

  def world(conn, %{"network_id" => network_id, "node_id" => id} = params) do
    answer(Inspection.world(conn.assigns.tenant, network_id, id, params["revision"]), & &1)
  end

  def map(conn, %{"network_id" => network_id}) do
    answer(Inspection.map(conn.assigns.tenant, network_id), & &1)
  end

  def health(conn, %{"network_id" => network_id}) do
    answer(Inspection.health(conn.assigns.tenant, network_id), & &1)
  end

  def traffic(conn, %{"network_id" => network_id} = params) do
    answer(Inspection.traffic(conn.assigns.tenant, network_id, params), & &1)
  end

  def timeline(conn, %{"network_id" => network_id} = params) do
    answer(Inspection.timeline(conn.assigns.tenant, network_id, params), &%{events: &1})
  end

  def check(conn, %{"network_id" => network_id} = params) do
    answer(Inspection.check(conn.assigns.tenant, network_id, params), & &1)
  end
end
