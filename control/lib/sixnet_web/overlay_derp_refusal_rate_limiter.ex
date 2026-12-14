defmodule SixnetWeb.OverlayDerpRefusalRateLimiter do
  @moduledoc """
  The bucket a refused call to `/overlay/derp/*` spends: no bearer, a wrong
  one, or an instance id it does not belong to. `SixnetWeb.RateLimiter`
  under this name.

  Keyed on the TCP peer, and spent only by refusals
  (`SixnetWeb.Plugs.OverlayDerpAuth`). In production that peer is the edge
  proxy, so this is one bucket shared by every caller on the internet. That
  is safe because an authenticated call never reads it: a flood of refusals
  arriving through the same proxy as the relay leaves the relay's calls
  answered. Once it is empty, refusals are 429 and are not logged.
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
