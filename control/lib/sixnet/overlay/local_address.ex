defmodule Sixnet.Overlay.LocalAddress do
  @moduledoc """
  An observed private host-interface address and subnet; never an advertised
  route.

  Only RFC 1918 IPv4 and unique-local IPv6 (`fc00::/7`) are accepted — the same
  rule as the connector's `netip.Addr.IsPrivate`. Every member of the
  organization can read these on the Network page, and a public address (a
  laptop's global IPv6 names its owner's home network) or a link-local one
  (which may carry the interface's MAC) is not theirs to read.
  """
  use Sixnet.Schema
  import Ecto.Changeset

  @primary_key false
  @derive Jason.Encoder
  embedded_schema do
    field :interface, :string
    field :address, :string
    field :subnet, :string
  end

  def changeset(address, attrs) do
    address
    |> cast(attrs, [:interface, :address, :subnet])
    |> validate_required([:interface, :address, :subnet])
    |> validate_length(:interface, max: 128)
    |> validate_change(:address, fn :address, value ->
      case :inet.parse_strict_address(String.to_charlist(value)) do
        {:ok, address} -> private(:address, address, "must be a private IP address")
        {:error, :einval} -> [address: "must be an IP address"]
      end
    end)
    |> validate_change(:subnet, fn :subnet, value ->
      case {String.split(value, "/"), EctoNetwork.INET.cast(value)} do
        {[_address, _mask], {:ok, %Postgrex.INET{address: prefix}}} ->
          private(:subnet, prefix, "must be a private IP prefix")

        _invalid ->
          [subnet: "must be an IP prefix"]
      end
    end)
  end

  defp private(field, address, message) do
    if private?(address), do: [], else: [{field, message}]
  end

  defp private?({10, _, _, _}), do: true
  defp private?({172, second, _, _}) when second in 16..31, do: true
  defp private?({192, 168, _, _}), do: true
  defp private?({first, _, _, _, _, _, _, _}) when first in 0xFC00..0xFDFF, do: true
  defp private?(_address), do: false
end
