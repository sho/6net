defmodule SixnetWeb.OverlayHeadRefusalRateLimiter do
  @moduledoc """
  The bucket a refused call to `/overlay/head/*` spends: no bearer, a wrong
  one, or an installation with no secret configured. `SixnetWeb.RateLimiter`
  under this name.

  Keyed on the TCP peer, and spent only by refusals
  (`SixnetWeb.Plugs.OverlayHeadAuth`). Once it is empty, refusals are 429 and
  the warning that names the caller is not written. The endpoint's own lines
  for a request and its answer are written either way, at a log level that
  writes them.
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
