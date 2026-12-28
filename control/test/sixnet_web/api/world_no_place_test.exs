defmodule SixnetWeb.Api.WorldNoPlaceTest do
  @moduledoc """
  `GET …/networks/:network_id/nodes/:node_id/world` is for a node that holds
  an address in the network named. Where its place there has ended it is not
  found, as `GET …/networks/:network_id/nodes/:node_id` says of it, for the
  current documents and for a numbered revision.

  It answered 200 there: for any network the node had ever had a place in. Two
  ways to be in that state:

    * a person who is in two networks leaves one, through the API. The device
      keeps its place in the other and is rendered for it, so what was shown
      under the network it had left held nothing of that network.
    * a node's only place is ended and the node is not removed, which no call
      of the API does (`Sixnet.Overlay.Grants.deactivate/3`). Its config is
      not written again, so what was shown was the last config it was given,
      with the address it no longer holds.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo

  @not_found %{"error" => "not_found"}

  setup do
    platform!()
    credential = credential!()

    [one, two] =
      for _network <- 1..2 do
        network = network!(credential)
        place_gateway!(credential, network)
        network
      end

    ada = UUIDv7.generate()
    call!(credential, :put, "/people/#{ada}", 200, %{label: "ada", handle: "ada@acme.test"})

    %{credential: credential, one: one, two: two, ada: ada}
  end

  defp joins!(ctx, network),
    do: call!(ctx.credential, :put, "/networks/#{network}/members/#{ctx.ada}", 200)

  defp settle, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp read(ctx, path, status), do: call!(ctx.credential, :get, path, status)

  # The three ways the network is asked for the node.
  defp asked(ctx, network, node) do
    base = "/networks/#{network}/nodes/#{node}"

    for path <- [base, base <> "/world", base <> "/world?revision=1"],
        do: call(ctx.credential, :get, path)
  end

  test "a device whose person has left the network is not found there, and is as it was in " <>
         "the network it is still in",
       ctx do
    %{one: one, two: two} = ctx
    for network <- [one, two], do: joins!(ctx, network)
    laptop = node!(one, %{user_id: ctx.ada})
    {:ok, _placed} = UserGrants.reconcile(ctx.ada)
    settle()

    # In both: found, and its documents shown, under either.
    for network <- [one, two] do
      assert [200, 200, 200] = Enum.map(asked(ctx, network, laptop), & &1.status)
    end

    call!(ctx.credential, :delete, "/networks/#{one}/members/#{ctx.ada}", 200)
    settle()

    # The tenant has the device still, in the other network.
    assert %{"status" => "active", "network_ids" => [^two]} = read(ctx, "/nodes/#{laptop}", 200)

    # Under the network it left: not found, three times the same answer.
    for conn <- asked(ctx, one, laptop) do
      assert json_response(conn, 404) == @not_found
    end

    # And whatever revision is asked for: one that is no number is `invalid`
    # of a node the network has, and this is not one.
    for revision <- ["abc", "0"] do
      path = "/networks/#{one}/nodes/#{laptop}/world?revision=#{revision}"
      assert read(ctx, path, 404) == @not_found
      assert %{"error" => "invalid"} = read(ctx, String.replace(path, one, two), 422)
    end

    # Under the one it is in: found, and both documents, which name its
    # address there.
    there = address!(two, laptop)
    assert %{"node_id" => ^laptop} = read(ctx, "/networks/#{two}/nodes/#{laptop}", 200)

    assert %{"world" => %{"rendered" => %{"addresses" => [^there]}}, "config" => %{}} =
             shown = read(ctx, "/networks/#{two}/nodes/#{laptop}/world", 200)

    revision = shown["world"]["revision"]

    assert read(ctx, "/networks/#{two}/nodes/#{laptop}/world?revision=#{revision}", 200)["world"] ==
             shown["world"]
  end

  test "a node whose only place has ended and that is not removed: the config it was last " <>
         "given, with the address it held, is not shown",
       ctx do
    %{one: one} = ctx
    joins!(ctx, one)
    laptop = node!(one, %{user_id: ctx.ada})
    settle()

    held = address!(one, laptop)
    shown = read(ctx, "/networks/#{one}/nodes/#{laptop}/world", 200)
    assert Jason.encode!(shown["config"]) =~ held

    place = Repo.get_by!(NodeGrant, node_id: laptop, organization_id: one)
    {:ok, _ended} = Grants.deactivate(Actor.system(:test), place, "test")
    settle()

    # The tenant has the node, in no network, and the store still holds the
    # config that names the address.
    assert %{"status" => "active", "network_ids" => []} = read(ctx, "/nodes/#{laptop}", 200)
    assert Jason.encode!(Store.latest_config(laptop).rendered) =~ held

    for conn <- asked(ctx, one, laptop) do
      assert json_response(conn, 404) == @not_found
    end
  end
end
