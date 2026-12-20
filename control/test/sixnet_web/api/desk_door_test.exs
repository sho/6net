defmodule SixnetWeb.Api.DeskDoorTest do
  @moduledoc """
  What a Desk's door says about itself when it is declared over the control
  API: the install it is, that it may take a withdrawn port, and that it is
  approved at once.
  """

  use SixnetWeb.ConnCase, async: true

  import Ecto.Query, only: [where: 2]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    person = member!(credential, network)

    %{
      credential: credential,
      network: network,
      base: "/networks/#{network}",
      person: person,
      node: node!(network, %{user_id: person}),
      install: UUIDv7.generate()
    }
  end

  defp declare(ctx, port, body, status \\ 200, headers \\ %{}) do
    path = "#{ctx.base}/nodes/#{ctx.node}/services/#{port}"
    call!(ctx.credential, :put, path, status, body, headers)
  end

  defp door(ctx, extra \\ %{}) do
    Map.merge(
      %{kind: "desk", desk_machine_id: ctx.install, rekind: true, approve: "desk_door"},
      extra
    )
  end

  defp remove!(ctx, id), do: call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)

  defp listed(ctx, filters) do
    path = "#{ctx.base}/services?#{URI.encode_query(filters)}"
    for service <- call!(ctx.credential, :get, path, 200)["services"], do: service["id"]
  end

  defp events(id) do
    NodeServiceEvent
    |> Repo.all_by(node_service_id: id)
    |> Enum.sort_by(& &1.seq)
    |> Enum.map(&{&1.kind, &1.payload})
  end

  defp count, do: Repo.aggregate(NodeServiceEvent, :count)

  test "a door is declared, approved and named in one call", ctx do
    %{install: install} = ctx
    sibling = node!(ctx.network, %{user_id: ctx.person})

    assert %{
             "id" => id,
             "kind" => "desk",
             "port" => 7443,
             "state" => "approved",
             "approved_at" => at,
             "desk_machine_id" => ^install
           } = made = declare(ctx, 7443, door(ctx))

    assert is_binary(at)

    assert [
             {"declared", %{"desk_machine_id" => ^install}},
             {"approved", %{"reason" => "a desk door, approved for its owner"}}
           ] = events(id)

    # Approval is the real one: the person's other machines now reach it.
    assert %ReachGrant{basis: :same_owner, status: :active} =
             Repo.get_by!(ReachGrant, grantee_node_id: sibling, service_id: id)

    assert call!(ctx.credential, :get, "#{ctx.base}/services/#{id}", 200) == made
    assert Repo.get!(NodeService, id).desk_machine_id == install

    before = count()
    assert declare(ctx, 7443, door(ctx)) == made
    assert count() == before
  end

  test "approve takes true for any kind a client may declare, with its reason", ctx do
    assert %{"id" => id, "state" => "approved", "desk_machine_id" => nil} =
             declare(ctx, 22, %{kind: "ssh", approve: true, reason: "bound host"})

    assert {"approved", %{"reason" => "bound host"}} = List.last(events(id))

    # One that was waiting is approved, and without the word one still waits.
    for body <- [%{kind: "api"}, %{kind: "api", approve: false, rekind: false}],
        do: assert(%{"state" => "declared"} = declare(ctx, 8080, body))

    assert %{"state" => "approved"} = declare(ctx, 8080, %{kind: "api", approve: true})
  end

  test "another install's claim moves a live door to it", ctx do
    %{"id" => id} = declare(ctx, 7443, door(ctx))
    other = UUIDv7.generate()

    assert %{"id" => ^id, "state" => "approved", "desk_machine_id" => ^other} =
             declare(ctx, 7443, door(ctx, %{desk_machine_id: other}))

    # Naming none says nothing of whose it is.
    assert %{"id" => ^id, "state" => "approved", "desk_machine_id" => ^other} =
             declare(ctx, 7443, %{kind: "desk"})

    # Without the approval it waits again.
    assert %{"state" => "declared", "desk_machine_id" => install} =
             declare(ctx, 7443, %{kind: "desk", desk_machine_id: ctx.install})

    assert install == ctx.install
  end

  test "a withdrawn port becomes a door only when asked, and a live one never", ctx do
    %{"id" => id} = declare(ctx, 7443, %{kind: "api", approve: true})

    assert %{"error" => "port_taken", "kind" => "api"} = declare(ctx, 7443, door(ctx), 409)
    remove!(ctx, id)

    for rekind <- [%{}, %{rekind: nil}, %{rekind: false}] do
      assert %{"error" => "port_taken", "kind" => "api", "withdrawn" => true} =
               declare(ctx, 7443, Map.merge(Map.delete(door(ctx), :rekind), rekind), 409)
    end

    assert %{"id" => ^id, "kind" => "desk", "state" => "approved"} =
             declare(ctx, 7443, door(ctx))

    assert [{"declared", %{"rekinded_from" => "api"}}, {"approved", _}] =
             Enum.take(events(id), -2)
  end

  test "under a key is done once, and a refusal leaves the key free", ctx do
    key = %{"idempotency-key" => "door"}
    %{"id" => id} = declare(ctx, 7443, %{kind: "api"})
    assert %{"error" => "port_taken"} = declare(ctx, 7443, door(ctx), 409, key)
    refute Repo.get_by(Key, key: "door")

    remove!(ctx, id)
    made = declare(ctx, 7443, door(ctx), 200, key)
    remove!(ctx, id)
    before = count()
    assert declare(ctx, 7443, door(ctx), 200, key) == made
    assert count() == before
    assert %{status: :removed} = Repo.get!(NodeService, id)
  end

  test "what cannot be read is refused and declares nothing", ctx do
    for extra <- [
          %{desk_machine_id: "x"},
          %{desk_machine_id: ""},
          %{desk_machine_id: "sixteen-bytes-ok"},
          %{desk_machine_id: 7},
          %{rekind: "listener"},
          %{rekind: 1},
          %{approve: "yes"},
          %{approve: 1},
          # The word is for a desk.
          %{kind: "ssh", desk_machine_id: nil}
        ] do
      assert declare(ctx, 7443, door(ctx, extra), 422) == %{"error" => "invalid"}
    end

    assert listed(ctx, %{}) == []
  end

  describe "an install named on anything but a desk" do
    # `db` and `preview` forward to a destination. Taken for a claim, the
    # install would move it with the paths to the service still open.
    setup ctx do
      machine = machine_node!(ctx.credential, ctx.network)
      # A preview is a runtime's and no machine's.
      runtime = UUIDv7.generate()
      made = %{kind: "runtime", label: "run"}
      call!(ctx.credential, :put, "#{ctx.base}/subjects/#{runtime}", 200, made)
      preview = node!(ctx.network, %{case_runtime_id: runtime})

      live =
        for {node, kind, port, destination} <- [
              {machine, "db", 5432, "10.0.0.5:5432"},
              {preview, "preview", 3000, "127.0.0.1:3000"},
              {machine, "ssh", 22, nil},
              {machine, "api", 8080, nil}
            ] do
          body = %{kind: kind, destination: destination, approve: true}
          %{"id" => id, "state" => "approved"} = declare(%{ctx | node: node}, port, body)
          path = %{node_id: ctx.node, service_id: id, expires_at: in_an_hour()}
          %{"id" => reach} = call!(ctx.credential, :post, "#{ctx.base}/reach", 201, path)

          %{
            id: id,
            node: node,
            reach: reach,
            kind: kind,
            port: port,
            destination: destination
          }
        end

      Map.put(ctx, :live, live)
    end

    defp elsewhere(%{destination: nil}), do: nil
    defp elsewhere(_service), do: "10.9.9.9:9999"

    defp unchanged!(live, before) do
      assert count() == before

      for %{id: id, reach: reach, destination: destination} <- live do
        assert %NodeService{status: :approved, destination: ^destination, desk_machine_id: nil} =
                 Repo.get!(NodeService, id)

        assert Repo.get!(ReachGrant, reach).status == :active
      end
    end

    test "is refused, and leaves a live service and its paths as they are", ctx do
      before = count()

      for service <- ctx.live,
          to <- Enum.uniq([service.destination, elsewhere(service)]),
          more <- [%{}, %{approve: true}, %{rekind: true, approve: true}] do
        at = %{ctx | node: service.node}

        body =
          Map.merge(%{kind: service.kind, destination: to, desk_machine_id: ctx.install}, more)

        assert declare(at, service.port, body, 422) == %{"error" => "invalid"}
        # Nor is a fresh port taken with one.
        assert declare(at, service.port + 1, body, 422) == %{"error" => "invalid"}
      end

      # Without it, another destination is still a taken port.
      for %{destination: "" <> _} = service <- ctx.live do
        body = %{kind: service.kind, destination: elsewhere(service), approve: true}

        assert %{"error" => "port_taken"} =
                 declare(%{ctx | node: service.node}, service.port, body, 409)
      end

      unchanged!(ctx.live, before)
    end

    test "is no claim to the writer either", ctx do
      before = count()
      actor = Actor.system(:test, network_id: ctx.network)

      for %{id: id} = service <- ctx.live, opts <- [[], [rekind: :listener]] do
        attrs = %{
          organization_id: ctx.network,
          kind: String.to_existing_atom(service.kind),
          port: service.port,
          destination: elsewhere(service),
          desk_machine_id: ctx.install
        }

        assert {:ok, %NodeService{id: ^id, status: :approved}} =
                 Services.declare_or_reenter(
                   actor,
                   Repo.get!(Node, service.node),
                   attrs,
                   opts
                 )
      end

      unchanged!(ctx.live, before)
    end
  end

  test "services are found by install, node and kind", ctx do
    other = %{ctx | node: node!(ctx.network, %{user_id: ctx.person}), install: UUIDv7.generate()}
    %{"id" => one} = declare(ctx, 7443, door(ctx))
    %{"id" => two} = declare(other, 7443, door(other))
    %{"id" => ssh} = declare(ctx, 22, %{kind: "ssh"})

    assert listed(ctx, desk_machine_id: ctx.install) == [one]
    assert listed(ctx, desk_machine_id: other.install, kind: "desk") == [two]
    assert listed(ctx, desk_machine_id: other.install, node_id: ctx.node) == []
    assert Enum.sort(listed(ctx, node_id: ctx.node)) == Enum.sort([one, ssh])
    assert Enum.sort(listed(ctx, kind: "desk")) == Enum.sort([one, two])
    # An install nobody named is not the one that declared the rest.
    assert listed(ctx, desk_machine_id: "") == []
  end

  describe "the kinds the server places" do
    test "are not declared, approved or taken by asking", ctx do
      ctx = %{ctx | node: machine_node!(ctx.credential, ctx.network)}
      before = count()
      not_allowed = %{"error" => "kind_not_allowed"}

      for kind <- ["site_runtime", "vmrunner", "gateway"],
          asked <- [%{}, %{rekind: true}, %{approve: true}, %{rekind: true, approve: true}] do
        assert declare(ctx, 7470, Map.put(asked, :kind, kind), 422) == not_allowed
      end

      assert count() == before

      # Nor does a withdrawn service become one.
      %{"id" => id} = declare(ctx, 7470, %{kind: "api"})
      remove!(ctx, id)

      for kind <- ["site_runtime", "vmrunner", "gateway"] do
        body = %{kind: kind, rekind: true, approve: true}
        assert declare(ctx, 7470, body, 422) == not_allowed
      end

      assert %NodeService{kind: :api, status: :removed} = Repo.get!(NodeService, id)
    end

    test "a Sites service keeps its port, live and withdrawn", ctx do
      place_gateway!(ctx.credential, ctx.network)
      %{node: %{id: node}} = site_computer!(ctx.credential, ctx.network)
      ctx = %{ctx | node: node}
      %{"id" => id} = call!(ctx.credential, :put, "#{ctx.base}/site-runtime", 200)

      for _live_then_withdrawn <- 1..2 do
        before = count()

        for body <- [door(ctx), %{kind: "api", rekind: true, approve: true}] do
          assert %{"error" => "port_taken", "kind" => "site_runtime"} =
                   declare(ctx, 7471, body, 409)
        end

        assert %{"error" => "kind_not_allowed"} =
                 declare(ctx, 7471, %{kind: "site_runtime", approve: true}, 422)

        assert count() == before
        remove!(ctx, id)
      end
    end

    # Only the platform has such a row, so no tenant's call reaches one. The
    # writer refuses it all the same.
    test "a runner's withdrawn door is never re-kinded", ctx do
      %{"id" => id} = declare(ctx, 7470, %{kind: "api"})
      remove!(ctx, id)
      Repo.update_all(where(NodeService, id: ^id), set: [kind: :vmrunner])
      before = count()

      assert %{"error" => "port_taken", "kind" => "vmrunner", "withdrawn" => true} =
               declare(ctx, 7470, door(ctx), 409)

      assert count() == before
      assert %NodeService{kind: :vmrunner, status: :removed} = Repo.get!(NodeService, id)
    end
  end

  test "another tenant can declare nothing here, nor see whose door it is", ctx do
    %{"id" => id} = declare(ctx, 7443, door(ctx))
    stranger = credential!()
    own = network!(stranger)
    before = count()

    for network <- [ctx.network, own] do
      theirs = %{ctx | credential: stranger, base: "/networks/#{network}"}
      assert declare(theirs, 7443, door(ctx), 404) == %{"error" => "not_found"}

      assert %{"error" => "not_found"} =
               call!(stranger, :get, "#{theirs.base}/services/#{id}", 404)
    end

    query = "desk_machine_id=#{ctx.install}"

    assert %{"services" => []} =
             call!(stranger, :get, "/networks/#{own}/services?#{query}", 200)

    assert count() == before
  end
end
