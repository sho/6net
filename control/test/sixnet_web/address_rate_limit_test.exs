defmodule SixnetWeb.AddressRateLimitTest do
  use ExUnit.Case, async: true

  alias SixnetWeb.AddressRateLimit

  test "IPv4 and mapped IPv4 share a bucket without collapsing distinct IPv4 callers" do
    assert AddressRateLimit.key({203, 0, 113, 9}) == {203, 0, 113, 9}
    assert AddressRateLimit.key({0, 0, 0, 0, 0, 0xFFFF, 0xCB00, 0x7109}) == {203, 0, 113, 9}
    refute AddressRateLimit.key({203, 0, 113, 9}) == AddressRateLimit.key({203, 0, 113, 10})
  end

  test "address limiters share the budget across an IPv6 /64, but not across prefixes" do
    for limiter <- [
          SixnetWeb.NodeRevokeRateLimiter,
          SixnetWeb.OverlayHeadRefusalRateLimiter
        ] do
      prefix = System.unique_integer([:positive]) |> rem(65_535)
      first = {0x2001, 0xDB8, prefix, 1, 0, 0, 0, 1}
      assert limiter.allow?(first) == :allow

      # Exhaust only this test's bucket and freeze its refill clock. The test
      # config allows 10,000 requests, which refills while a loop drains it.
      # No global config or other caller's bucket changes, and no sleeps.
      :sys.replace_state(limiter, fn state ->
        key = AddressRateLimit.key(first)
        assert Map.has_key?(state.buckets, key)
        frozen = {0.0, System.monotonic_time(:millisecond) + 60_000}
        %{state | buckets: Map.put(state.buckets, key, frozen)}
      end)

      assert limiter.allow?({0x2001, 0xDB8, prefix, 1, 0, 0, 1, 1}) == :deny
      assert limiter.allow?({0x2001, 0xDB8, prefix, 2, 0, 0, 1, 1}) == :allow
    end
  end
end
