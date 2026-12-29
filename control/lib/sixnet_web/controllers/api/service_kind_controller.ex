defmodule SixnetWeb.Api.ServiceKindController do
  @moduledoc """
  The control API's calls for a tenant's own kinds of service
  (`Sixnet.Api.ServiceKinds`). Routed only where a deployment has turned them
  on (`SixnetWeb.Plugs.ServiceKindsEnabled`).
  """

  use SixnetWeb.Api.Reply

  alias Sixnet.Api.ServiceKinds

  def index(conn, _params), do: answer(ServiceKinds.list(conn.assigns.tenant), &%{kinds: &1})

  def show(conn, %{"name" => name}), do: answer(ServiceKinds.get(conn.assigns.tenant, name), & &1)

  # Read from the body alone, as the definition it is.
  def put(conn, %{"name" => name}),
    do: answer(ServiceKinds.put(conn.assigns.tenant, name, conn.body_params), & &1)

  def retire(conn, %{"name" => name}),
    do: answer(ServiceKinds.retire(conn.assigns.tenant, name), & &1)
end
