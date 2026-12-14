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
end
