defmodule SixnetWeb.Api.RosterController do
  @moduledoc """
  The control API's calls for who and what is in a tenant's networks:
  networks, people, memberships, and machines, runtimes and computers.

  Every `PUT` creates or updates by the id in the path, so sending it again
  is safe. An id the tenant does not own answers 404, as an unknown one does.
  """

  use SixnetWeb, :controller

  alias Sixnet.Api

  def put_network(conn, %{"network_id" => id} = params) do
    case Api.put_network(conn.assigns.tenant, id, params) do
      {:ok, :created, network} -> conn |> put_status(201) |> json(network(network))
      {:ok, :updated, network} -> json(conn, network(network))
      {:error, reason} -> refuse(conn, reason)
    end
  end

  def show_network(conn, %{"network_id" => id}) do
    case Api.get_network(conn.assigns.tenant, id) do
      {:ok, network} -> json(conn, network(network))
      {:error, reason} -> refuse(conn, reason)
    end
  end

  def close_network(conn, %{"network_id" => id}) do
    answer(conn, Api.close_network(conn.assigns.tenant, id), &network/1)
  end

  def reopen_network(conn, %{"network_id" => id}) do
    answer(conn, Api.reopen_network(conn.assigns.tenant, id), &network/1)
  end

  def put_person(conn, %{"person_id" => id} = params) do
    answer(conn, Api.put_person(conn.assigns.tenant, id, params), &subject/1)
  end

  def remove_person(conn, %{"person_id" => id}) do
    answer(conn, Api.remove_person(conn.assigns.tenant, id), &subject/1)
  end

  def add_member(conn, %{"network_id" => network_id, "person_id" => person_id}) do
    answer(conn, Api.add_member(conn.assigns.tenant, network_id, person_id), &membership/1)
  end

  def end_member(conn, %{"network_id" => network_id, "person_id" => person_id}) do
    answer(conn, Api.end_member(conn.assigns.tenant, network_id, person_id), &membership/1)
  end

  def put_subject(conn, %{"network_id" => network_id, "subject_id" => id} = params) do
    answer(conn, Api.put_subject(conn.assigns.tenant, network_id, id, params), &subject/1)
  end

  def remove_subject(conn, %{"network_id" => network_id, "subject_id" => id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(conn, Api.remove_subject(tenant, actor, network_id, id), &subject/1)
  end

  defp answer(conn, {:ok, record}, view), do: json(conn, view.(record))
  defp answer(conn, {:error, reason}, _view), do: refuse(conn, reason)

  defp refuse(conn, :not_found), do: error(conn, 404, "not_found")
  defp refuse(conn, :invalid), do: error(conn, 422, "invalid")
  defp refuse(conn, :slug_fixed), do: error(conn, 409, "slug_fixed")
  defp refuse(conn, :organization_closed), do: error(conn, 409, "network_closed")
  defp refuse(conn, :computer_machine), do: error(conn, 409, "computer_machine")
  defp refuse(conn, :machine_access_changed), do: error(conn, 503, "retry")

  defp refuse(conn, %Ecto.Changeset{} = changeset) do
    fields =
      Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)

    status = if taken?(changeset), do: 409, else: 422
    conn |> put_status(status) |> json(%{error: "invalid", fields: fields})
  end

  defp refuse(conn, _other), do: error(conn, 503, "unavailable")

  defp taken?(changeset) do
    Enum.any?(changeset.errors, fn {_field, {_message, opts}} ->
      opts[:constraint] == :unique
    end)
  end

  defp error(conn, status, error), do: conn |> put_status(status) |> json(%{error: error})

  defp network(network) do
    %{
      id: network.id,
      name: network.name,
      slug: network.slug,
      prefix: network.overlay_prefix && to_string(network.overlay_prefix),
      closed_at: network.closed_at
    }
  end

  defp subject(subject) do
    %{
      id: subject.id,
      kind: subject.kind,
      label: subject.label,
      network_id: subject.organization_id,
      computer_id: subject.computer_id,
      runner: subject.runner,
      removed_at: subject.removed_at
    }
  end

  defp membership(membership) do
    %{
      network_id: membership.organization_id,
      person_id: membership.user_id,
      ended_at: membership.ended_at
    }
  end
end
