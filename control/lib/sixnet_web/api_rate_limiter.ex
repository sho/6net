defmodule SixnetWeb.ApiRateLimiter do
  @moduledoc """
  The control API's bucket for refused calls, per address. A caller with a
  valid credential never spends from it. It decides what a refused call is
  answered, 401 or 429, and not whether its credential is looked up.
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
