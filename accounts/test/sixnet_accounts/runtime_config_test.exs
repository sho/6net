defmodule SixnetAccounts.RuntimeConfigTest do
  # Sets the environment, which all tests share.
  use ExUnit.Case, async: false

  alias SixnetAccountsWeb.Endpoint

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  # What a deployment must set, and the two this is about.
  @required %{
    "DATABASE_URL" => "ecto://user:pass@db.example/accounts",
    "SECRET_KEY_BASE" => String.duplicate("k", 64),
    "CONTROL_URL" => "https://control.example",
    "CONTROL_CREDENTIAL" => "sixnet_0193a000-0000-7000-8000-000000000001_secret",
    "SMTP_URL" => "smtps://mail.example:465",
    "MAIL_FROM" => "6net <login@6net.example>"
  }
  @names Map.keys(@required) ++ ["PHX_HOST", "BASE_URL", "BIND_IP", "PORT"]

  setup do
    before = for name <- @names, do: {name, System.fetch_env(name)}
    for name <- @names, do: System.delete_env(name)

    on_exit(fn ->
      for {name, was} <- before do
        case was do
          {:ok, value} -> System.put_env(name, value)
          :error -> System.delete_env(name)
        end
      end
    end)
  end

  # What config/runtime.exs gives the endpoint in a deployment with this
  # environment.
  defp endpoint(env) do
    System.put_env(Map.merge(@required, env))

    @runtime
    |> Config.Reader.read!(env: :prod)
    |> Keyword.fetch!(:sixnet_accounts)
    |> Keyword.fetch!(Endpoint)
  end

  # The address every link begins with: those settings, as an address.
  defp address(env) do
    url = endpoint(env)[:url]
    to_string(%URI{scheme: url[:scheme], host: url[:host], port: url[:port]})
  end

  describe "where people reach the service" do
    test "is https and PHX_HOST, on port 443, as it always was" do
      assert endpoint(%{"PHX_HOST" => "login.6net.example"})[:url] ==
               [scheme: "https", host: "login.6net.example", port: 443]

      assert address(%{"PHX_HOST" => "login.6net.example"}) == "https://login.6net.example"
    end

    test "is BASE_URL where that is set, and PHX_HOST is then not needed" do
      assert address(%{"BASE_URL" => "https://login.6net.example"}) ==
               "https://login.6net.example"

      assert address(%{"BASE_URL" => " https://login.6net.example:8443/ \n"}) ==
               "https://login.6net.example:8443"

      assert address(%{"BASE_URL" => "http://127.0.0.1:4010"}) == "http://127.0.0.1:4010"
      assert address(%{"BASE_URL" => "http://localhost:4010"}) == "http://localhost:4010"
      assert address(%{"BASE_URL" => "http://[::1]:4010"}) == "http://[::1]:4010"

      # Both set: BASE_URL is the one that is used.
      assert address(%{"BASE_URL" => "http://localhost:4010", "PHX_HOST" => "other.example"}) ==
               "http://localhost:4010"
    end

    test "must be one or the other" do
      assert_raise RuntimeError, ~r/PHX_HOST is missing/, fn -> endpoint(%{}) end
      assert_raise RuntimeError, ~r/PHX_HOST is missing/, fn -> endpoint(%{"BASE_URL" => ""}) end
    end

    test "is refused when no browser could open it, or it would send a cookie in the clear" do
      for invalid <- [
            "login.6net.example",
            "http://login.6net.example",
            "http://192.0.2.1:4010",
            "ftp://localhost",
            "https://user:pass@login.6net.example",
            "https://login.6net.example/accounts",
            "https://login.6net.example?next=1",
            "https://login.6net.example#top",
            "https://",
            "https:// login.6net.example"
          ] do
        assert_raise RuntimeError, ~r/BASE_URL must be an https address/, fn ->
          endpoint(%{"BASE_URL" => invalid})
        end
      end
    end
  end

  describe "the address it listens on" do
    test "is every interface, IPv4 and IPv6, unless said" do
      assert endpoint(%{"PHX_HOST" => "login.6net.example"})[:http][:ip] ==
               {0, 0, 0, 0, 0, 0, 0, 0}

      assert endpoint(%{"PHX_HOST" => "login.6net.example", "BIND_IP" => ""})[:http][:ip] ==
               {0, 0, 0, 0, 0, 0, 0, 0}
    end

    test "is BIND_IP where that is set" do
      for {address, ip} <- [
            {"127.0.0.1", {127, 0, 0, 1}},
            {" ::1\n", {0, 0, 0, 0, 0, 0, 0, 1}},
            {"0.0.0.0", {0, 0, 0, 0}},
            {"fd06:6e7::1", {0xFD06, 0x6E7, 0, 0, 0, 0, 0, 1}}
          ] do
        assert endpoint(%{"PHX_HOST" => "login.6net.example", "BIND_IP" => address})[:http][:ip] ==
                 ip
      end
    end

    test "is refused when it is not an address" do
      for invalid <- ["localhost", "127.0.0.1:4010", "all", "[::1]"] do
        assert_raise RuntimeError, ~r/BIND_IP must be an address/, fn ->
          endpoint(%{"PHX_HOST" => "login.6net.example", "BIND_IP" => invalid})
        end
      end
    end
  end
end
