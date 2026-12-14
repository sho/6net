defmodule SixnetWeb.OverlayRefusalsRateLimiter do
  @moduledoc """
  The refusal reports' bucket: `SixnetWeb.RateLimiter` under this name,
  keyed by the authenticated node's id. A connector reports at most once a
  minute; capacity 2 over 120 s is that, with room for a batch that landed
  a little early.
  """

  alias SixnetWeb.RateLimiter

  @doc false
  def child_spec(_opts), do: RateLimiter.child_spec(name: __MODULE__)

  @spec allow?(term()) :: :allow | :deny
  def allow?(key), do: RateLimiter.allow?(__MODULE__, key)

  @doc false
  def reset, do: RateLimiter.reset(__MODULE__)
end
