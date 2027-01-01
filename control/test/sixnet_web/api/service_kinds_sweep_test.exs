defmodule SixnetWeb.Api.ServiceKindsSweepTest do
  @moduledoc """
  The codes that came with a tenant's own kinds, and every call that is not one
  of the five they belong to.

  The five are the four calls of `/service-kinds` and a `PUT` of a service.
  Every other route of `/api/v1` is called here, as a tenant that has defined
  kinds, retired one, reached its limit of none, and has services of them live,
  waiting and withdrawn: with the ids of those services, and with every word of
  its kinds and of a definition in the body and the query. None answers one of
  the seven codes. The routes are read from the router, so one added later is
  swept before anybody remembers to.
  """

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo
  alias SixnetWeb.Api.Reply

  @codes ~w(kind_name_invalid kind_name_reserved carry_needs_gateway kind_port kind_defined
            kind_retired kind_limit)

  @theirs [
    {:get, "/service-kinds"},
    {:get, "/service-kinds/:name"},
    {:put, "/service-kinds/:name"},
    {:delete, "/service-kinds/:name"},
    {:put, "/networks/:network_id/nodes/:node_id/services/:port"}
  ]

  # It reads the network's id and nothing else, answers `not_found` or opens a
  # stream, and a stream does not end for a test to read.
  @stream {:get, "/networks/:network_id/traffic/live"}

  @routes for %{path: "/api/v1" <> path, verb: verb} <- SixnetWeb.Router.__routes__(),
              {verb, path} not in @theirs and {verb, path} != @stream,
              do: {verb, path}

  # A kind that takes services, one that is retired, a name that no kind may
  # have, two of the nine (one a client may put and one it may not), and a word
  # nobody defined.
  @words ["printer", "scanner", "Not a name", "api", "vmrunner", "plotter"]

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    partner = network!(credential)
    person = member!(credential, network)
    machine = machine!(credential, network)
    from = node!(network, %{machine_id: machine})
    to = machine_node!(credential, network)
    site = site_computer!(credential, network)
    exit = service!(credential, network, to, 8443, "egress")

    call!(credential, :put, "/service-kinds/printer", 200, %{reach: "open"})
    call!(credential, :put, "/service-kinds/scanner", 200, %{reach: "gateway", carry: "socket"})
    services = "/networks/#{network}/nodes/#{to}/services"

    [live, withdrawn, refused_at] =
      for port <- [8080, 8081, 9090] do
        %{"id" => id} =
          call!(credential, :put, "#{services}/#{port}", 200, %{kind: "printer", approve: true})

        id
      end

    # One of a kind that was retired after it was put, waiting for approval.
    %{"id" => waiting} = call!(credential, :put, "#{services}/8082", 200, %{kind: "scanner"})
    call!(credential, :delete, "/service-kinds/scanner", 200)

    %{"id" => reach} =
      call!(credential, :post, "/networks/#{network}/reach", 201, %{
        node_id: from,
        service_id: live,
        expires_at: in_an_hour()
      })

    for id <- [withdrawn, refused_at],
        do: call!(credential, :delete, "/networks/#{network}/services/#{id}", 200)

    place = fn node ->
      NodeGrant
      |> Repo.get_by!(node_id: node, organization_id: network)
      |> Repo.preload(:organization)
    end

    # A refusal at the port a withdrawn service of the tenant's kind holds.
    refusal = reach_refusal_fixture(Repo.get!(Node, to), place.(from), place.(to), port: 9090)

    %{"link" => %{"id" => link}, "token" => token} =
      call!(credential, :post, "/networks/#{partner}/links", 201, %{
        consumer_slug: Repo.get!(Network, network).slug
      })

    # One the tenant has let go, for the call that asks whether it has.
    gone = machine_node!(credential, network)
    gone_credential = node_credential!(gone)
    call!(credential, :delete, "/nodes/#{gone}", 200)

    %{
      credential: credential,
      person: person,
      gone: gone,
      laptop: node!(network, %{user_id: person}),
      services: [live, waiting, withdrawn],
      body: %{
        credential: node_credential!(to),
        gone_credential: gone_credential,
        reach: "this_machine",
        replace: true,
        name: "Renamed",
        slug: Repo.get!(Network, network).slug,
        label: "renamed",
        node_id: from,
        service_id: exit,
        machine_id: site.machine,
        expires_at: in_an_hour(),
        hosts: ["example.com"],
        policy: "{}",
        tags: ["tag:web"],
        consumer_slug: Repo.get!(Network, partner).slug,
        token: token,
        # The laptop's claim was made by none.
        enrollment_id: nil
      },
      ids: %{
        "network_id" => network,
        "person_id" => person,
        "subject_id" => machine,
        "computer_id" => site.computer,
        "node_id" => to,
        "reach_id" => reach,
        "refusal_id" => refusal.id,
        "enrollment_id" => site.enrollment.id,
        "link_id" => link
      },
      query: %{
        "from" => from,
        "to" => to,
        "port" => "8081",
        "machine" => to,
        "window" => "1h",
        "top" => "5",
        "after" => "0",
        "limit" => "100",
        "address" => address!(network, to)
      }
    }
  end

  defp fill(template, ids), do: Regex.replace(~r/:(\w+)/, template, fn _, name -> ids[name] end)

  # A read takes no body. A subject is told what it is, until a word says
  # otherwise.
  defp body(:get, _path, _base, _said), do: %{}

  defp body(_verb, "/networks/:network_id/subjects/:subject_id", base, said),
    do: base |> Map.put(:kind, "machine") |> Map.merge(said)

  defp body(_verb, "/nodes/:node_id/verify-released", base, said),
    do: %{base | credential: base.gone_credential} |> Map.merge(said)

  defp body(_verb, _path, base, said), do: Map.merge(base, said)

  # A claim's expiry, a place and an absence are a person's device's. Every other call is a
  # machine's.
  defp ids(ctx, "/nodes/:node_id/claim-expiry"), do: %{ctx.ids | "node_id" => ctx.laptop}

  defp ids(ctx, "/networks/:network_id/nodes/:node_id/" <> of)
       when of in ["place", "absence"],
       do: %{ctx.ids | "node_id" => ctx.laptop}

  defp ids(ctx, "/nodes/:node_id/verify-released"), do: %{ctx.ids | "node_id" => ctx.gone}
  defp ids(ctx, _path), do: ctx.ids

  # First no word at all, which is the call as its own tests make it. Then
  # every word, alone and beside everything else a definition or a `PUT` of a
  # service is given, in the body and in the query.
  defp said do
    beside = %{
      reach: "gateway",
      carry: "socket",
      port: 8081,
      rekind: true,
      approve: true,
      destination: "10.0.0.5:5432"
    }

    [
      %{}
      | for(word <- @words, more <- [%{}, beside], do: Map.merge(%{kind: word, name: word}, more))
    ]
  end

  test "the seven are the ones the API has for a tenant's kinds, and the routes are counted" do
    # Each has a status of its own in the table of refusals: the names here are
    # the names there.
    for code <- @codes do
      assert %{"error" => ^code} =
               build_conn()
               |> assign(:actor, Actor.new("tenant", role: :manage))
               |> Reply.run([], fn _conn -> Reply.refuse(String.to_existing_atom(code)) end)
               |> Map.fetch!(:resp_body)
               |> Jason.decode!()
    end

    assert length(@routes) == 72
  end

  for {verb, path} = route <- @routes do
    test "#{verb} #{path} answers none of them, whatever word it is given", ctx do
      {verb, path} = unquote(Macro.escape(route))

      # Each service in turn, where the route names one: live, waiting and of
      # a retired kind, and withdrawn.
      named =
        if path =~ ":service_id",
          do: for(id <- ctx.services, do: Map.put(ctx.ids, "service_id", id)),
          else: [ids(ctx, path)]

      answers =
        for ids <- named, said <- said() do
          query = ctx.query |> Map.merge(Map.new(said, fn {k, v} -> {to_string(k), v} end))
          target = fill(path, ids) <> "?" <> URI.encode_query(query)
          body = body(verb, path, ctx.body, said)
          conn = call(ctx.credential, verb, target, body, acting(ctx.person))

          error =
            case Jason.decode(conn.resp_body) do
              {:ok, %{"error" => error}} -> error
              _other -> nil
            end

          refute error in @codes, "#{verb} #{target} #{inspect(body)} answered #{conn.resp_body}"
          {conn.status, error}
        end

      # It was the route's own answer: the first call, which names no word and
      # comes before anything is changed, found what it names and was let in.
      {status, error} = hd(answers)
      assert status not in [401, 403, 404, 405], "#{verb} #{path} answered #{status} #{error}"

      if System.get_env("KINDS_PRINT"),
        do: IO.puts("sweep #{verb} #{path} => #{inspect(Enum.uniq(answers), limit: :infinity)}")
    end
  end

  test "a node's heartbeat that names a tenant's kind is refused in the word it always had",
       ctx do
    %{"network_id" => network, "node_id" => node} = ctx.ids

    for word <- @words -- ["api", "vmrunner"] do
      body = %{version: "0.4.1", services: [%{kind: word, port: 9300}]}
      conn = beat(network, node, node_credential!(node), body)
      assert {conn.status, Jason.decode!(conn.resp_body)["error"]} == {422, "kind_refused"}
    end
  end
end
