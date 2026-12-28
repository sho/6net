defmodule SixnetWeb.NodeRevokeRateLimiter do
  @moduledoc """
  The count of a node's own withdrawals that failed, for the address they
  came from.

  It is spent after the credential was checked and found wrong, and by
  nothing else, so it bounds no work and refuses no node that has its
  credential: it turns a failing caller's 401 into a 429
  (`SixnetWeb.NodeRevokeController`).
  """
  alias SixnetWeb.AddressRateLimit
  alias SixnetWeb.RateLimiter

  def child_spec(_opts), do: RateLimiter.child_spec(name: __MODULE__)
  def allow?(address), do: RateLimiter.allow?(__MODULE__, AddressRateLimit.key(address))
end
