defmodule Sixnet.Overlay.NetworkTest do
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Network
  alias Sixnet.Repo

  test "the platform id is the platform organization's id" do
    assert Network.platform_id() == Network.platform_id()
  end

  test "a network row reads the organization's own columns" do
    organization = organization_fixture()
    network = Repo.get!(Network, organization.id)

    assert network.slug == organization.slug
    assert network.name == organization.name
    assert network.overlay_prefix == organization.overlay_prefix
    refute Network.closed?(network)
    assert Repo.exists?(Network.open() |> Ecto.Query.where(id: ^organization.id))
  end
end
