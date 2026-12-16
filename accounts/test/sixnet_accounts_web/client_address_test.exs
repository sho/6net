defmodule SixnetAccountsWeb.ClientAddressTest do
  use ExUnit.Case, async: false

  alias SixnetAccountsWeb.ClientAddress

  defp caller(peer, forwarded \\ [], trusted \\ "") do
    was = Application.fetch_env!(:sixnet_accounts, ClientAddress)
    Application.put_env(:sixnet_accounts, ClientAddress, trusted_proxies: trusted)
    on_exit(fn -> Application.put_env(:sixnet_accounts, ClientAddress, was) end)

    {:ok, ip} = peer |> String.to_charlist() |> :inet.parse_address()
    conn = %{Plug.Test.conn(:get, "/") | remote_ip: ip}
    headers = for value <- List.wrap(forwarded), do: {"x-forwarded-for", value}
    ClientAddress.caller(%{conn | req_headers: headers})
  end

  test "an IPv6 caller is its /64, and an IPv4 one its address" do
    assert caller("2001:db8:1:2:3:4:5:6") == "2001:db8:1:2::/64"
    assert caller("2001:db8:1:2:ffff::1") == "2001:db8:1:2::/64"
    assert caller("192.0.2.7") == "192.0.2.7"
  end

  test "IPv4 callers of an IPv6 socket are told apart" do
    assert caller("::ffff:192.0.2.7") == "192.0.2.7"
    assert caller("::ffff:192.0.2.8") == "192.0.2.8"
  end

  test "a forwarded address is believed only from a trusted proxy" do
    assert caller("192.0.2.7", "198.51.100.1") == "192.0.2.7"
    assert caller("10.0.0.1", "198.51.100.1", "10.0.0.1") == "198.51.100.1"
    assert caller("::ffff:10.0.0.1", "198.51.100.1", "10.0.0.0/8") == "198.51.100.1"
    assert caller("11.0.0.1", "198.51.100.1", "10.0.0.0/8") == "11.0.0.1"
    assert caller("fd00::1", "2001:db8::1", "fd00::/8, 10.0.0.1") == "2001:db8::/64"
  end

  test "what the caller wrote before the proxy's own entry is not believed" do
    assert caller("10.0.0.1", "203.0.113.9, 198.51.100.1", "10.0.0.1") == "198.51.100.1"
    assert caller("10.0.0.1", ["203.0.113.9", "198.51.100.1"], "10.0.0.1") == "198.51.100.1"

    assert caller("10.0.0.1", "203.0.113.9, 198.51.100.1, 10.0.0.2", "10.0.0.0/24") ==
             "198.51.100.1"
  end

  test "nonsense from the proxy leaves the proxy's address" do
    assert caller("10.0.0.1", "unknown", "10.0.0.1") == "10.0.0.1"
    assert caller("10.0.0.1", "", "10.0.0.1") == "10.0.0.1"
  end

  test "a TRUSTED_PROXY that cannot be read is refused" do
    was = Application.fetch_env!(:sixnet_accounts, ClientAddress)
    on_exit(fn -> Application.put_env(:sixnet_accounts, ClientAddress, was) end)

    for bad <- ["proxy.internal", "10.0.0.0/33", "10.0.0.0/x", "10.0.0.0/8/8", "10.0.0.1, nope"] do
      Application.put_env(:sixnet_accounts, ClientAddress, trusted_proxies: bad)
      assert_raise ArgumentError, ~r/TRUSTED_PROXY/, fn -> ClientAddress.check!() end
    end

    for good <- ["", "10.0.0.1", "10.0.0.0/8, fd00::/8"] do
      Application.put_env(:sixnet_accounts, ClientAddress, trusted_proxies: good)
      assert ClientAddress.check!() == :ok
    end
  end
end
