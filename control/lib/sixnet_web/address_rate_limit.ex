defmodule SixnetWeb.AddressRateLimit do
  @moduledoc "The bucket identity for an address: IPv4 as-is, IPv6 by /64."

  import Bitwise

  # IPv4-mapped IPv6 belongs in the same bucket as its native IPv4 address.
  def key({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: {high >>> 8, high &&& 255, low >>> 8, low &&& 255}

  def key({a, b, c, d, _e, _f, _g, _h}), do: {a, b, c, d, 0, 0, 0, 0}
  def key({a, b, c, d}), do: {a, b, c, d}
  def key(:unknown_peer), do: :unknown_peer
end
