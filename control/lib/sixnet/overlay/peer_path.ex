defmodule Sixnet.Overlay.PeerPath do
  @moduledoc """
  A connector's last observation of transport to one 6net address. `via` is
  the UDP address a direct path uses, `ip:port` as the node reports it; nil
  for a relayed or idle peer.
  """
  use Sixnet.Schema
  import Ecto.Changeset

  @primary_key false
  @derive Jason.Encoder
  embedded_schema do
    field :address, :string
    field :path, Ecto.Enum, values: [:direct, :derp, :peer_relay, :idle, :unknown]
    field :relay, :string
    field :via, :string
  end

  def changeset(path, attrs) do
    path
    |> cast(attrs, [:address, :path, :relay, :via])
    |> validate_required([:address, :path])
    |> validate_length(:relay, max: 64)
    |> validate_length(:via, max: 64)
    |> validate_change(:address, fn :address, value ->
      case :inet.parse_ipv6_address(String.to_charlist(value)) do
        {:ok, _address} -> []
        {:error, :einval} -> [address: "must be an IPv6 address"]
      end
    end)
  end
end
