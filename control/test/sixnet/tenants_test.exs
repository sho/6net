defmodule Sixnet.TenantsTest do
  use Sixnet.DataCase, async: true

  alias Sixnet.Tenants

  test "a credential admits its tenant, and only the hash of its secret is stored" do
    {:ok, tenant, credential} = Tenants.create("acme")

    assert {:ok, admitted} = Tenants.authenticate(credential)
    assert admitted.id == tenant.id

    [_prefix, _id, secret] = String.split(credential, "_", parts: 3)
    refute tenant.secret_hash == secret
    assert tenant.secret_hash == :crypto.hash(:sha256, secret)
  end

  test "a wrong secret, an unknown id and a malformed credential are refused" do
    {:ok, tenant, credential} = Tenants.create("acme")

    assert Tenants.authenticate(credential <> "x") == :error
    assert Tenants.authenticate("sixnet_#{UUIDv7.generate()}_whatever") == :error
    assert Tenants.authenticate("sixnet_#{tenant.id}") == :error
    assert Tenants.authenticate("sixnet_not-a-uuid_secret") == :error
    assert Tenants.authenticate("Bearer nothing") == :error
  end

  test "rotating replaces the credential at once" do
    {:ok, tenant, old} = Tenants.create("acme")
    {:ok, _tenant, new} = Tenants.rotate(tenant)

    assert Tenants.authenticate(old) == :error
    assert {:ok, _} = Tenants.authenticate(new)
  end

  test "a disabled tenant is refused" do
    {:ok, tenant, credential} = Tenants.create("acme")
    tenant |> Ecto.Changeset.change(disabled_at: DateTime.utc_now()) |> Repo.update!()

    assert Tenants.authenticate(credential) == :error
  end

  test "names are unique" do
    {:ok, _tenant, _credential} = Tenants.create("acme")
    assert {:error, %Ecto.Changeset{}} = Tenants.create("acme")
  end

  describe "the limit on networks" do
    test "is none unless it is given" do
      {:ok, tenant, _credential} = Tenants.create("acme")
      assert Repo.reload!(tenant).max_networks == nil

      {:ok, limited, _credential} = Tenants.create("native", max_networks: 20_000)
      assert Repo.reload!(limited).max_networks == 20_000
    end

    test "can be set, changed and lifted, whatever the caller last read" do
      {:ok, stale, _credential} = Tenants.create("acme")

      for max <- [3, 0, nil, 5, nil] do
        assert {:ok, %{max_networks: ^max}} = Tenants.set_max_networks(stale, max)
        assert Repo.reload!(stale).max_networks == max
      end
    end

    test "is a whole number and not below zero" do
      {:ok, tenant, _credential} = Tenants.create("acme")

      for bad <- [-1, 1.5, "many", 3_000_000_000] do
        assert {:error, %Ecto.Changeset{}} = Tenants.set_max_networks(tenant, bad)
        assert {:error, %Ecto.Changeset{}} = Tenants.create("other", max_networks: bad)
      end

      assert Repo.reload!(tenant).max_networks == nil
    end
  end

  describe "where a tenant's people sign in" do
    test "is the installation's unless the tenant has its own" do
      {:ok, tenant, _credential} = Tenants.create("acme")
      assert Tenants.login_origin(tenant.id) == Sixnet.Urls.login_origin()
      assert Tenants.login_origin(nil) == Sixnet.Urls.login_origin()

      {:ok, own, _credential} = Tenants.create("own", login_origin: "https://login.example/")
      assert Tenants.login_origin(own.id) == {:ok, "https://login.example"}
    end

    test "is changed and taken back, leaving the rest of the tenant alone" do
      {:ok, tenant, credential} = Tenants.create("acme", max_networks: 5)

      assert {:ok, %{login_origin: "https://a.example:8443"}} =
               Tenants.set_login_origin(tenant, "https://a.example:8443")

      assert {:ok, %{login_origin: nil, max_networks: 5}} = Tenants.set_login_origin(tenant, nil)
      assert {:ok, _} = Tenants.authenticate(credential)
    end

    test "is an https origin, or http on this machine" do
      {:ok, tenant, _credential} = Tenants.create("acme")
      assert {:ok, _} = Tenants.set_login_origin(tenant, "http://localhost:4000")
      long = "https://" <> String.duplicate("a", 250) <> ".example"

      for bad <- ["", "acme", "http://acme.example", "ftp://acme.example", long, 5] do
        assert {:error, %Ecto.Changeset{}} = Tenants.set_login_origin(tenant, bad)
        assert {:error, %Ecto.Changeset{}} = Tenants.create("other", login_origin: bad)
      end

      assert Repo.reload!(tenant).login_origin == "http://localhost:4000"
    end
  end
end
