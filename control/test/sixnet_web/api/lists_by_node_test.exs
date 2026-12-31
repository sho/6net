defmodule SixnetWeb.Api.ListsByNodeTest do
  @moduledoc """
  A list of services or of paths asked for one node, `?node_id=`: the rows are
  that node's in the whole list, as they are there and in its order, and only
  that node's are read.
  """

  use SixnetWeb.ConnCase, async: true

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Repo

  setup do
    platform!()
    %{credential: credential!()}
  end

  # Two networks of one tenant's, made up by chance from the run's seed: every
  # node is in the first and some are in both, some have one name, and calls go
  # in any order, of which some are refused. A service and a path that ended
  # are listed still, so the first network has two of each at the least.
  for round <- 1..6 do
    test "it is the node's part of the whole list, in made-up networks #{round}", ctx do
      :rand.seed(:exsss, {ExUnit.configuration()[:seed], unquote(round), 0})
      networks = [first, _second] = for _ <- 1..2, do: network!(ctx.credential)
      nodes = [one, two | _] = for _ <- 1..4, do: made_up_node!(ctx.credential, networks)

      for {from, to} <- [{one, two}, {two, one}],
          do: grant!(ctx.credential, first, from, service!(ctx.credential, first, to, 8080))

      for _ <- 1..60, do: something(ctx.credential, Enum.random(networks), nodes)

      for network <- networks, list <- ["services", "reach"] do
        whole = list(ctx.credential, network, list)
        assert network != first or length(whole) > 1

        for node <- [UUIDv7.generate() | nodes], also <- [%{} | also(whole)] do
          narrow = list(ctx.credential, network, list, Map.put(also, "node_id", node))
          assert narrow == Enum.filter(whole, &(on?(&1, node) and also?(&1, also)))
        end

        # Another writing of an id is no node's.
        for node <- [String.upcase(one), "", "x"],
            do: assert(list(ctx.credential, network, list, %{"node_id" => node}) == [])
      end
    end
  end

  test "what is read for one node does not grow with the others", ctx do
    network = network!(ctx.credential)
    [node, peer] = for _ <- 1..2, do: machine_node!(ctx.credential, network)
    grant!(ctx.credential, network, peer, service!(ctx.credential, network, node, 8080))
    lists = for list <- ["services", "reach"], do: "/networks/#{network}/#{list}?node_id=#{node}"
    before = Enum.map(lists, &rows_read(ctx.credential, &1))

    for port <- 1..5 do
      other = machine_node!(ctx.credential, network)
      grant!(ctx.credential, network, peer, service!(ctx.credential, network, other, port))
    end

    assert Enum.map(lists, &rows_read(ctx.credential, &1)) == before
  end

  defp list(credential, network, list, query \\ %{}) do
    path = "/networks/#{network}/#{list}?#{URI.encode_query(query)}"
    credential |> call!(:get, path, 200) |> Map.fetch!(list)
  end

  defp on?(%{"grantee" => grantee, "service" => service}, node),
    do: node in [grantee["node_id"], service["node_id"]]

  defp on?(%{"node_id" => on}, node), do: on == node

  # Another filter beside the node, each as a row of the list has it.
  defp also([]), do: []

  defp also(whole) do
    case Enum.random(whole) do
      %{"grantee" => grantee, "service" => service} = path ->
        [
          Map.take(path, ["status"]),
          Map.take(path, ["basis"]),
          %{"service_id" => service["id"]},
          %{"from_node_id" => grantee["node_id"]}
        ]

      service ->
        [Map.take(service, ["state"]), Map.take(service, ["kind", "state"])]
    end
  end

  defp also?(row, also) do
    Enum.all?(also, fn
      {"service_id", id} -> row["service"]["id"] == id
      {"from_node_id", id} -> row["grantee"]["node_id"] == id
      {field, value} -> row[field] == value
    end)
  end

  defp made_up_node!(credential, [first, second]) do
    node = machine_node!(credential, first)

    if :rand.uniform(2) == 1 do
      actor = Actor.system(:test, network_id: second)
      {:ok, _} = Overlay.grant_address(actor, Repo.get!(Node, node), Repo.get!(Network, second))
    end

    Repo.update_all(from(claim in NodeClaim, where: claim.node_id == ^node),
      set: [name: Enum.random(["box", "Box", "één"])]
    )

    node
  end

  # One call that may change a list. What the API refuses changes nothing.
  defp something(credential, network, nodes) do
    base = "/networks/#{network}"
    node = Enum.random(nodes)
    services = list(credential, network, "services")
    paths = list(credential, network, "reach")

    case Enum.random(~w(declare declare approve approve select remove grant grant grant
                        revoke expire leave)) do
      "declare" ->
        kind = Enum.random(["api", "egress", "ssh"])
        path = "#{base}/nodes/#{node}/services/#{Enum.random(8080..8083)}"
        call(credential, :put, path, %{kind: kind, rekind: true})

      "approve" ->
        with_one(services, &call(credential, :put, "#{base}/services/#{&1}/approval"))

      "select" ->
        with_one(services, &call(credential, :put, "#{base}/exit", %{service_id: &1}))

      "remove" ->
        with_one(services, &call(credential, :delete, "#{base}/services/#{&1}"))

      "grant" ->
        with_one(services, fn service ->
          body = %{node_id: node, service_id: service, expires_at: in_an_hour()}
          call(credential, :post, "#{base}/reach", body)
        end)

      "revoke" ->
        with_one(paths, &call(credential, :delete, "#{base}/reach/#{&1}"))

      "expire" ->
        with_one(paths, &call(credential, :put, "#{base}/reach/#{&1}/expiry"))

      "leave" ->
        if :rand.uniform(4) == 1, do: call(credential, :delete, "#{base}/nodes/#{node}/place")
    end
  end

  defp with_one([], _call), do: nil
  defp with_one(rows, call), do: call.(Enum.random(rows)["id"])

  defp grant!(credential, network, node, service) do
    body = %{node_id: node, service_id: service, expires_at: in_an_hour()}
    call!(credential, :post, "/networks/#{network}/reach", 201, body)
  end

  # How many rows the database answers one call with.
  defp rows_read(credential, path) do
    test = self()
    handler = {__MODULE__, make_ref()}

    count = fn _event, _measured, %{result: result}, _config ->
      with {:ok, %{num_rows: rows}} <- result,
           true <- self() == test,
           do: send(test, {:rows, rows})
    end

    :ok = :telemetry.attach(handler, [:sixnet, :repo, :query], count, nil)
    call!(credential, :get, path, 200)
    :telemetry.detach(handler)
    added_up(0)
  end

  defp added_up(rows) do
    receive do
      {:rows, more} -> added_up(rows + more)
    after
      0 -> rows
    end
  end
end
