defmodule SixnetWeb.OverlayTrafficRateLimiter do
  @moduledoc """
  The traffic batches' bucket: `SixnetWeb.RateLimiter` under this name,
  keyed by the authenticated node's id. A connector sends every two seconds
  at the most; capacity 2 over 1.8 s is a floor of one batch per 900 ms, with
  room for a resend that follows a lost answer at once.
  """

  alias SixnetWeb.RateLimiter

  @doc false
  def child_spec(_opts), do: RateLimiter.child_spec(name: __MODULE__)

  @spec allow?(term()) :: :allow | :deny
  def allow?(key), do: RateLimiter.allow?(__MODULE__, key)

  @doc false
  def reset, do: RateLimiter.reset(__MODULE__)
end
