defmodule Sixnet.Access do
  @moduledoc """
  The one check the network makes on who is asking.

  Who a person is and what their role allows is the client's to decide,
  before it calls. The client says the outcome on the actor it passes: the
  network it is acting in and whether it may `:read` or `:manage` there.
  This module holds the actor to that: a record in another network is
  `:tenant_mismatch` whatever the role, and an actor that reads may not
  manage.

  The platform network is checked the same way, against the platform
  network's own record.
  """

  alias Sixnet.Actor

  @type action :: :overlay_read | :overlay_manage | :overlay_platform_manage

  @doc "`:ok`, or why not."
  @spec check(Actor.t(), action(), struct() | nil) ::
          :ok | {:error, :no_organization | :tenant_mismatch | :forbidden}
  def check(%Actor{network_id: nil}, _action, _object), do: {:error, :no_organization}
  def check(%Actor{}, _action, nil), do: {:error, :no_organization}

  def check(%Actor{network_id: network_id, role: role}, action, object) do
    cond do
      tenant_of(object) != network_id -> {:error, :tenant_mismatch}
      allows?(role, action) -> :ok
      true -> {:error, :forbidden}
    end
  end

  @doc "The network a record belongs to."
  @spec tenant_of(struct()) :: Ecto.UUID.t() | nil
  def tenant_of(%Sixnet.Overlay.Network{id: id}), do: id
  def tenant_of(%{organization_id: id}), do: id

  defp allows?(:manage, _action), do: true
  defp allows?(:read, :overlay_read), do: true
  defp allows?(_role, _action), do: false
end
