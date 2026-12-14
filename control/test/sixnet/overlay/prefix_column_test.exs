defmodule Sixnet.Overlay.PrefixColumnTest do
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures

  alias Sixnet.Overlay.Network

  test "a new organization has no overlay prefix until one is allocated" do
    org = organization_fixture()

    assert is_nil(Repo.get!(Network, org.id).overlay_prefix)
  end

  test "an overlay prefix round-trips as a Postgrex.INET with its netmask" do
    org = organization_fixture()
    prefix = %Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 7, 0, 0, 0, 0}, netmask: 64}

    {:ok, _org} =
      org
      |> Ecto.Changeset.change(overlay_prefix: prefix)
      |> Repo.update()

    assert Repo.get!(Network, org.id).overlay_prefix == prefix
  end

  test "two organizations cannot hold the same prefix" do
    prefix = %Postgrex.INET{address: {0xFD06, 0x06E7, 0x0000, 8, 0, 0, 0, 0}, netmask: 64}
    first = organization_fixture()
    second = organization_fixture()

    {:ok, _} = first |> Ecto.Changeset.change(overlay_prefix: prefix) |> Repo.update()

    assert {:error, changeset} =
             second
             |> Ecto.Changeset.change(overlay_prefix: prefix)
             |> Ecto.Changeset.unique_constraint(:overlay_prefix)
             |> Repo.update()

    assert "has already been taken" in errors_on(changeset).overlay_prefix
  end
end
