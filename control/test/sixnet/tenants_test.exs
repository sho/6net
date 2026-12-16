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
end
