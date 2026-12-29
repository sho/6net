defmodule Sixnet.Api.ServiceKinds do
  @moduledoc """
  A tenant's own kinds of service, as the control API answers them. What a
  definition is and what may be done with one are
  `Sixnet.Overlay.ServiceKind` and `Sixnet.Overlay.ServiceKinds`.

  Each call answers for the calling tenant alone. Another tenant's kind of the
  same name is another kind, and is never found here. The nine kinds the
  control plane defines are not listed: they are every tenant's, and their
  names are reserved.

  A definition is answered as `name`, `reach`, `carry`, `port` (or null),
  `state` (`defined` or `retired`), `defined_at` and `retired_at` (or null).
  """

  alias Sixnet.Overlay.ServiceKind
  alias Sixnet.Overlay.ServiceKinds
  alias Sixnet.Tenants.Tenant

  @type error :: {:error, ServiceKinds.refusal() | :not_found}

  @doc "The tenant's definitions, retired ones included, oldest first."
  @spec list(Tenant.t()) :: {:ok, [map()]}
  def list(%Tenant{} = tenant), do: {:ok, tenant |> ServiceKinds.list() |> Enum.map(&view/1)}

  @spec get(Tenant.t(), term()) :: {:ok, map()} | error()
  def get(%Tenant{} = tenant, name),
    do: with({:ok, kind} <- ServiceKinds.fetch(tenant, name), do: {:ok, view(kind)})

  @doc "Defines a kind, or answers the one there is when it is the same."
  @spec put(Tenant.t(), term(), term()) :: {:ok, map()} | error()
  def put(%Tenant{} = tenant, name, attrs),
    do: with({:ok, kind} <- ServiceKinds.define(tenant, name, attrs), do: {:ok, view(kind)})

  @doc "Retires a kind, for good, or answers the retired one there is."
  @spec retire(Tenant.t(), term()) :: {:ok, map()} | error()
  def retire(%Tenant{} = tenant, name),
    do: with({:ok, kind} <- ServiceKinds.retire(tenant, name), do: {:ok, view(kind)})

  defp view(%ServiceKind{} = kind) do
    %{
      name: kind.name,
      reach: kind.reach,
      carry: kind.carry,
      port: kind.port,
      state: if(kind.retired_at, do: "retired", else: "defined"),
      defined_at: kind.inserted_at,
      retired_at: kind.retired_at
    }
  end
end
