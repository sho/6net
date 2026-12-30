defmodule SixnetWeb.Api.PolicyController do
  @moduledoc """
  The control API's calls for who reaches what in a tenant's networks:
  services, reach, refusals and the exit.
  """

  # A lease request is a grant of one connection, and not a reading of it.
  use SixnetWeb.Api.Reply,
    recorded: [:put_policy],
    unkeyed: [:validate_policy],
    manage: [:lease_request]

  alias Sixnet.Api.Policy
  alias SixnetWeb.Api.Reply

  ## Services

  def list_services(conn, %{"network_id" => network_id} = params) do
    answer(Policy.list_services(conn.assigns.tenant, network_id, params), &%{services: &1})
  end

  def show_service(conn, %{"network_id" => network_id, "service_id" => id}) do
    answer(Policy.get_service(conn.assigns.tenant, network_id, id), & &1)
  end

  def put_service(conn, %{"network_id" => network_id, "node_id" => node_id, "port" => port}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.put_service(tenant, actor, network_id, node_id, port, conn.body_params), & &1)
  end

  def approve_service(conn, %{"network_id" => network_id, "service_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.approve_service(tenant, actor, network_id, id, params), & &1)
  end

  def remove_service(conn, %{"network_id" => network_id, "service_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.remove_service(tenant, actor, network_id, id, params), & &1)
  end

  def lease_request(conn, %{"network_id" => network_id, "service_id" => id}) do
    answer(Policy.lease_request(conn.assigns.tenant, network_id, id), & &1)
  end

  ## The Sites computer

  def place_site_runtime(conn, %{"network_id" => network_id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.place_site_runtime(tenant, actor, network_id), & &1)
  end

  def show_site_runtime(conn, %{"network_id" => network_id}) do
    answer(Policy.site_runtime(conn.assigns.tenant, network_id), & &1)
  end

  ## Reach

  def list_reach(conn, %{"network_id" => network_id} = params) do
    answer(Policy.list_reach(conn.assigns.tenant, network_id, params), &%{reach: views(&1)})
  end

  def show_reach(conn, %{"network_id" => network_id, "reach_id" => id}) do
    answer(Policy.get_reach(conn.assigns.tenant, network_id, id), &path/1)
  end

  def grant_reach(conn, %{"network_id" => network_id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns

    case Policy.grant_reach(tenant, actor, network_id, params) do
      {:ok, {:opened, path}} -> {201, path(path)}
      {:ok, {:exists, path}} -> {200, path(path)}
      {:error, reason} -> refuse(reason)
    end
  end

  def revoke_reach(conn, %{"network_id" => network_id, "reach_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.revoke_reach(tenant, actor, network_id, id, params), &path/1)
  end

  def expire_reach(conn, %{"network_id" => network_id, "reach_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.expire_reach(tenant, actor, network_id, id, params), &path/1)
  end

  ## Refusals

  def list_refusals(conn, %{"network_id" => network_id}) do
    %{tenant: tenant, actor: actor} = conn.assigns

    answer(Policy.list_refusals(tenant, actor, network_id), fn refusals ->
      %{refusals: Enum.map(refusals, &Map.drop(&1, [:key, :organization_slug]))}
    end)
  end

  def show_refusal(conn, %{"network_id" => network_id, "refusal_id" => id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.get_refusal(tenant, actor, network_id, id), &refusal/1)
  end

  def allow_refusal(conn, %{"network_id" => network_id, "refusal_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.allow_refusal(tenant, actor, network_id, id, params), & &1)
  end

  def mute_refusal(conn, %{"network_id" => network_id, "refusal_id" => id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.mute_refusal(tenant, actor, network_id, id), & &1)
  end

  def unmute_refusal(conn, %{"network_id" => network_id, "refusal_id" => id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.unmute_refusal(tenant, actor, network_id, id), & &1)
  end

  ## The exit

  def list_exits(conn, %{"network_id" => network_id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.exits(tenant, actor, network_id), & &1)
  end

  # Clearing the exit has its own call, so a body that names none is a mistake.
  def select_exit(conn, %{"network_id" => network_id, "service_id" => id}) when is_binary(id) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.select_exit(tenant, actor, network_id, id), & &1)
  end

  def select_exit(_conn, _params), do: refuse(:invalid)

  def clear_exit(conn, %{"network_id" => network_id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.select_exit(tenant, actor, network_id, nil), & &1)
  end

  def allow_hosts(conn, %{"network_id" => network_id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.allow_hosts(tenant, actor, network_id, params["hosts"]), & &1)
  end

  ## Access Policy (HuJSON ACLs)

  def show_policy(conn, %{"network_id" => network_id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.get_policy(tenant, actor, network_id), & &1)
  end

  def put_policy(conn, %{"network_id" => network_id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns

    # What `answer/2` makes of a save, kept with the policy it writes.
    opts = [record: &Reply.record(conn, {200, &1})] ++ expected_etag(conn)
    answer(Policy.put_policy(tenant, actor, network_id, params["policy"], opts), & &1)
  end

  def delete_policy(conn, %{"network_id" => network_id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.delete_policy(tenant, actor, network_id, expected_etag(conn)), & &1)
  end

  def validate_policy(conn, %{"network_id" => network_id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.validate_policy(tenant, actor, network_id, params["policy"]), & &1)
  end

  ## Org-scoped Node Tags

  def set_node_tags(conn, %{"network_id" => network_id, "node_id" => node_id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.set_node_tags(tenant, actor, network_id, node_id, params["tags"]), & &1)
  end

  ## Bilateral Cross-Organization Links

  def list_links(conn, %{"network_id" => network_id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.list_links(tenant, actor, network_id), & &1)
  end

  def offer_link(conn, %{"network_id" => network_id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    created(Policy.offer_link(tenant, actor, network_id, params["consumer_slug"]), & &1)
  end

  def accept_link(conn, %{"network_id" => network_id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.accept_link(tenant, actor, network_id, params["token"]), & &1)
  end

  def revoke_link(conn, %{"network_id" => network_id, "link_id" => link_id}) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Policy.revoke_link(tenant, actor, network_id, link_id), & &1)
  end

  defp expected_etag(conn) do
    case Plug.Conn.get_req_header(conn, "if-match") do
      [raw] ->
        cleaned =
          raw
          |> String.trim()
          |> String.trim_leading("W/")
          |> String.trim("\"")

        if cleaned == "" or cleaned == "*", do: [], else: [expected_etag: cleaned]

      _other ->
        []
    end
  end

  # The same fields as in the list, and what the person decides with.
  defp refusal(page) do
    page.edge
    |> Map.drop([:key, :organization_slug])
    |> Map.merge(%{
      same_owner: page.same_owner?,
      owner: page.owner && %{id: page.owner.id, name: page.owner.label},
      service: page.service && %{kind: page.service.kind, state: page.service.status},
      withdrawn: page.withdrawn && %{kind: page.withdrawn.kind},
      kinds: page.kinds,
      proposed_kind: page.proposed_kind,
      open: page.open && %{until: page.open.until}
    })
  end

  defp views(paths), do: Enum.map(paths, &path/1)

  defp path(path) do
    path
    |> Map.take([:basis, :basis_ref, :granted_at, :expires_at, :status, :grantee, :service])
    |> Map.put(:id, path.reach_grant_id)
  end
end
