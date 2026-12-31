defmodule SixnetWeb.Api.RosterController do
  @moduledoc """
  The control API's calls for who and what is in a tenant's networks:
  networks, people, memberships, and machines, runtimes and computers.

  Every `PUT` creates or updates by the id in the path, so sending it again
  is safe. An id the tenant does not own answers 404, as an unknown one does.
  """

  use SixnetWeb.Api.Reply,
    claimed: [
      :enroll_machine,
      :enroll_person,
      :enroll_computer,
      :revoke_node,
      :revoke_computer_nodes
    ]

  alias Sixnet.Api
  alias Sixnet.Api.Nodes

  def put_network(conn, %{"network_id" => id} = params) do
    case Api.put_network(conn.assigns.tenant, id, params) do
      {:ok, :created, network} -> {201, network(network)}
      {:ok, :updated, network} -> {200, network(network)}
      {:error, reason} -> refuse(reason)
    end
  end

  def show_network(conn, %{"network_id" => id}) do
    answer(Api.get_network(conn.assigns.tenant, id), &network/1)
  end

  def close_network(conn, %{"network_id" => id}) do
    answer(Api.close_network(conn.assigns.tenant, id), &network/1)
  end

  def reopen_network(conn, %{"network_id" => id}) do
    answer(Api.reopen_network(conn.assigns.tenant, id), &network/1)
  end

  def ask_for_approval(conn, %{"network_id" => id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Api.put_device_approval(tenant, actor, id, true), &network/1)
  end

  def stop_asking_for_approval(conn, %{"network_id" => id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Api.put_device_approval(tenant, actor, id, false), &network/1)
  end

  def put_person(conn, %{"person_id" => id} = params) do
    answer(Api.put_person(conn.assigns.tenant, id, params), &subject/1)
  end

  def remove_person(conn, %{"person_id" => id}) do
    answer(Api.remove_person(conn.assigns.tenant, id), &subject/1)
  end

  def add_member(conn, %{"network_id" => network_id, "person_id" => person_id}) do
    answer(Api.add_member(conn.assigns.tenant, network_id, person_id), &membership/1)
  end

  def end_member(conn, %{"network_id" => network_id, "person_id" => person_id}) do
    answer(Api.end_member(conn.assigns.tenant, network_id, person_id), &membership/1)
  end

  def put_subject(conn, %{"network_id" => network_id, "subject_id" => id} = params) do
    answer(Api.put_subject(conn.assigns.tenant, network_id, id, params), &subject/1)
  end

  def remove_subject(conn, %{"network_id" => network_id, "subject_id" => id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Api.remove_subject(tenant, actor, network_id, id), &subject/1)
  end

  def enroll_machine(conn, %{"network_id" => network_id, "subject_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    created(Api.enroll_machine(tenant, actor, network_id, id, params), &enrolment/1)
  end

  def enroll_person(conn, %{"network_id" => network_id, "person_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    created(Api.enroll_person(tenant, actor, network_id, id, params), &enrolment/1)
  end

  def enroll_computer(conn, %{"network_id" => network_id, "computer_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns

    case Api.enroll_computer(tenant, actor, network_id, id, params) do
      {:ok, {:kept, node_id}} ->
        {200, %{status: "kept", node_id: node_id}}

      {:ok, {:minted, material}} ->
        {201, %{status: "minted", enrollment_id: material.enrollment_id, enrollment: material}}

      {:error, reason} ->
        refuse(reason)
    end
  end

  def revoke_computer_nodes(conn, %{"network_id" => network_id, "computer_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns

    answer(
      Api.revoke_computer_nodes(tenant, actor, network_id, id, params),
      &%{computer_id: id, revoked: &1}
    )
  end

  def presence(conn, %{"network_id" => network_id, "subject_id" => id} = params) do
    answer(Api.presence(conn.assigns.tenant, network_id, id, params), & &1)
  end

  def list_nodes(conn, %{"network_id" => network_id}) do
    answer(Nodes.list(conn.assigns.tenant, network_id), &%{nodes: &1})
  end

  def list_waiting(conn, %{"network_id" => network_id}) do
    answer(Nodes.waiting(conn.assigns.tenant, network_id), &%{waiting: &1})
  end

  def list_removed(conn, %{"network_id" => network_id}) do
    answer(Nodes.removed(conn.assigns.tenant, network_id), &%{removed: &1})
  end

  def revoke_node(conn, %{"network_id" => network_id, "node_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Api.revoke_node(tenant, actor, network_id, id, params), &node_view/1)
  end

  def put_place(conn, %{"network_id" => network_id, "node_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Nodes.put_place(tenant, actor, network_id, id, params), & &1)
  end

  def end_place(conn, %{"network_id" => network_id, "node_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Nodes.end_place(tenant, actor, network_id, id, params), & &1)
  end

  def put_absence(conn, %{"network_id" => network_id, "node_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Nodes.put_absence(tenant, actor, network_id, id, params), & &1)
  end

  def end_absence(conn, %{"network_id" => network_id, "node_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Nodes.end_absence(tenant, actor, network_id, id, params), & &1)
  end

  def list_absences(conn, %{"person_id" => id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Nodes.absences(tenant, actor, id), &%{absences: &1})
  end

  defp network(network) do
    %{
      id: network.id,
      name: network.name,
      slug: network.slug,
      prefix: network.overlay_prefix && to_string(network.overlay_prefix),
      closed_at: network.closed_at,
      device_approval: network.device_approval,
      gateway: Api.gateway(network)
    }
  end

  # `replaced` is a list in every answer. `replaces` is a machine's alone.
  defp enrolment(%{enrollment: _material} = done),
    do: Map.merge(%{replaced: []}, Map.take(done, [:enrollment, :replaced, :replaces]))

  defp node_view(node) do
    %{id: node.id, name: node.name, status: node.status}
  end

  defp subject(subject) do
    base = %{
      id: subject.id,
      kind: subject.kind,
      label: subject.label,
      network_id: subject.organization_id,
      computer_id: subject.computer_id,
      runner: subject.runner,
      purpose: subject.purpose,
      removed_at: subject.removed_at
    }

    if subject.handle, do: Map.put(base, :handle, subject.handle), else: base
  end

  defp membership(membership) do
    %{
      network_id: membership.organization_id,
      person_id: membership.user_id,
      ended_at: membership.ended_at
    }
  end
end
