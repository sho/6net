defmodule SixnetWeb.OverlayDerpRateLimiter do
  @moduledoc """
  The bucket an authenticated call to `/overlay/derp/*` spends, keyed on the
  DERP instance id its bearer proved. `SixnetWeb.RateLimiter` under this
  name.

  Never keyed on an address: in production the app's TCP peer is the edge
  proxy, so an address key would be one bucket anyone could empty, and the
  relay's calls for real nodes would fail. Its capacity sits above the
  relay's two admission lanes together, so it never binds while the relay
  works; it catches a relay at fault.
  """

  alias SixnetWeb.RateLimiter

  @doc false
  def child_spec(_opts), do: RateLimiter.child_spec(name: __MODULE__)

  @spec allow?(String.t()) :: :allow | :deny
  def allow?(instance_id) when is_binary(instance_id),
    do: RateLimiter.allow?(__MODULE__, instance_id)

  @doc false
  def reset, do: RateLimiter.reset(__MODULE__)
end
