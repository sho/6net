defmodule Sixnet.Tenants.Tenant do
  @moduledoc """
  A client of the control API: an organisation's own system, such as the
  product 6net was first built inside. It owns the networks and subjects it
  creates and can act on nothing else.

  `max_networks` is how many networks it may ever make, closed ones included;
  `nil` is no limit. See `Sixnet.Tenants.network_room/1`.

  `login_origin` is where its people sign in; `nil` is the installation's own.
  See `Sixnet.Tenants.login_origin/1`.
  """

  use Sixnet.Schema

  schema "tenants" do
    field :name, :string
    field :secret_hash, :binary, redact: true
    field :disabled_at, :utc_datetime_usec
    field :max_networks, :integer
    field :login_origin, :string

    timestamps()
  end
end
