defmodule SixnetWeb.OverlayHeadRateLimiter do
  @moduledoc """
  The bucket the head spends on `/overlay/head/*`, after its bearer has shown
  that it is the head. `SixnetWeb.RateLimiter` under this name.

  One bucket under one key, for every head on the shared secret and whatever
  address each calls from. Only a call that presented the secret spends it
  (`SixnetWeb.Plugs.OverlayHeadRateLimit`).

  Its capacity has to stay above what all the heads on the secret may ask
  together by their own settings.
  """

  alias SixnetWeb.RateLimiter

  @doc false
  def child_spec(_opts), do: RateLimiter.child_spec(name: __MODULE__)

  @spec allow?() :: :allow | :deny
  def allow?, do: RateLimiter.allow?(__MODULE__, :head)

  @doc false
  def reset, do: RateLimiter.reset(__MODULE__)
end
