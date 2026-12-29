defmodule SixnetWeb.Api.ServiceKindsTest do
  @moduledoc """
  A tenant's own kinds of service through the control API: the four calls
  that define, read and retire one, and `PUT service` naming a word the
  tenant defined.

  What a service of such a kind then answers, beside its twin among the nine,
  is `Sixnet.Overlay.KindsBehaviourTest`'s. What another tenant reads is
  `SixnetWeb.Api.SharedDeviceTest`'s. What the setting off answers is
  `SixnetWeb.Api.ServiceKindsOffTest`'s. That two definitions at once wait
  for one another is `Sixnet.Overlay.ServiceKindsConcurrencyTest`'s, which
  needs connections of its own.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OverlayFixtures, only: [reach_refusal_fixture: 4]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.ServiceKind
  alias Sixnet.Overlay.ServiceKinds
  alias Sixnet.Repo

  @nine ~w(db preview egress api gateway ssh desk vmrunner site_runtime)

  setup do
    %{node: gateway} = platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)

    %{credential: credential, network: network, base: "/networks/#{network}", gateway: gateway.id}
  end

  # ── The four calls ────────────────────────────────────────────────────────

  describe "PUT /service-kinds/:name" do
    test "defines a kind, and answers the definition", ctx do
      assert %{
               "name" => "printer",
               "reach" => "gateway",
               "carry" => "socket",
               "port" => 9100,
               "state" => "defined",
               "defined_at" => defined_at,
               "retired_at" => nil
             } =
               answer =
               call!(ctx.credential, :put, "/service-kinds/printer", 200, %{
                 reach: "gateway",
                 carry: "socket",
                 port: 9100
               })

      assert {:ok, _at, 0} = DateTime.from_iso8601(defined_at)

      assert answer |> Map.keys() |> Enum.sort() ==
               ~w(carry defined_at name port reach retired_at state)
    end

    test "carry is none and port is null where neither is said", ctx do
      for reach <- ~w(open owner gateway) do
        assert %{"reach" => ^reach, "carry" => "none", "port" => nil} =
                 call!(ctx.credential, :put, "/service-kinds/k_#{reach}", 200, %{reach: reach})
      end

      # A port said as null is no port, which is how a definition reads back.
      assert %{"carry" => "none", "port" => nil} =
               call!(ctx.credential, :put, "/service-kinds/said", 200, %{
                 reach: "open",
                 port: nil
               })
    end

    test "the definition is the body's: what the address says after ? is not read", ctx do
      # With nothing in the body there is no reach, whatever the query says.
      for query <- ["reach=open", "reach=gateway&carry=socket&port=9100"] do
        assert call!(ctx.credential, :put, "/service-kinds/asked?#{query}", 422, %{}) ==
                 %{"error" => "invalid"}
      end

      assert Repo.all(ServiceKind) == []

      # And beside a body, the body's answers are the definition.
      assert %{"name" => "asked", "reach" => "open", "carry" => "none", "port" => nil} =
               call!(
                 ctx.credential,
                 :put,
                 "/service-kinds/asked?reach=gateway&carry=socket&port=9100",
                 200,
                 %{reach: "open"}
               )

      assert [%ServiceKind{name: "asked", reach: :open, carry: :none, port: nil}] =
               Repo.all(ServiceKind)
    end

    test "the same definition again is the one there is, and records nothing", ctx do
      body = %{reach: "owner", carry: "none", port: 2222}
      first = call!(ctx.credential, :put, "/service-kinds/shell", 200, body)
      [%ServiceKind{updated_at: at}] = Repo.all(ServiceKind)

      assert call!(ctx.credential, :put, "/service-kinds/shell", 200, body) == first
      # Said with nothing where the definition has its defaults, too.
      assert call!(ctx.credential, :put, "/service-kinds/shell", 200, %{
               reach: "owner",
               port: 2222
             }) ==
               first

      assert [%ServiceKind{updated_at: ^at}] = Repo.all(ServiceKind)
    end

    test "a name that is not the form of one is 422 kind_name_invalid", ctx do
      for name <- [
            "Printer",
            "9printer",
            "_printer",
            "pri-nter",
            "pri.nter",
            "pri nter",
            "printér",
            String.duplicate("a", 33),
            "printer\n"
          ] do
        assert call!(
                 ctx.credential,
                 :put,
                 "/service-kinds/#{URI.encode(name, &URI.char_unreserved?/1)}",
                 422,
                 %{
                   reach: "open"
                 }
               ) == %{"error" => "kind_name_invalid"},
               name
      end

      # The longest name there is, and the shortest.
      for name <- [String.duplicate("a", 32), "a", "a_9"] do
        assert %{"name" => ^name} =
                 call!(ctx.credential, :put, "/service-kinds/#{name}", 200, %{reach: "open"})
      end
    end

    test "each of the nine names is 422 kind_name_reserved, whatever is said of it", ctx do
      assert Enum.map(Kinds.names(), &Atom.to_string/1) == @nine

      for name <- @nine, body <- [%{reach: "open"}, %{}, %{reach: "gateway", carry: "socket"}] do
        assert call!(ctx.credential, :put, "/service-kinds/#{name}", 422, body) ==
                 %{"error" => "kind_name_reserved"}
      end

      assert Repo.all(ServiceKind) == []
    end

    test "an answer that is not one of its words is 422 invalid", ctx do
      for body <- [
            %{},
            %{reach: "team"},
            %{reach: nil},
            %{reach: 1},
            %{reach: "Open"},
            %{reach: ["open"]},
            %{reach: "open", carry: "pipe"},
            %{reach: "open", carry: true},
            # Said, it is one of its two words: not null, false or nothing.
            %{reach: "open", carry: nil},
            %{reach: "open", carry: false},
            %{reach: "open", carry: ""},
            %{reach: "open", carry: 0},
            %{reach: "open", carry: ["none"]},
            %{reach: "gateway", carry: nil},
            %{reach: "open", port: 0},
            %{reach: "open", port: 65_536},
            %{reach: "open", port: -1},
            %{reach: "open", port: "9100"},
            %{reach: "open", port: 9100.5}
          ] do
        assert call!(ctx.credential, :put, "/service-kinds/printer", 422, body) ==
                 %{"error" => "invalid"},
               inspect(body)
      end

      assert Repo.all(ServiceKind) == []
    end

    test "a socket without the gateway's reach is 422 carry_needs_gateway", ctx do
      for reach <- ~w(open owner) do
        assert call!(ctx.credential, :put, "/service-kinds/printer", 422, %{
                 reach: reach,
                 carry: "socket"
               }) == %{"error" => "carry_needs_gateway"}
      end

      assert %{"carry" => "socket"} =
               call!(ctx.credential, :put, "/service-kinds/printer", 200, %{
                 reach: "gateway",
                 carry: "socket"
               })
    end

    test "a name defined with other answers is 409 kind_defined, and keeps its own", ctx do
      first =
        call!(ctx.credential, :put, "/service-kinds/printer", 200, %{
          reach: "gateway",
          carry: "socket",
          port: 9100
        })

      for body <- [
            %{reach: "open", carry: "none", port: 9100},
            %{reach: "gateway", carry: "none", port: 9100},
            %{reach: "gateway", carry: "socket", port: 9101},
            %{reach: "gateway", carry: "socket"}
          ] do
        assert call!(ctx.credential, :put, "/service-kinds/printer", 409, body) ==
                 %{"error" => "kind_defined"}
      end

      assert call!(ctx.credential, :get, "/service-kinds/printer", 200) == first
    end

    test "a retired name is 409 kind_retired, with the same answers or others", ctx do
      body = %{reach: "open"}
      call!(ctx.credential, :put, "/service-kinds/printer", 200, body)
      call!(ctx.credential, :delete, "/service-kinds/printer", 200)

      for body <- [body, %{reach: "owner"}] do
        assert call!(ctx.credential, :put, "/service-kinds/printer", 409, body) ==
                 %{"error" => "kind_retired"}
      end
    end

    test "a tenant holds #{ServiceKinds.limit()}, retired ones counted, and the next is 409 kind_limit",
         ctx do
      assert ServiceKinds.limit() == 128

      for n <- 1..127,
          do: call!(ctx.credential, :put, "/service-kinds/k#{n}", 200, %{reach: "open"})

      call!(ctx.credential, :delete, "/service-kinds/k1", 200)
      call!(ctx.credential, :put, "/service-kinds/k128", 200, %{reach: "open"})

      assert call!(ctx.credential, :put, "/service-kinds/k129", 409, %{reach: "open"}) ==
               %{"error" => "kind_limit"}

      # One it holds is still answered, and a retired one still says so.
      assert %{"name" => "k128"} =
               call!(ctx.credential, :put, "/service-kinds/k128", 200, %{reach: "open"})

      assert call!(ctx.credential, :put, "/service-kinds/k1", 409, %{reach: "open"}) ==
               %{"error" => "kind_retired"}

      assert length(call!(ctx.credential, :get, "/service-kinds", 200)["kinds"]) == 128

      # Another tenant's are its own.
      other = credential!()

      assert %{"name" => "k129"} =
               call!(other, :put, "/service-kinds/k129", 200, %{reach: "open"})
    end

    test "under a key it is made once, and a refused one leaves the key free", ctx do
      keyed = fn key, body ->
        call(ctx.credential, :put, "/service-kinds/printer", body, %{"idempotency-key" => key})
      end

      first = keyed.("one", %{reach: "open"})
      assert first.status == 200
      again = keyed.("one", %{reach: "open"})
      assert get_resp_header(again, "idempotency-replayed") == ["true"]
      assert again.resp_body == first.resp_body

      refused = keyed.("two", %{reach: "owner"})
      assert {refused.status, refused.resp_body} == {409, ~s({"error":"kind_defined"})}
      refute Repo.get_by(Key, key: "two")
    end
  end

  describe "GET /service-kinds and /service-kinds/:name" do
    test "lists the tenant's own, oldest first, retired ones marked, and none of the nine", ctx do
      assert call!(ctx.credential, :get, "/service-kinds", 200) == %{"kinds" => []}

      call!(ctx.credential, :put, "/service-kinds/zeta", 200, %{reach: "open"})
      call!(ctx.credential, :put, "/service-kinds/alpha", 200, %{reach: "owner", port: 22})
      call!(ctx.credential, :delete, "/service-kinds/zeta", 200)

      assert %{
               "kinds" => [
                 %{"name" => "zeta", "state" => "retired", "retired_at" => retired_at},
                 %{"name" => "alpha", "state" => "defined", "retired_at" => nil, "port" => 22}
               ]
             } = call!(ctx.credential, :get, "/service-kinds", 200)

      assert is_binary(retired_at)

      # Another tenant has none of them, by list or by name.
      other = credential!()
      assert call!(other, :get, "/service-kinds", 200) == %{"kinds" => []}
      assert call!(other, :get, "/service-kinds/alpha", 404) == %{"error" => "not_found"}
    end

    test "one that is not there is 404: unknown, not a name, or one of the nine", ctx do
      for name <- ["printer", "Printer", "api", "vmrunner", String.duplicate("a", 500)] do
        assert call!(ctx.credential, :get, "/service-kinds/#{name}", 404) ==
                 %{"error" => "not_found"}
      end
    end

    test "a word that is not the form of a name asks no table", ctx do
      asked =
        queries_of("service_kinds", fn ->
          call!(ctx.credential, :get, "/service-kinds/#{String.duplicate("a", 5000)}", 404)
          call!(ctx.credential, :delete, "/service-kinds/Printer", 404)
          call!(ctx.credential, :put, "/service-kinds/Printer", 422, %{reach: "open"})
        end)

      assert asked == 0
    end
  end

  describe "DELETE /service-kinds/:name" do
    test "retires for good: 200 each time, the first time it was retired kept", ctx do
      call!(ctx.credential, :put, "/service-kinds/printer", 200, %{reach: "open"})

      assert %{"state" => "retired", "retired_at" => at, "name" => "printer", "reach" => "open"} =
               retired = call!(ctx.credential, :delete, "/service-kinds/printer", 200)

      assert is_binary(at)
      assert call!(ctx.credential, :delete, "/service-kinds/printer", 200) == retired
      assert call!(ctx.credential, :get, "/service-kinds/printer", 200) == retired
    end

    test "no such kind is 404, another tenant's included", ctx do
      assert call!(ctx.credential, :delete, "/service-kinds/printer", 404) ==
               %{"error" => "not_found"}

      call!(ctx.credential, :put, "/service-kinds/printer", 200, %{reach: "open"})

      assert call!(credential!(), :delete, "/service-kinds/printer", 404) ==
               %{"error" => "not_found"}

      assert %{"state" => "defined"} = call!(ctx.credential, :get, "/service-kinds/printer", 200)
    end

    test "services of the kind stay as they are, approved or waiting, and are still approved and removed",
         ctx do
      define!(ctx, "printer", %{reach: "open"})
      node = machine_node!(ctx.credential, ctx.network)
      approved = put!(ctx, node, 9100, %{kind: "printer", approve: true})
      waiting = put!(ctx, node, 9101, %{kind: "printer"})
      before = for id <- [approved, waiting], do: service(ctx, id)

      call!(ctx.credential, :delete, "/service-kinds/printer", 200)

      assert for(id <- [approved, waiting], do: service(ctx, id)) == before

      assert %{"state" => "approved", "kind" => "printer"} =
               call!(ctx.credential, :put, "#{ctx.base}/services/#{waiting}/approval", 200)

      assert %{"state" => "removed"} =
               call!(ctx.credential, :delete, "#{ctx.base}/services/#{approved}", 200)
    end
  end

  # ── A service of a tenant's kind ──────────────────────────────────────────

  describe "PUT service naming a kind the tenant defined" do
    test "answers the service as any other, with the word as its kind and no new field", ctx do
      define!(ctx, "printer", %{reach: "open"})
      node = machine_node!(ctx.credential, ctx.network)
      path = "#{ctx.base}/nodes/#{node}/services"

      own = call!(ctx.credential, :put, "#{path}/9100", 200, %{kind: "printer"})
      api = call!(ctx.credential, :put, "#{path}/8080", 200, %{kind: "api"})

      assert %{"kind" => "printer", "state" => "declared", "port" => 9100} = own
      assert Enum.sort(Map.keys(own)) == Enum.sort(Map.keys(api))

      # Sent again, it is the same service; and it is read by its word.
      assert call!(ctx.credential, :put, "#{path}/9100", 200, %{kind: "printer"}) == own

      assert [%{"id" => id}] =
               call!(ctx.credential, :get, "#{ctx.base}/services?kind=printer", 200)["services"]

      assert id == own["id"]
    end

    for {reach, carry} <- [
          {"open", "none"},
          {"owner", "none"},
          {"gateway", "none"},
          {"gateway", "socket"}
        ] do
      test "the declared event and the row carry reach #{reach}, carry #{carry}; approve: true approves it",
           ctx do
        {reach, carry} = {unquote(reach), unquote(carry)}
        define!(ctx, "printer", %{reach: reach, carry: carry})
        node = machine_node!(ctx.credential, ctx.network)

        id = put!(ctx, node, 9100, %{kind: "printer", approve: true})

        assert %NodeService{kind: "printer", reach: ^reach, carry: ^carry, status: :approved} =
                 Repo.get!(NodeService, id)

        assert [
                 %{"kind" => "printer", "reach" => ^reach, "carry" => ^carry, "port" => 9100},
                 %{"reason" => "approved through the control API"}
               ] = events(id)

        # The node is told to hand it to a socket only where the kind says so.
        assert forwardable?(node, id) == (carry == "socket")
      end
    end

    test "what belongs to other kinds is 422 invalid: a destination, an install, a door's word",
         ctx do
      define!(ctx, "printer", %{reach: "open"})
      node = machine_node!(ctx.credential, ctx.network)

      for extra <- [
            %{destination: "10.0.0.5:5432"},
            %{desk_machine_id: UUIDv7.generate()},
            %{approve: "desk_door"},
            %{approve: "yes"},
            %{rekind: "true"}
          ] do
        assert put(ctx, node, 9100, Map.put(extra, :kind, "printer")) ==
                 {422, %{"error" => "invalid"}},
               inspect(extra)
      end

      assert Repo.all(NodeService |> where([s], s.node_id == ^node)) == []

      # Said as what they are when absent, they are no refusal.
      assert {200, %{"state" => "declared"}} =
               put(ctx, node, 9100, %{kind: "printer", rekind: false, approve: false})

      # Nor is `rekind` on a port that holds nothing, as for one of the nine.
      assert {200, %{"state" => "declared", "kind" => "printer"}} =
               put(ctx, node, 9101, %{kind: "printer", rekind: true})

      assert {200, %{"state" => "declared", "kind" => "api"}} =
               put(ctx, node, 9102, %{kind: "api", rekind: true})
    end

    test "a word the tenant has not defined is 422 invalid, another tenant's included", ctx do
      other = credential!()
      call!(other, :put, "/service-kinds/theirs", 200, %{reach: "open"})
      node = machine_node!(ctx.credential, ctx.network)

      for word <- ["theirs", "printer", "Printer", "", String.duplicate("a", 10_000), 7, nil] do
        assert put(ctx, node, 9100, %{kind: word}) == {422, %{"error" => "invalid"}}
      end
    end

    test "a word that is not the form of a name asks no table", ctx do
      node = machine_node!(ctx.credential, ctx.network)

      asked =
        queries_of("service_kinds", fn ->
          for word <- ["Printer", String.duplicate("a", 10_000), "pri nter"],
              do: put(ctx, node, 9100, %{kind: word})
        end)

      assert asked == 0
      # One that is the form of a name is looked up, once.
      assert queries_of("service_kinds", fn -> put(ctx, node, 9100, %{kind: "printer"}) end) == 1
    end

    test "where the kind names its port, any other is 422 kind_port", ctx do
      define!(ctx, "printer", %{reach: "open", port: 9100})
      node = machine_node!(ctx.credential, ctx.network)

      assert put(ctx, node, 9101, %{kind: "printer"}) == {422, %{"error" => "kind_port"}}

      assert put(ctx, node, 9101, %{kind: "printer", approve: true}) ==
               {422, %{"error" => "kind_port"}}

      assert {200, %{"port" => 9100}} = put(ctx, node, 9100, %{kind: "printer"})
      assert [%NodeService{port: 9100}] = Repo.all(where(NodeService, [s], s.node_id == ^node))
    end

    test "a retired kind takes no new service, and one that stands is answered as it is", ctx do
      define!(ctx, "printer", %{reach: "open"})
      node = machine_node!(ctx.credential, ctx.network)
      approved = put!(ctx, node, 9100, %{kind: "printer", approve: true})
      waiting = put!(ctx, node, 9101, %{kind: "printer"})
      withdrawn = put!(ctx, node, 9102, %{kind: "printer", approve: true})
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{withdrawn}", 200)

      call!(ctx.credential, :delete, "/service-kinds/printer", 200)

      # A new one, on this node or another.
      assert put(ctx, node, 9103, %{kind: "printer"}) == {409, %{"error" => "kind_retired"}}

      assert put(ctx, machine_node!(ctx.credential, ctx.network), 9100, %{
               kind: "printer",
               approve: true
             }) ==
               {409, %{"error" => "kind_retired"}}

      # One that stands, approved or waiting, with or without the approval asked again.
      assert {200, %{"id" => ^approved, "state" => "approved"}} =
               put(ctx, node, 9100, %{kind: "printer"})

      assert {200, %{"id" => ^waiting, "state" => "declared"}} =
               put(ctx, node, 9101, %{kind: "printer"})

      assert {200, %{"id" => ^waiting, "state" => "approved"}} =
               put(ctx, node, 9101, %{kind: "printer", approve: true})

      # A withdrawn one is not entered again.
      assert put(ctx, node, 9102, %{kind: "printer"}) == {409, %{"error" => "kind_retired"}}
      assert %NodeService{status: :removed} = Repo.get!(NodeService, withdrawn)
      assert length(events(withdrawn)) == 3
    end

    test "a heartbeat that advertises the word is 422 kind_refused, as before", ctx do
      define!(ctx, "printer", %{reach: "open"})
      node = machine_node!(ctx.credential, ctx.network)
      body = %{version: "0.4.1", services: [%{kind: "printer", port: 9100}]}

      conn = beat(ctx.network, node, node_credential!(node), body)

      assert {conn.status, Jason.decode!(conn.resp_body)["error"]} == {422, "kind_refused"}
      assert Repo.all(where(NodeService, [s], s.node_id == ^node)) == []
    end
  end

  # ── Where a tenant's kind may be declared ─────────────────────────────────

  describe "where a tenant's kind may be declared" do
    # The kind among the nine with the same reach, and the owners its row of
    # `Sixnet.Overlay.Kinds`' table lets declare it. A kind the gateway alone
    # reaches goes where a tenant's own runner's door does: on a server the
    # network owns that is no computer's.
    @twins %{"open" => :api, "owner" => :ssh, "gateway" => :vmrunner}

    @allowed %{
      "open" => %{machine: 200, computers_machine: 200, person: 200, runtime: 200},
      "owner" => %{machine: 200, computers_machine: 200, person: 200, runtime: 422},
      "gateway" => %{machine: 200, computers_machine: 422, person: 422, runtime: 422}
    }

    test "the table of this test is the twin's row of the kinds' table" do
      owners = %{machine: :machine, computers_machine: :machine, person: :user, runtime: :runtime}

      for {reach, twin} <- @twins, {where, status} <- @allowed[reach] do
        by_the_table = if twin in Kinds.declared_by(owners[where]), do: 200, else: 422

        # The one cell the table does not say: a runner's door is never on a
        # computer's own machine (`Sixnet.Overlay.Services`).
        expected =
          if {reach, where} == {"gateway", :computers_machine}, do: 422, else: by_the_table

        assert status == expected, "#{reach} on #{where}"
      end

      for {reach, twin} <- @twins do
        assert ServiceKind.twin(%ServiceKind{reach: String.to_existing_atom(reach)}) == twin
      end
    end

    for {reach, cells} <- @allowed, {where, status} <- cells, approve <- [false, true] do
      test "reach #{reach} on #{where}#{if approve, do: ", approved in the same call"}: #{status}",
           ctx do
        {reach, where, status, approve} =
          {unquote(reach), unquote(where), unquote(status), unquote(approve)}

        define!(ctx, "printer", %{reach: reach})
        node = node_of(ctx, where)
        body = asking(approve)

        case status do
          200 ->
            state = left(approve)
            assert {200, %{"kind" => "printer", "state" => ^state}} = put(ctx, node, 9100, body)

          422 ->
            assert put(ctx, node, 9100, body) == {422, %{"error" => "kind_not_allowed"}}
            assert Repo.all(where(NodeService, [s], s.node_id == ^node)) == []
        end

        # Its twin, where a client may put the twin at all, answers the same.
        twin = Atom.to_string(@twins[reach])

        if twin != "vmrunner" do
          assert {^status, _body} = put(ctx, node, 9200, Map.put(body, :kind, twin))
        end
      end
    end

    test "the gateway's node is no tenant's: 404 for every reach, as for any kind", ctx do
      for reach <- ~w(open owner gateway) do
        define!(ctx, "k_#{reach}", %{reach: reach})

        assert put(ctx, ctx.gateway, 9100, %{kind: "k_#{reach}"}) ==
                 {404, %{"error" => "not_found"}}
      end

      assert put(ctx, ctx.gateway, 9100, %{kind: "api"}) == {404, %{"error" => "not_found"}}
    end

    test "a node the tenant has in another of its networks only is 404, and one it let go is refused",
         ctx do
      define!(ctx, "printer", %{reach: "open"})
      elsewhere = network!(ctx.credential)
      node = machine_node!(ctx.credential, elsewhere)

      assert put(ctx, node, 9100, %{kind: "printer"}) == {404, %{"error" => "not_found"}}

      gone = machine_node!(ctx.credential, ctx.network)
      call!(ctx.credential, :delete, "#{ctx.base}/nodes/#{gone}", 200)

      assert put(ctx, gone, 9100, %{kind: "printer"}) == {409, %{"error" => "node_not_active"}}
      assert put(ctx, gone, 9100, %{kind: "api"}) == {409, %{"error" => "node_not_active"}}
    end
  end

  # ── A withdrawn service of a tenant's kind ────────────────────────────────

  describe "the port of a withdrawn service of a tenant's kind" do
    for {reach, twin} <- [{"open", "api"}, {"owner", "ssh"}] do
      test "reach #{reach}: its page and the Allow keep it for that kind, where a withdrawn #{twin} is offered again",
           ctx do
        {reach, twin} = {unquote(reach), unquote(twin)}
        define!(ctx, "printer", %{reach: reach})
        person = member!(ctx.credential, ctx.network)
        as_person = acting(person)
        from = node!(ctx.network, %{user_id: person})

        answers =
          for kind <- ["printer", twin], into: %{} do
            node = node!(ctx.network, %{user_id: person})
            id = put!(ctx, node, 9100, %{kind: kind, approve: true})
            call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
            refusal = refusal!(ctx, from, node, 9100)

            page =
              call!(ctx.credential, :get, "#{ctx.base}/refusals/#{refusal}", 200, %{}, as_person)

            allow =
              ctx.credential
              |> call(
                :post,
                "#{ctx.base}/refusals/#{refusal}/allow",
                %{kind: twin, reach: "all_my_machines"},
                as_person
              )
              |> short()

            {kind, %{page: page["kinds"], withdrawn: page["withdrawn"]["kind"], allow: allow}}
          end

        own = answers["printer"]
        assert own.page == []
        assert own.withdrawn == "printer"
        assert own.allow == {409, "port_taken", "printer", true}

        # The twin, withdrawn: the page offers a kind, the Allow brings it back.
        its_twin = answers[twin]
        assert twin in its_twin.page
        assert {200, nil, nil, nil} = its_twin.allow
      end
    end

    test "an Allow names one of the nine: a tenant's own word is 422 invalid, wherever it is asked",
         ctx do
      define!(ctx, "printer", %{reach: "open"})
      person = member!(ctx.credential, ctx.network)
      as_person = acting(person)
      from = node!(ctx.network, %{user_id: person})
      node = node!(ctx.network, %{user_id: person})

      # On a port that holds nothing, and on one whose `printer` was removed.
      id = put!(ctx, node, 9101, %{kind: "printer", approve: true})
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)

      for port <- [9100, 9101] do
        refusal = refusal!(ctx, from, node, port)
        allow = "#{ctx.base}/refusals/#{refusal}/allow"

        for reach <- ~w(all_my_machines this_machine), word <- ~w(printer never_defined) do
          assert call!(ctx.credential, :post, allow, 422, %{kind: word, reach: reach}, as_person) ==
                   %{"error" => "invalid"},
                 "#{port} #{word} #{reach}"
        end
      end

      # Nothing was declared by any of them, and the free port takes an `api` by an Allow.
      assert [%NodeService{id: ^id, kind: "printer", status: :removed}] =
               Repo.all(NodeService |> where([s], s.node_id == ^node))

      refusal = refusal!(ctx, from, node, 9100)

      assert {200, nil, nil, nil} =
               ctx.credential
               |> call(
                 :post,
                 "#{ctx.base}/refusals/#{refusal}/allow",
                 %{kind: "api", reach: "all_my_machines"},
                 as_person
               )
               |> short()
    end

    # Each of the nine put on the port of a withdrawn `printer`, without the
    # word that lets a withdrawn service become another kind and with it, and
    # the same on the port of a withdrawn `api` of the same node. A port is
    # used once, so each put finds the withdrawn service as it was left.
    for reach <- ~w(open owner gateway), retired? <- [false, true] do
      @tag reach: reach, retired: retired?
      test "reach #{reach}#{if retired?, do: ", retired"}: without rekind it is kept for that kind, and with it another kind takes it as it takes a withdrawn api's",
           %{reach: reach, retired: retired?} = ctx do
        define!(ctx, "printer", %{reach: reach})
        node = machine_node!(ctx.credential, ctx.network)

        withdrawn =
          for {other, at} <- Enum.with_index(@nine), kind <- ["printer", "api"], into: %{} do
            port = 9200 + 2 * at + if(kind == "api", do: 1, else: 0)
            id = put!(ctx, node, port, %{kind: kind, approve: true})
            call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
            {{other, kind}, {port, id}}
          end

        if retired?, do: call!(ctx.credential, :delete, "/service-kinds/printer", 200)

        for other <- @nine do
          {port, id} = withdrawn[{other, "printer"}]
          {beside, _id} = withdrawn[{other, "api"}]

          # Without the word: kept, whatever is put. What a client never puts
          # is refused before the port is read, as it is on a free port.
          kept = short(put(ctx, node, port, %{kind: other}))

          assert kept == {409, "port_taken", "printer", true} or
                   (elem(kept, 0) != 200 and
                      kept == short(put(ctx, node, 9300 + port, %{kind: other}))),
                 "#{other}: #{inspect(kept)}"

          assert %NodeService{kind: "printer", status: :removed, reach: ^reach} =
                   Repo.get!(NodeService, id)

          # With it: as the same put on the port of a withdrawn `api`.
          taken = put(ctx, node, port, %{kind: other, rekind: true})

          if other != "api" do
            assert short(taken) ==
                     ctx
                     |> put(node, beside, %{kind: other, rekind: true})
                     |> short()
                     |> in_the_word_of("printer"),
                   other
          end

          case taken do
            {200, body} ->
              # The same service, of the new kind, with no answer of the old.
              assert %{"id" => ^id, "kind" => ^other, "state" => "declared"} = body

              assert %NodeService{status: :declared, reach: nil, carry: nil} =
                       Repo.get!(NodeService, id)

              declared = List.last(events(id))
              assert %{"kind" => ^other, "rekinded_from" => "printer"} = declared
              refute Map.has_key?(declared, "reach") or Map.has_key?(declared, "carry")

            {_refused, _body} ->
              assert %NodeService{kind: "printer", status: :removed, reach: ^reach} =
                       Repo.get!(NodeService, id)
          end
        end

        # A machine's node takes an `api` and an `ssh`, so the port was taken.
        for other <- ~w(api ssh) do
          {_port, id} = withdrawn[{other, "printer"}]
          assert %NodeService{status: :declared} = Repo.get!(NodeService, id)
          assert service(ctx, id)["kind"] == other
        end

        # And put as itself: again while it is defined, never once retired.
        {port, _id} = withdrawn[{"gateway", "printer"}]

        assert short(put(ctx, node, port, %{kind: "printer"})) ==
                 if(retired?,
                   do: {409, "kind_retired", nil, nil},
                   else: {200, nil, nil, nil}
                 )
      end
    end

    test "a retired kind's port is not kept for good: rekind takes it, and the service is the same one",
         ctx do
      define!(ctx, "oldkind", %{reach: "open"})
      node = machine_node!(ctx.credential, ctx.network)
      id = put!(ctx, node, 9100, %{kind: "oldkind", approve: true})
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      call!(ctx.credential, :delete, "/service-kinds/oldkind", 200)

      assert put(ctx, node, 9100, %{kind: "oldkind"}) == {409, %{"error" => "kind_retired"}}

      assert put(ctx, node, 9100, %{kind: "api"}) ==
               {409, %{"error" => "port_taken", "kind" => "oldkind", "withdrawn" => true}}

      assert {200, %{"id" => ^id, "kind" => "api", "state" => "approved"}} =
               put(ctx, node, 9100, %{kind: "api", rekind: true, approve: true})

      # From here it is an `api` as any other: removed, and put again.
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      assert {200, %{"id" => ^id, "kind" => "api"}} = put(ctx, node, 9100, %{kind: "api"})
    end

    test "a live one keeps its port, whatever the put says", ctx do
      define!(ctx, "printer", %{reach: "open"})
      node = machine_node!(ctx.credential, ctx.network)
      id = put!(ctx, node, 9100, %{kind: "printer", approve: true})

      for body <- [%{kind: "api"}, %{kind: "api", rekind: true}, %{kind: "ssh", rekind: true}] do
        assert put(ctx, node, 9100, body) ==
                 {409, %{"error" => "port_taken", "kind" => "printer", "destination" => nil}}
      end

      assert %NodeService{kind: "printer", status: :approved, reach: "open"} =
               Repo.get!(NodeService, id)
    end

    test "put again as itself, it is entered again on its own history and waits for approval",
         ctx do
      for reach <- ~w(open owner gateway) do
        define!(ctx, "k_#{reach}", %{reach: reach})
        node = machine_node!(ctx.credential, ctx.network)
        id = put!(ctx, node, 9100, %{kind: "k_#{reach}", approve: true})
        call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)

        assert {200, %{"id" => ^id, "state" => "declared", "kind" => "k_" <> ^reach}} =
                 put(ctx, node, 9100, %{kind: "k_#{reach}"})

        assert [
                 %{"reach" => ^reach},
                 _approved,
                 _removed,
                 %{"reach" => ^reach, "carry" => "none"}
               ] =
                 events(id)
      end
    end

    test "as another of the tenant's kinds it is 409 port_taken, live or withdrawn, until the put says rekind",
         ctx do
      define!(ctx, "printer", %{reach: "open"})
      define!(ctx, "scanner", %{reach: "gateway", carry: "socket"})
      node = machine_node!(ctx.credential, ctx.network)
      id = put!(ctx, node, 9100, %{kind: "printer", approve: true})

      for body <- [%{kind: "scanner"}, %{kind: "scanner", rekind: true}] do
        assert put(ctx, node, 9100, body) ==
                 {409, %{"error" => "port_taken", "kind" => "printer", "destination" => nil}}
      end

      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)

      assert put(ctx, node, 9100, %{kind: "scanner"}) ==
               {409, %{"error" => "port_taken", "kind" => "printer", "withdrawn" => true}}

      # With the word: the same service, of the new kind and with its answers.
      assert {200, %{"id" => ^id, "kind" => "scanner", "state" => "declared"}} =
               put(ctx, node, 9100, %{kind: "scanner", rekind: true})

      assert %NodeService{kind: "scanner", reach: "gateway", carry: "socket"} =
               Repo.get!(NodeService, id)

      assert %{"rekinded_from" => "printer", "reach" => "gateway", "carry" => "socket"} =
               List.last(events(id))
    end

    # A tenant's kind put with `rekind` on the port of a withdrawn service of
    # each kind a client may put on this node, and of another of its own.
    for reach <- ~w(open owner gateway) do
      @tag reach: reach
      test "reach #{reach}: put with rekind, it takes the port of a withdrawn service as one of the nine does",
           %{reach: reach} = ctx do
        define!(ctx, "printer", %{reach: reach})
        define!(ctx, "plotter", %{reach: "open"})
        node = machine_node!(ctx.credential, ctx.network)

        taken =
          for {held, at} <- Enum.with_index(@nine ++ ["plotter"]),
              {200, %{"id" => id}} <- [put(ctx, node, 9400 + at, %{kind: held, approve: true})] do
            call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)

            assert put(ctx, node, 9400 + at, %{kind: "printer"}) ==
                     {409, %{"error" => "port_taken", "kind" => held, "withdrawn" => true}}

            assert {200, %{"id" => ^id, "kind" => "printer", "state" => "approved"}} =
                     put(ctx, node, 9400 + at, %{kind: "printer", rekind: true, approve: true})

            assert %NodeService{kind: "printer", reach: ^reach, carry: "none", destination: nil} =
                     Repo.get!(NodeService, id)

            assert %{"rekinded_from" => ^held, "reach" => ^reach} =
                     Enum.at(events(id), -2)

            held
          end

        # The kinds a client puts on a machine's node, and the tenant's own.
        assert "api" in taken and "ssh" in taken and "plotter" in taken, inspect(taken)
        refute Enum.any?(~w(gateway vmrunner site_runtime), &(&1 in taken))
      end
    end

    test "a retired kind takes no port with rekind either", ctx do
      define!(ctx, "printer", %{reach: "open"})
      node = machine_node!(ctx.credential, ctx.network)
      id = put!(ctx, node, 9100, %{kind: "api", approve: true})
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      call!(ctx.credential, :delete, "/service-kinds/printer", 200)

      for body <- [%{kind: "printer"}, %{kind: "printer", rekind: true}] do
        assert {409, %{"error" => error}} = put(ctx, node, 9100, body)
        assert error in ~w(kind_retired port_taken), inspect(body)
      end

      assert put(ctx, node, 9100, %{kind: "printer", rekind: true}) ==
               {409, %{"error" => "kind_retired"}}

      assert %NodeService{kind: :api, status: :removed} = Repo.get!(NodeService, id)
    end
  end

  # ── Helpers ───────────────────────────────────────────────────────────────

  defp define!(ctx, name, body),
    do: call!(ctx.credential, :put, "/service-kinds/#{name}", 200, body)

  defp put(ctx, node, port, body) do
    conn = call(ctx.credential, :put, "#{ctx.base}/nodes/#{node}/services/#{port}", body)
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  # The body of a `PUT service` for `printer`, alone or approved in the same
  # call, and the state each leaves it in.
  defp asking(true), do: %{kind: "printer", approve: true}
  defp asking(false), do: %{kind: "printer"}
  defp left(true), do: "approved"
  defp left(false), do: "declared"

  defp put!(ctx, node, port, body) do
    {200, %{"id" => id}} = put(ctx, node, port, body)
    id
  end

  # What a port answers that holds a withdrawn service of this word, from what
  # one that holds a withdrawn `api` answered.
  defp in_the_word_of({409, "port_taken", "api", true}, word), do: {409, "port_taken", word, true}
  defp in_the_word_of(answer, _word), do: answer

  # A reply as its status, error, the kind it names and whether it says withdrawn.
  defp short(%Plug.Conn{} = conn), do: short({conn.status, Jason.decode!(conn.resp_body)})

  defp short({status, body}),
    do: {status, body["error"], if(body["error"], do: body["kind"]), body["withdrawn"]}

  defp service(ctx, id), do: call!(ctx.credential, :get, "#{ctx.base}/services/#{id}", 200)

  defp events(id) do
    Repo.all(
      from(e in NodeServiceEvent,
        where: e.node_service_id == ^id,
        order_by: e.seq,
        select: e.payload
      )
    )
  end

  defp node_of(ctx, :machine), do: machine_node!(ctx.credential, ctx.network)

  defp node_of(ctx, :person),
    do: node!(ctx.network, %{user_id: member!(ctx.credential, ctx.network)})

  defp node_of(ctx, :runtime) do
    id = UUIDv7.generate()

    call!(ctx.credential, :put, "#{ctx.base}/subjects/#{id}", 200, %{
      kind: "runtime",
      label: "run"
    })

    node!(ctx.network, %{case_runtime_id: id})
  end

  # A machine that is a computer's own, as a runner's guest is.
  defp node_of(ctx, :computers_machine) do
    [computer, machine] = [UUIDv7.generate(), UUIDv7.generate()]
    subjects = "#{ctx.base}/subjects"

    call!(ctx.credential, :put, "#{subjects}/#{computer}", 200, %{
      kind: "computer",
      label: "guest",
      runner: "test-runner"
    })

    call!(ctx.credential, :put, "#{subjects}/#{machine}", 200, %{
      kind: "machine",
      label: "guest",
      computer_id: computer
    })

    computer_node!(ctx.network, machine, computer).node.id
  end

  defp refusal!(ctx, from, to, port) do
    place = fn node ->
      NodeGrant
      |> Repo.get_by!(node_id: node, organization_id: ctx.network)
      |> Repo.preload(:organization)
    end

    reach_refusal_fixture(Repo.get!(Node, to), place.(from), place.(to), port: port).id
  end

  defp forwardable?(node, service) do
    assert :ok = perform_job(RenderWorker, %{"node_id" => node})

    Repo.one!(
      from(c in NodeConfigRevision,
        where: c.node_id == ^node,
        order_by: [desc: c.revision],
        limit: 1,
        select: c.rendered
      )
    )
    |> Map.fetch!("services")
    |> Enum.find(&(&1["id"] == service))
    |> Map.get("forwardable", false)
  end

  # How many statements that read or write `table` the calling process made.
  defp queries_of(table, fun) do
    name = {__MODULE__, make_ref()}
    test = self()

    :telemetry.attach(
      name,
      [:sixnet, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test and metadata.query =~ table, do: send(test, {:asked, name})
      end,
      nil
    )

    fun.()
    :telemetry.detach(name)
    count(name, 0)
  end

  defp count(name, n) do
    receive do
      {:asked, ^name} -> count(name, n + 1)
    after
      0 -> n
    end
  end
end
