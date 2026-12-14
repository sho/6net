defmodule SixnetWeb.NodeRevokeRateLimiter do
  @moduledoc "Per-address budget before checking an off-overlay node revocation credential."
  alias SixnetWeb.AddressRateLimit
  alias SixnetWeb.RateLimiter

  def child_spec(_opts), do: RateLimiter.child_spec(name: __MODULE__)
  def allow?(address), do: RateLimiter.allow?(__MODULE__, AddressRateLimit.key(address))
end
