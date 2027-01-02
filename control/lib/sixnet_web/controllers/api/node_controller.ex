defmodule SixnetWeb.Api.NodeController do
  @moduledoc """
  The control API's calls for a node by its own id, address or credential, and
  for what every node of the tenant's is told, with no network named. Each
  answers for the calling tenant alone (`Sixnet.Api.Nodes`).
  """

  # A credential is checked afresh every time it is presented, and leaves no
  # trace of itself beside a key.
  use SixnetWeb.Api.Reply,
    claimed: [:release, :cancel_enrollment],
    unkeyed: [:verify_credential, :verify_released]

  alias Sixnet.Api.Nodes

  @doc """
  What control tells the tenant's nodes today (`Sixnet.Api.Nodes.settings/1`).

  The set of keys may grow, and `login_origin_from` and `login_origin_error` may
  have values in a later release that they have not in this one. A reader takes
  a value it does not know as "not known", and not as an error.
  """
  def settings(conn, _params), do: answer(Nodes.settings(conn.assigns.tenant), & &1)

  def show(conn, %{"node_id" => id}), do: answer(Nodes.get(conn.assigns.tenant, id), & &1)

  def set_claim_expiry(conn, %{"node_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Nodes.set_claim_expiry(tenant, actor, id, params), & &1)
  end

  def release(conn, %{"node_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Nodes.release(tenant, actor, id, params), &Map.take(&1, [:id, :name, :status]))
  end

  def verify_credential(conn, %{"node_id" => id}),
    do: answer(Nodes.verify_credential(conn.assigns.tenant, id, credential(conn)), & &1)

  def verify_released(conn, %{"node_id" => id}),
    do: answer(Nodes.verify_released(conn.assigns.tenant, id, credential(conn)), & &1)

  def resolve(conn, params),
    do: answer(Nodes.resolve(conn.assigns.tenant, params["address"]), & &1)

  def show_enrollment(conn, %{"enrollment_id" => id}),
    do: answer(Nodes.enrollment(conn.assigns.tenant, id), & &1)

  def cancel_enrollment(conn, %{"enrollment_id" => id} = params) do
    %{tenant: tenant, actor: actor} = conn.assigns
    answer(Nodes.cancel_enrollment(tenant, actor, id, params), & &1)
  end

  # Read from the body alone: a query string is kept by whatever logs URLs. A
  # body of a type that is not parsed has none, and its params are not fetched.
  defp credential(%Plug.Conn{body_params: %{"credential" => credential}}), do: credential
  defp credential(%Plug.Conn{}), do: nil
end
