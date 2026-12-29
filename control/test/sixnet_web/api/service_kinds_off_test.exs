defmodule SixnetWeb.Api.ServiceKindsOffTest do
  @moduledoc """
  What a deployment answers where tenants may define no kinds of service,
  which is every deployment until `SERVICE_KINDS` turns them on: the four
  calls are not there, a service names only the nine, and whatever was
  defined and declared while the setting was on is left as it was.
  """

  # Turns the setting off, which every test shares.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.ServiceKind
  alias Sixnet.Overlay.ServiceKinds
  alias Sixnet.Repo

  @calls [
    {:get, "/service-kinds"},
    {:get, "/service-kinds/printer"},
    {:put, "/service-kinds/printer"},
    {:delete, "/service-kinds/printer"}
  ]

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    base = "/networks/#{network}"

    # While it was on: a kind, a service of it approved and one waiting.
    assert ServiceKinds.enabled?()
    call!(credential, :put, "/service-kinds/printer", 200, %{reach: "gateway", carry: "socket"})
    node = machine_node!(credential, network)
    path = "#{base}/nodes/#{node}/services"

    %{"id" => approved} =
      call!(credential, :put, "#{path}/9100", 200, %{kind: "printer", approve: true})

    %{"id" => waiting} = call!(credential, :put, "#{path}/9101", 200, %{kind: "printer"})

    Application.put_env(:sixnet, :service_kinds, false)
    on_exit(fn -> Application.put_env(:sixnet, :service_kinds, true) end)

    %{credential: credential, base: base, node: node, approved: approved, waiting: waiting}
  end

  # What was sent, without the id of the request.
  defp sent(method, path, headers) do
    conn =
      headers
      |> Enum.reduce(build_conn(), fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)
      |> dispatch(@endpoint, method, "/api/v1" <> path, body(headers))

    assert conn.state == :sent
    headers = Enum.reject(conn.resp_headers, fn {name, _value} -> name == "x-request-id" end)
    {conn.status, headers, conn.resp_body}
  end

  # A definition, where the call says it sends JSON.
  defp body(headers),
    do: if({"content-type", "application/json"} in headers, do: ~s({"reach":"open"}))

  test "the four calls answer as a path with no route does, to the byte, whoever asks", ctx do
    callers = [
      [{"authorization", "Bearer " <> ctx.credential}, {"content-type", "application/json"}],
      [{"content-type", "application/json"}],
      [{"authorization", "Bearer no-such-credential"}, {"content-type", "application/json"}],
      [{"authorization", "Bearer " <> ctx.credential}, {"accept", "text/html"}],
      []
    ]

    for {method, path} <- @calls, headers <- callers do
      no_route = sent(method, String.replace(path, "service-kinds", "no-such-thing"), headers)

      assert {404, _headers, ~s({"errors":{"detail":"Not Found"}})} = no_route
      assert sent(method, path, headers) == no_route, "#{method} #{path} #{inspect(headers)}"
    end

    # Nothing was read or changed by any of them.
    assert [%ServiceKind{name: "printer", retired_at: nil}] = Repo.all(ServiceKind)
  end

  test "with it on, the same calls are there: a credential is asked for first", ctx do
    Application.put_env(:sixnet, :service_kinds, true)

    for {method, path} <- @calls do
      conn = build_conn() |> dispatch(@endpoint, method, "/api/v1" <> path, nil)
      assert conn.status == 401
    end

    assert %{"kinds" => [%{"name" => "printer"}]} =
             call!(ctx.credential, :get, "/service-kinds", 200)
  end

  test "a service names only the nine: a word the tenant defined is 422 invalid, as any word",
       ctx do
    path = "#{ctx.base}/nodes/#{ctx.node}/services"

    for body <- [%{kind: "printer"}, %{kind: "printer", approve: true}, %{kind: "never_defined"}] do
      assert call!(ctx.credential, :put, "#{path}/9200", 422, body) == %{"error" => "invalid"}
    end

    # The port of one that stands, too: the word is refused before the port is read.
    assert call!(ctx.credential, :put, "#{path}/9100", 422, %{kind: "printer"}) == %{
             "error" => "invalid"
           }

    assert %{"kind" => "api"} = call!(ctx.credential, :put, "#{path}/9200", 200, %{kind: "api"})

    # And the port a service of the tenant's kind holds is still taken.
    assert call!(ctx.credential, :put, "#{path}/9100", 409, %{kind: "api"}) ==
             %{"error" => "port_taken", "kind" => "printer", "destination" => nil}
  end

  test "what was declared while it was on is read, approved, rendered and removed as before",
       ctx do
    assert %{"services" => services} =
             call!(ctx.credential, :get, "#{ctx.base}/services?kind=printer", 200)

    assert Enum.sort(for(s <- services, do: {s["id"], s["state"]})) ==
             Enum.sort([{ctx.approved, "approved"}, {ctx.waiting, "declared"}])

    assert %NodeService{kind: "printer", reach: "gateway", carry: "socket"} =
             Repo.get!(NodeService, ctx.approved)

    assert %{"state" => "approved", "kind" => "printer"} =
             call!(ctx.credential, :put, "#{ctx.base}/services/#{ctx.waiting}/approval", 200)

    assert :ok = perform_job(RenderWorker, %{"node_id" => ctx.node})

    rendered =
      Repo.one!(
        from(c in NodeConfigRevision,
          where: c.node_id == ^ctx.node,
          order_by: [desc: c.revision],
          limit: 1,
          select: c.rendered
        )
      )

    assert for(
             s <- rendered["services"],
             do: {s["kind"], s["port"], s["state"], s["forwardable"]}
           ) ==
             [{"printer", 9100, "approved", true}, {"printer", 9101, "approved", true}]

    assert %{"state" => "removed"} =
             call!(ctx.credential, :delete, "#{ctx.base}/services/#{ctx.approved}", 200)
  end

  test "the port of one removed is not kept for good: one of the nine takes it with rekind",
       ctx do
    path = "#{ctx.base}/nodes/#{ctx.node}/services"

    # Removed while the setting is off, and one removed and its kind retired
    # while it was on.
    Application.put_env(:sixnet, :service_kinds, true)
    call!(ctx.credential, :put, "/service-kinds/oldkind", 200, %{reach: "open"})
    %{"id" => old} = call!(ctx.credential, :put, "#{path}/9102", 200, %{kind: "oldkind"})
    call!(ctx.credential, :delete, "#{ctx.base}/services/#{old}", 200)
    call!(ctx.credential, :delete, "/service-kinds/oldkind", 200)
    Application.put_env(:sixnet, :service_kinds, false)
    call!(ctx.credential, :delete, "#{ctx.base}/services/#{ctx.approved}", 200)

    for {port, id, word} <- [{9100, ctx.approved, "printer"}, {9102, old, "oldkind"}] do
      # Its own word is no kind while the setting is off, and another kind
      # does not take the port unasked.
      assert call!(ctx.credential, :put, "#{path}/#{port}", 422, %{kind: word}) ==
               %{"error" => "invalid"}

      assert call!(ctx.credential, :put, "#{path}/#{port}", 409, %{kind: "api"}) ==
               %{"error" => "port_taken", "kind" => word, "withdrawn" => true}

      assert %{"id" => ^id, "kind" => "api", "state" => "approved"} =
               call!(ctx.credential, :put, "#{path}/#{port}", 200, %{
                 kind: "api",
                 rekind: true,
                 approve: true
               })

      # The same service, and nothing of the kind it was is left on it.
      assert %NodeService{kind: :api, status: :approved, reach: nil, carry: nil} =
               Repo.get!(NodeService, id)
    end

    # One that stands keeps its port, with the word or without.
    for body <- [%{kind: "api"}, %{kind: "api", rekind: true}] do
      assert call!(ctx.credential, :put, "#{path}/9101", 409, body) ==
               %{"error" => "port_taken", "kind" => "printer", "destination" => nil}
    end
  end

  test "turned on again, the definitions are as they were left", ctx do
    Application.put_env(:sixnet, :service_kinds, true)

    assert %{"name" => "printer", "state" => "defined", "reach" => "gateway", "carry" => "socket"} =
             call!(ctx.credential, :get, "/service-kinds/printer", 200)

    path = "#{ctx.base}/nodes/#{ctx.node}/services"

    assert %{"kind" => "printer"} =
             call!(ctx.credential, :put, "#{path}/9300", 200, %{kind: "printer"})
  end
end
