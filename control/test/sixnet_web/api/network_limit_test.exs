defmodule SixnetWeb.Api.NetworkLimitTest do
  @moduledoc """
  How many networks a tenant may make, and what it is told when there are no
  more to be had. `Sixnet.TenantConcurrencyTest` asks for several at once.
  """

  use SixnetWeb.ConnCase, async: true

  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Repo
  alias Sixnet.Tenants

  defp tenant!(opts \\ []) do
    {:ok, _tenant, credential} =
      Tenants.create("tenant-#{System.unique_integer([:positive])}", opts)

    credential
  end

  defp put_network(credential, status, id \\ UUIDv7.generate(), headers \\ %{}) do
    body = %{name: "Network", slug: "net-#{System.unique_integer([:positive])}"}
    {id, call!(credential, :put, "/networks/#{id}", status, body, headers)}
  end

  test "a tenant at its limit is refused another, and nothing is kept of it" do
    credential = tenant!(max_networks: 2)
    for _ <- 1..2, do: network!(credential)

    {id, answer} = put_network(credential, 409)
    assert answer == %{"error" => "network_limit"}
    assert is_nil(Repo.get(Network, id))
  end

  test "a closed network still counts, so closing one makes no room" do
    credential = tenant!(max_networks: 1)
    first = network!(credential)
    assert %{"closed_at" => closed} = call!(credential, :put, "/networks/#{first}/closure", 200)
    assert closed

    assert {_id, %{"error" => "network_limit"}} = put_network(credential, 409)

    call!(credential, :delete, "/networks/#{first}/closure", 200)
    assert {_id, %{"error" => "network_limit"}} = put_network(credential, 409)
  end

  test "a tenant at its limit still renames, closes and reopens what it has" do
    credential = tenant!(max_networks: 1)
    id = network!(credential)

    assert %{"name" => "New"} = call!(credential, :put, "/networks/#{id}", 200, %{name: "New"})
    call!(credential, :put, "/networks/#{id}/closure", 200)
    call!(credential, :delete, "/networks/#{id}/closure", 200)
  end

  test "a network that was refused takes none of the limit" do
    credential = tenant!(max_networks: 1)
    bad = %{name: "Network", slug: "Not A Slug"}
    call!(credential, :put, "/networks/#{UUIDv7.generate()}", 422, bad)

    network!(credential)
  end

  test "a limit of none refuses the first; no limit refuses nobody; one tenant's is its own" do
    assert {_id, %{"error" => "network_limit"}} = put_network(tenant!(max_networks: 0), 409)

    unlimited = tenant!()
    for _ <- 1..3, do: network!(unlimited)
  end

  test "a refusal does not spend the key, so the same call works once there is room" do
    {:ok, tenant, credential} = Tenants.create("native", max_networks: 0)
    path = "/networks/#{UUIDv7.generate()}"
    body = %{name: "Network", slug: "net-#{System.unique_integer([:positive])}"}
    key = %{"idempotency-key" => "make-it"}

    assert %{"error" => "network_limit"} = call!(credential, :put, path, 409, body, key)
    {:ok, _tenant} = Tenants.set_max_networks(tenant, 1)
    made = call!(credential, :put, path, 201, body, key)
    assert made == call!(credential, :put, path, 201, body, key)
  end

  test "with every prefix spent, a tenant is told so and no network is left without one" do
    credential = tenant!()
    existing = network!(credential)
    Repo.insert!(%Prefix.Slot{index: Prefix.max_index()})

    for headers <- [%{}, %{"idempotency-key" => "spent"}] do
      {id, answer} = put_network(credential, 503, UUIDv7.generate(), headers)
      assert answer == %{"error" => "prefix_space_exhausted"}
      assert is_nil(Repo.get(Network, id))
    end

    # The networks there are keep working.
    assert %{"prefix" => "fd06:6e7:" <> _} = call!(credential, :get, "/networks/#{existing}", 200)
  end
end
