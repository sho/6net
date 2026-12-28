defmodule Sixnet.Overlay.AllowRefusalTest do
  @moduledoc """
  Allow, in its three shapes — a port nobody declared, a service already
  there, all of a person's machines — and refused for anybody who is
  neither the destination's owner nor a manager.
  """

  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.Services

  setup do
    stub_head!()
    grace = overlay_scope_fixture()
    {mac, mac_grant} = user_node_fixture(grace, name: "mac")
    {ryzen, ryzen_grant} = user_node_fixture(grace, name: "ryzen")
    {server, server_grant} = machine_node_fixture(grace)
    refusal = reach_refusal_fixture(ryzen, mac_grant, ryzen_grant, port: 8080)
    into_server = reach_refusal_fixture(server, mac_grant, server_grant, port: 8080)

    %{
      grace: grace,
      mac: mac,
      mac_grant: mac_grant,
      ryzen: ryzen,
      ryzen_grant: ryzen_grant,
      server: server,
      server_grant: server_grant,
      refusal: refusal,
      into_server: into_server
    }
  end

  # What a client's desk core does when it opens its door.
  defp open_door(scope, address, port) do
    Overlay.declare_own_service(scope, address, %{kind: :desk, port: port},
      approve: :desk_door,
      desk_machine_id: nil,
      rekind: :listener
    )
  end

  defp a_year, do: DateTime.add(DateTime.utc_now(), 365, :day)

  # What a later release leaves: the service declared again as a kind of that
  # release's own, and approved.
  defp a_later_release_declares(%NodeService{} = service, word) do
    declared = %{
      "node_id" => service.node_id,
      "organization_id" => service.organization_id,
      "kind" => word,
      "port" => service.port,
      "destination" => nil,
      "desk_machine_id" => nil
    }

    {:ok, _appended, %NodeService{kind: ^word, status: :approved}} =
      Ledger.append_now_projected(
        Repo,
        NodeServiceEvent.ledger_spec(),
        service.id,
        Actor.system(:test, network_id: service.organization_id),
        [%{kind: "declared", payload: declared}, %{kind: "approved", payload: %{}}],
        organization_id: service.organization_id
      )

    :ok
  end

  defp member(scope) do
    user = user_fixture()
    organization_membership_fixture(network_of(scope), user, %{role: :member})
    scope_for_user(user, network_of(scope), :inertia)
  end

  defp checked(ctx, destination, port),
    do: Inspection.check(network_of(ctx.grace), ctx.mac.id, destination.id, port)

  test "an undeclared port: declared as api, approved, and open from this machine until its expiry",
       ctx do
    until = a_year()

    assert {:ok, %{service: service, approved?: true, opened: :now}} =
             Overlay.allow_refusal(ctx.grace, ctx.into_server.id, %{
               reach: :this_machine,
               kind: :api,
               expires_at: until
             })

    assert %NodeService{kind: :api, port: 8080, status: :approved} = service

    assert %ReachGrant{basis: :explicit, expires_at: expires_at} =
             Repo.get_by(ReachGrant, grantee_node_id: ctx.mac.id, service_id: service.id)

    assert DateTime.compare(expires_at, until) == :eq
    assert {:allowed, _} = checked(ctx, ctx.server, 8080)
  end

  test "between one person's machines, from this machine is not a choice", ctx do
    # Owner reach covers `api` and `ssh`: once the service is approved every
    # other machine of the person reaches it with no clock, so an expiry would
    # mean nothing. The page offers only all my machines here.
    before = Repo.aggregate(NodeService, :count)

    assert {:error, :invalid_choice} =
             Overlay.allow_refusal(ctx.grace, ctx.refusal.id, %{
               reach: :this_machine,
               kind: :api,
               expires_at: a_year()
             })

    assert Repo.aggregate(NodeService, :count) == before
  end

  test "an unknown reach is not a choice", ctx do
    assert {:error, :invalid_choice} =
             Overlay.allow_refusal(ctx.grace, ctx.into_server.id, %{
               reach: :everyone,
               kind: :api,
               expires_at: a_year()
             })
  end

  test "allowing again with a later expiry extends the live path", ctx do
    tomorrow = DateTime.add(DateTime.utc_now(), 1, :day)
    until = a_year()

    {:ok, %{service: service}} =
      Overlay.allow_refusal(ctx.grace, ctx.into_server.id, %{
        reach: :this_machine,
        kind: :api,
        expires_at: tomorrow
      })

    path = Repo.get_by!(ReachGrant, grantee_node_id: ctx.mac.id, service_id: service.id)

    {:ok, _} =
      Overlay.allow_refusal(ctx.grace, ctx.into_server.id, %{
        reach: :this_machine,
        kind: :api,
        expires_at: until
      })

    assert %ReachGrant{id: same, expires_at: expires_at} = Repo.reload!(path)
    assert same == path.id
    assert DateTime.compare(expires_at, until) == :eq
  end

  test "allowing twice is one path; allowing after a revoke reopens the same path", ctx do
    choice = %{reach: :this_machine, kind: :api, expires_at: a_year()}
    {:ok, %{service: service}} = Overlay.allow_refusal(ctx.grace, ctx.into_server.id, choice)
    {:ok, _} = Overlay.allow_refusal(ctx.grace, ctx.into_server.id, choice)

    [path] =
      Repo.all(
        from(r in ReachGrant,
          where: r.service_id == ^service.id and r.grantee_node_id == ^ctx.mac.id
        )
      )

    {:ok, _} = Overlay.revoke_reach(ctx.grace, path, "testing the refusal comes back")
    assert {:denied, _} = checked(ctx, ctx.server, 8080)

    {:ok, _} = Overlay.allow_refusal(ctx.grace, ctx.into_server.id, choice)
    assert %ReachGrant{id: same, status: :active, basis: :explicit} = Repo.reload!(path)
    assert same == path.id
  end

  test "an existing service on the port is used as it is", ctx do
    {:ok, %{service: ssh}} =
      Overlay.declare_own_service(ctx.grace, ctx.ryzen.id, %{kind: :ssh, port: 2222})

    refusal = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant, port: 2222)

    assert {:ok, %{service: %NodeService{id: id}}} =
             Overlay.allow_refusal(ctx.grace, refusal.id, %{
               reach: :all_my_machines,
               kind: :api,
               expires_at: nil
             })

    assert id == ssh.id
  end

  # T-241: a stopped Desk core withdraws its door, and its owner's other
  # machines are refused while it is down. Allowing one of those must not
  # turn the door's port into another service: the door comes back as itself.
  test "a withdrawn Desk door's port is refused an Allow, and the door returns as desk", ctx do
    address = grant_address_string(ctx.ryzen_grant)
    {:ok, %{approved?: true}} = open_door(ctx.grace, address, 6446)

    {:ok, %NodeService{}} =
      Overlay.withdraw_door(ctx.grace, ctx.ryzen, ctx.grace.network_id, 6446, nil)

    refusal = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant, port: 6446)
    door = Repo.get_by!(NodeService, node_id: ctx.ryzen.id, port: 6446)

    # The page offers released windows no Allow: no kind, and can_allow false.
    assert {:ok, page} = Overlay.refusal_page(ctx.grace, refusal.id)
    assert %{withdrawn: %NodeService{kind: :desk}, kinds: [], proposed_kind: nil} = page
    assert page.edge.can_allow == false

    # The list row agrees with the page.
    {:ok, edges} = Overlay.refused_edges(ctx.grace)
    assert %{can_allow: false} = Enum.find(edges, &(&1.id == refusal.id))

    # Refused whatever kind is asked for, its own included, naming the machine.
    for kind <- [:api, :desk] do
      assert {:error, {:port_taken, %{kind: :desk, machine: machine}}} =
               Overlay.allow_refusal(ctx.grace, refusal.id, %{
                 reach: :all_my_machines,
                 kind: kind,
                 expires_at: nil
               })

      assert machine == page.edge.destination
    end

    assert %NodeService{kind: :desk, status: :removed} = Repo.reload!(door)

    assert {:ok, %{approved?: true}} = open_door(ctx.grace, address, 6446)
    assert %NodeService{kind: :desk, status: :approved} = Repo.reload!(door)
  end

  test "a withdrawn service of another kind keeps its port: only its own kind is offered", ctx do
    {:ok, ssh} =
      Overlay.declare_own_service(ctx.grace, ctx.ryzen.id, %{kind: :ssh, port: 2222})

    {:ok, _removed} = Overlay.remove_own_service(ctx.grace, ctx.ryzen.id, %{port: 2222})
    refusal = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant, port: 2222)

    assert {:ok, %{withdrawn: %NodeService{kind: :ssh}, kinds: [:ssh]}} =
             Overlay.refusal_page(ctx.grace, refusal.id)

    assert {:error, {:port_taken, %{kind: :ssh, withdrawn: true}}} =
             Overlay.allow_refusal(ctx.grace, refusal.id, %{
               reach: :all_my_machines,
               kind: :api,
               expires_at: nil
             })

    assert {:ok, %{service: %NodeService{id: id, kind: :ssh}}} =
             Overlay.allow_refusal(ctx.grace, refusal.id, %{
               reach: :all_my_machines,
               kind: :ssh,
               expires_at: nil
             })

    assert id == ssh.service.id
  end

  # Only a Desk door is kept from an Allow. A withdrawn `api` is offered as
  # itself, on the page and in the list, and an Allow brings it back.
  test "a withdrawn api is no door: it is offered as itself and an Allow brings it back", ctx do
    {:ok, api} = Overlay.declare_own_service(ctx.grace, ctx.ryzen.id, %{kind: :api, port: 4040})
    {:ok, _removed} = Overlay.remove_own_service(ctx.grace, ctx.ryzen.id, %{port: 4040})
    refusal = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant, port: 4040)

    assert {:ok, page} = Overlay.refusal_page(ctx.grace, refusal.id)
    assert %{withdrawn: %NodeService{kind: :api}, kinds: [:api], proposed_kind: :api} = page
    assert page.edge.can_allow == true

    {:ok, edges} = Overlay.refused_edges(ctx.grace)
    assert %{can_allow: true} = Enum.find(edges, &(&1.id == refusal.id))

    assert {:error, {:port_taken, %{kind: :api, withdrawn: true}}} =
             Overlay.allow_refusal(ctx.grace, refusal.id, %{
               reach: :all_my_machines,
               kind: :desk,
               expires_at: nil
             })

    assert {:ok, %{service: %NodeService{id: id, kind: :api, status: :approved}}} =
             Overlay.allow_refusal(ctx.grace, refusal.id, %{
               reach: :all_my_machines,
               kind: :api,
               expires_at: nil
             })

    assert id == api.service.id
  end

  test "a pending service of another kind on the port is not approved by an Allow", ctx do
    {:ok, db} =
      Overlay.declare_service(ctx.grace, ctx.server, %{
        organization_id: ctx.grace.network_id,
        kind: :db,
        port: 5432,
        destination: "127.0.0.1:5432"
      })

    refusal = reach_refusal_fixture(ctx.server, ctx.mac_grant, ctx.server_grant, port: 5432)

    assert {:error, :kind_mismatch} =
             Overlay.allow_refusal(ctx.grace, refusal.id, %{
               reach: :this_machine,
               kind: :api,
               expires_at: a_year()
             })

    assert %NodeService{status: :declared} = Repo.reload!(db)
    assert Repo.aggregate(from(r in ReachGrant, where: r.service_id == ^db.id), :count) == 0
  end

  test "all my machines: a same_owner path with no expiry, over api", ctx do
    assert {:ok, %{opened: :now, service: service}} =
             Overlay.allow_refusal(ctx.grace, ctx.refusal.id, %{
               reach: :all_my_machines,
               kind: :api,
               expires_at: nil
             })

    assert %ReachGrant{basis: :same_owner, expires_at: nil} =
             Repo.get_by(ReachGrant, grantee_node_id: ctx.mac.id, service_id: service.id)
  end

  test "all my machines is refused across two owners, and into a server", ctx do
    ada = member(ctx.grace)

    {_ada_box, ada_grant} =
      granted_node_fixture(ctx.grace, %{user_id: ada.id}, name: "ada-box")

    across = reach_refusal_fixture(ctx.ryzen, ada_grant, ctx.ryzen_grant, port: 9000)

    assert {:error, :not_same_owner} =
             Overlay.allow_refusal(ctx.grace, across.id, %{
               reach: :all_my_machines,
               kind: :api,
               expires_at: nil
             })

    assert {:error, :not_same_owner} =
             Overlay.allow_refusal(ctx.grace, ctx.into_server.id, %{
               reach: :all_my_machines,
               kind: :api,
               expires_at: nil
             })

    assert {:error, :kind_not_allowed} =
             Overlay.allow_refusal(ctx.grace, ctx.into_server.id, %{
               reach: :this_machine,
               kind: :ssh,
               expires_at: a_year()
             })
  end

  test "from this machine needs an expiry, in the future and at most a year out", ctx do
    choose = fn expires_at ->
      Overlay.allow_refusal(ctx.grace, ctx.into_server.id, %{
        reach: :this_machine,
        kind: :api,
        expires_at: expires_at
      })
    end

    now = DateTime.utc_now()

    assert {:error, :expiry_required} = choose.(nil)
    assert {:error, :invalid_choice} = choose.(DateTime.add(now, -60, :second))
    assert {:error, :invalid_choice} = choose.(DateTime.add(now, 400, :day))
    assert {:ok, _} = choose.(DateTime.shift(now, year: 1))
  end

  test "all my machines on a member's own machines waits for an admin's approval", ctx do
    ada = member(ctx.grace)
    {box, box_grant} = granted_node_fixture(ctx.grace, %{user_id: ada.id}, name: "ada-box")

    {_laptop, laptop_grant} =
      granted_node_fixture(ctx.grace, %{user_id: ada.id}, name: "ada-laptop")

    refusal = reach_refusal_fixture(box, laptop_grant, box_grant, port: 4000)

    assert {:ok, %{approved?: false, opened: :on_approval, service: service}} =
             Overlay.allow_refusal(ada, refusal.id, %{
               reach: :all_my_machines,
               kind: :api,
               expires_at: nil
             })

    assert %NodeService{status: :declared} = service

    assert Repo.all(
             from(r in ReachGrant, where: r.service_id == ^service.id and r.basis == :same_owner)
           ) == []
  end

  test "a member who owns the destination declares and grants; the path waits for an admin",
       ctx do
    ada = member(ctx.grace)

    {ada_box, ada_grant} =
      granted_node_fixture(ctx.grace, %{user_id: ada.id}, name: "ada-box")

    refusal = reach_refusal_fixture(ada_box, ctx.mac_grant, ada_grant, port: 3000)

    assert {:ok, %{approved?: false, opened: :on_approval, service: service}} =
             Overlay.allow_refusal(ada, refusal.id, %{
               reach: :this_machine,
               kind: :api,
               expires_at: a_year()
             })

    assert service.status == :declared
    assert {:denied, _} = Inspection.check(network_of(ctx.grace), ctx.mac.id, ada_box.id, 3000)

    {:ok, _} = Overlay.approve_service(ctx.grace, service, "an admin agrees")
    assert {:allowed, _} = Inspection.check(network_of(ctx.grace), ctx.mac.id, ada_box.id, 3000)
  end

  test "the source's owner sees the edge but may not allow it, and nothing is written", ctx do
    ada = member(ctx.grace)

    {ada_box, ada_grant} =
      granted_node_fixture(ctx.grace, %{user_id: ada.id}, name: "ada-box")

    refusal = reach_refusal_fixture(ctx.ryzen, ada_grant, ctx.ryzen_grant, port: 9000)
    before = Repo.aggregate(NodeService, :count)

    assert {:error, :not_allowed} =
             Overlay.allow_refusal(ada, refusal.id, %{
               reach: :this_machine,
               kind: :api,
               expires_at: a_year()
             })

    assert Repo.aggregate(NodeService, :count) == before
    assert {:denied, _} = Inspection.check(network_of(ctx.grace), ada_box.id, ctx.ryzen.id, 9000)
  end

  test "a member who owns neither end is told nothing exists, and nothing is written", ctx do
    ada = member(ctx.grace)
    before = Repo.aggregate(NodeService, :count)

    assert {:error, :not_found} =
             Overlay.allow_refusal(ada, ctx.refusal.id, %{
               reach: :this_machine,
               kind: :api,
               expires_at: a_year()
             })

    assert {:error, :not_found} = Overlay.refusal_page(ada, ctx.refusal.id)
    assert Repo.aggregate(NodeService, :count) == before
  end

  test "a refusal whose destination was revoked is gone — but only to those who could see it",
       ctx do
    ada = member(ctx.grace)
    {:ok, _} = Overlay.revoke_node(ctx.grace, ctx.ryzen, network_of(ctx.grace), "gone")
    choice = %{reach: :this_machine, kind: :api, expires_at: a_year()}

    assert {:error, :machine_gone} = Overlay.allow_refusal(ctx.grace, ctx.refusal.id, choice)
    assert {:error, :machine_gone} = Overlay.refusal_page(ctx.grace, ctx.refusal.id)

    assert {:error, :not_found} = Overlay.allow_refusal(ada, ctx.refusal.id, choice)
    assert {:error, :not_found} = Overlay.refusal_page(ada, ctx.refusal.id)
  end

  test "an id that is no refusal of this organization is not found", ctx do
    choice = %{reach: :this_machine, kind: :api, expires_at: a_year()}

    assert {:error, :not_found} = Overlay.allow_refusal(ctx.grace, Ecto.UUID.generate(), choice)
    assert {:error, :not_found} = Overlay.allow_refusal(ctx.grace, "not-an-id", choice)
  end

  describe "the platform's gateway" do
    setup ctx do
      gateway = gateway_fixture(ctx.grace)
      %{gateway: gateway}
    end

    test "is never an Allow's destination: the door refuses and writes nothing", ctx do
      # The gateway holds a grant in every customer organization, but its
      # machine is the platform's: no tenant writes policy onto it.
      refusal = reach_refusal_fixture(ctx.gateway.node, ctx.mac_grant, ctx.gateway.grant)
      before = Repo.aggregate(NodeService, :count)
      paths = Repo.aggregate(ReachGrant, :count)

      assert {:error, :not_allowable} =
               Overlay.allow_refusal(ctx.grace, refusal.id, %{
                 reach: :this_machine,
                 kind: :api,
                 expires_at: a_year()
               })

      assert Repo.aggregate(NodeService, :count) == before
      assert Repo.aggregate(ReachGrant, :count) == paths
    end

    test "is offered nothing on the Allow page", ctx do
      refusal = reach_refusal_fixture(ctx.gateway.node, ctx.mac_grant, ctx.gateway.grant)

      assert {:ok, %{kinds: [], proposed_kind: nil}} =
               Overlay.refusal_page(ctx.grace, refusal.id)
    end

    test "as the source, is never allowed into a person's ssh", ctx do
      refusal = reach_refusal_fixture(ctx.ryzen, ctx.gateway.grant, ctx.ryzen_grant, port: 22)
      before = Repo.aggregate(NodeService, :count)

      assert {:error, :not_for_gateway} =
               Overlay.allow_refusal(ctx.grace, refusal.id, %{
                 reach: :this_machine,
                 kind: :ssh,
                 expires_at: a_year()
               })

      assert Repo.aggregate(NodeService, :count) == before

      assert {:denied, _} =
               Inspection.check(network_of(ctx.grace), ctx.gateway.node.id, ctx.ryzen.id, 22)
    end

    test "as the source, is not let into an ssh already on the port by choosing api", ctx do
      {:ok, %{service: ssh}} =
        Overlay.declare_own_service(ctx.grace, ctx.ryzen.id, %{kind: :ssh, port: 2222})

      refusal = reach_refusal_fixture(ctx.ryzen, ctx.gateway.grant, ctx.ryzen_grant, port: 2222)

      assert {:error, :not_for_gateway} =
               Overlay.allow_refusal(ctx.grace, refusal.id, %{
                 reach: :this_machine,
                 kind: :api,
                 expires_at: a_year()
               })

      assert Repo.all(
               from(r in ReachGrant,
                 where: r.service_id == ^ssh.id and r.grantee_node_id == ^ctx.gateway.node.id
               )
             ) == []
    end

    test "as the source, is not let into a kind this release has no row for", ctx do
      {:ok, %{service: service}} =
        Overlay.declare_own_service(ctx.grace, ctx.ryzen.id, %{kind: :api, port: 2222})

      a_later_release_declares(service, "printer")
      paths = Repo.aggregate(ReachGrant, :count)
      choice = %{reach: :this_machine, kind: :api, expires_at: a_year()}

      from_the_gateway =
        reach_refusal_fixture(ctx.ryzen, ctx.gateway.grant, ctx.ryzen_grant, port: 2222)

      assert {:error, :not_for_gateway} =
               Overlay.allow_refusal(ctx.grace, from_the_gateway.id, choice)

      # Nor is the person's own other machine, nor a server: nobody reaches
      # such a kind, so no Allow opens its port and nothing is written.
      from_the_mac = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant, port: 2222)

      from_a_server =
        reach_refusal_fixture(ctx.ryzen, ctx.server_grant, ctx.ryzen_grant, port: 2222)

      for {refusal, choice} <- [
            {from_the_mac, %{reach: :all_my_machines, kind: :api}},
            {from_the_mac, %{reach: :all_my_machines, kind: :ssh}},
            {from_a_server, choice}
          ] do
        assert {:error, :not_allowable} = Overlay.allow_refusal(ctx.grace, refusal.id, choice)
      end

      assert Repo.aggregate(ReachGrant, :count) == paths
      assert %NodeService{kind: "printer", status: :approved} = Repo.get!(NodeService, service.id)

      for from <- [ctx.gateway.node, ctx.mac] do
        assert {:denied, _} =
                 Inspection.check(network_of(ctx.grace), from.id, ctx.ryzen.id, 2222)
      end
    end

    # The paths an approval derived stand as rows when a later release turns
    # the service into a kind of its own. They render nowhere and `check`
    # refuses them, so the list and the page must not say the port is open.
    test "as the source, and the owner's other machine: a path that stands to a kind this " <>
           "release has no row for is not an open one",
         ctx do
      {:ok, %{service: service}} =
        Overlay.declare_own_service(ctx.grace, ctx.ryzen.id, %{kind: :api, port: 2222})

      from_the_gateway =
        reach_refusal_fixture(ctx.ryzen, ctx.gateway.grant, ctx.ryzen_grant, port: 2222)

      from_the_mac = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant, port: 2222)
      refused = [from_the_gateway.id, from_the_mac.id]

      listed = fn ->
        {:ok, edges} = Overlay.refused_edges(ctx.grace)
        for %{id: id} = edge <- edges, id in refused, do: edge
      end

      # An api: each has its path, so neither edge is listed, and each page
      # says it is open.
      assert listed.() == []

      for id <- refused do
        assert {:ok, %{open: %{until: nil}, service: %NodeService{kind: :api}}} =
                 Overlay.refusal_page(ctx.grace, id)
      end

      a_later_release_declares(service, "printer")

      assert [%{can_allow: false}, %{can_allow: false}] = listed.()
      assert Enum.sort(for(%{id: id} <- listed.(), do: id)) == Enum.sort(refused)

      for id <- refused do
        assert {:ok,
                %{
                  open: nil,
                  kinds: [],
                  proposed_kind: nil,
                  edge: %{can_allow: false},
                  service: %NodeService{kind: "printer"}
                }} = Overlay.refusal_page(ctx.grace, id)
      end

      # Withdrawn, the port is a port again and takes what any port takes.
      {:ok, _removed} =
        Services.remove(Actor.system(:test), Repo.get!(NodeService, service.id), "withdrawn")

      assert {:ok,
              %{
                open: nil,
                kinds: [],
                edge: %{can_allow: true},
                withdrawn: %NodeService{kind: "printer"}
              }} = Overlay.refusal_page(ctx.grace, from_the_mac.id)
    end

    test "as the source, may be allowed into a person's api", ctx do
      refusal = reach_refusal_fixture(ctx.ryzen, ctx.gateway.grant, ctx.ryzen_grant, port: 4000)

      assert {:ok, %{opened: :now}} =
               Overlay.allow_refusal(ctx.grace, refusal.id, %{
                 reach: :this_machine,
                 kind: :api,
                 expires_at: a_year()
               })

      assert {:allowed, _} =
               Inspection.check(network_of(ctx.grace), ctx.gateway.node.id, ctx.ryzen.id, 4000)
    end
  end

  test "an allowed edge leaves the list and its page says it is open; a revoke brings it back",
       ctx do
    until = a_year()
    assert {:ok, [_, _]} = Overlay.refused_edges(ctx.grace)
    assert {:ok, %{open: nil}} = Overlay.refusal_page(ctx.grace, ctx.into_server.id)

    {:ok, %{service: service}} =
      Overlay.allow_refusal(ctx.grace, ctx.into_server.id, %{
        reach: :this_machine,
        kind: :api,
        expires_at: until
      })

    assert {:ok, [edge]} = Overlay.refused_edges(ctx.grace)
    assert edge.id == ctx.refusal.id

    assert {:ok, %{open: %{until: open_until}}} =
             Overlay.refusal_page(ctx.grace, ctx.into_server.id)

    assert DateTime.compare(open_until, until) == :eq

    path = Repo.get_by!(ReachGrant, grantee_node_id: ctx.mac.id, service_id: service.id)
    {:ok, _} = Overlay.revoke_reach(ctx.grace, path, "the refusal comes back")

    assert {:ok, [_, _]} = Overlay.refused_edges(ctx.grace)
    assert {:ok, %{open: nil}} = Overlay.refusal_page(ctx.grace, ctx.into_server.id)
  end

  test "an edge opened between one person's machines is open with no end", ctx do
    {:ok, _} =
      Overlay.allow_refusal(ctx.grace, ctx.refusal.id, %{
        reach: :all_my_machines,
        kind: :api,
        expires_at: nil
      })

    assert {:ok, [edge]} = Overlay.refused_edges(ctx.grace)
    assert edge.id == ctx.into_server.id
    assert {:ok, %{open: %{until: nil}}} = Overlay.refusal_page(ctx.grace, ctx.refusal.id)
  end

  test "the page proposes ssh for 22 and api otherwise, and says who may act", ctx do
    ssh_refusal = reach_refusal_fixture(ctx.ryzen, ctx.mac_grant, ctx.ryzen_grant, port: 22)

    assert {:ok,
            %{
              proposed_kind: :ssh,
              kinds: [:api, :ssh, :desk],
              same_owner?: true,
              service: nil,
              owner: owner,
              edge: %{can_allow: true}
            }} = Overlay.refusal_page(ctx.grace, ssh_refusal.id)

    assert owner.id == ctx.grace.id
    assert {:ok, %{proposed_kind: :api}} = Overlay.refusal_page(ctx.grace, ctx.refusal.id)
  end

  test "the page into a server offers api only, names no owner, and shows the live service",
       ctx do
    assert {:ok, %{kinds: [:api], same_owner?: false, owner: nil, service: nil}} =
             Overlay.refusal_page(ctx.grace, ctx.into_server.id)

    {:ok, %{service: service}} =
      Overlay.allow_refusal(ctx.grace, ctx.into_server.id, %{
        reach: :this_machine,
        kind: :api,
        expires_at: a_year()
      })

    assert {:ok, %{service: %NodeService{id: id}}} =
             Overlay.refusal_page(ctx.grace, ctx.into_server.id)

    assert id == service.id
  end
end
