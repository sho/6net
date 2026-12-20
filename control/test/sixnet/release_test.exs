defmodule Sixnet.ReleaseTest do
  use Sixnet.DataCase, async: true

  import ExUnit.CaptureIO

  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  describe "create_tenant/2" do
    test "prints a credential that works, and sets no limit unless told to" do
      assert %{max_networks: nil} = created(fn -> Release.create_tenant("acme") end)

      assert %{max_networks: 20_000} =
               created(fn -> Release.create_tenant("native", max_networks: 20_000) end)
    end

    test "says why it made none" do
      assert capture_io(fn -> Release.create_tenant("acme", max_networks: -1) end) =~
               "not created"

      assert_raise ArgumentError, fn -> Release.create_tenant("acme", max_network: 5) end
      refute Repo.exists?(Tenant)
    end

    defp created(fun) do
      [_, credential] = Regex.run(~r/^credential (\S+)$/m, capture_io(fun))
      assert {:ok, tenant} = Tenants.authenticate(credential)
      tenant
    end
  end

  describe "set_max_networks/2" do
    test "sets, changes and removes the limit" do
      {:ok, tenant, _credential} = Tenants.create("acme")

      for {max, printed} <- [{5, "max_networks 5"}, {0, "max_networks 0"}, {nil, "none"}] do
        assert capture_io(fn -> Release.set_max_networks(tenant.id, max) end) =~ printed
        assert Repo.reload!(tenant).max_networks == max
      end
    end

    test "raises, so the command fails, for no such tenant or no such limit" do
      {:ok, tenant, _credential} = Tenants.create("acme", max_networks: 5)

      for id <- [Ecto.UUID.generate(), "acme"] do
        assert_raise RuntimeError, ~r/no tenant/, fn -> Release.set_max_networks(id, 1) end
      end

      assert_raise RuntimeError, ~r/not changed/, fn ->
        Release.set_max_networks(tenant.id, -1)
      end

      assert Repo.reload!(tenant).max_networks == 5
    end
  end

  describe "set_login_origin/2" do
    test "sets and removes it, and says which it is" do
      assert %{login_origin: "https://a.example"} =
               tenant =
               created(fn ->
                 Release.create_tenant("acme", login_origin: "https://a.example")
               end)

      for {origin, printed} <- [
            {"https://b.example", "login_origin https://b.example"},
            {nil, "login_origin the installation's"}
          ] do
        assert capture_io(fn -> Release.set_login_origin(tenant.id, origin) end) =~ printed
        assert Repo.reload!(tenant).login_origin == origin
      end
    end

    test "raises, so the command fails, for no such tenant or no such address" do
      {:ok, tenant, _credential} = Tenants.create("acme")

      assert_raise RuntimeError, ~r/no tenant/, fn ->
        Release.set_login_origin(Ecto.UUID.generate(), "https://a.example")
      end

      assert_raise RuntimeError, ~r/not changed/, fn ->
        Release.set_login_origin(tenant.id, "http://a.example")
      end

      assert Repo.reload!(tenant).login_origin == nil
    end
  end
end
