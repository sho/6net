defmodule SixnetWeb.OverlayHeadRateLimiter do
  @moduledoc """
  The head channel's bucket. `SixnetWeb.RateLimiter` under this name.

  Its own process rather than a key in the email webhook's: the two endpoints
  admit wildly different volumes, and a capacity is a statement about one
  endpoint's traffic.
  """

  alias SixnetWeb.RateLimiter

  @doc false
  def child_spec(_opts), do: RateLimiter.child_spec(name: __MODULE__)

  @spec allow?(term()) :: :allow | :deny
  def allow?(address),
    do: RateLimiter.allow?(__MODULE__, SixnetWeb.AddressRateLimit.key(address))

  @doc false
  def reset, do: RateLimiter.reset(__MODULE__)
end
