defmodule Sixnet.Overlay.KindsBehaviourTest do
  @moduledoc """
  What each of the nine kinds does, as a tenant and a node meet it.

  The answers here were recorded from the code as it stood before the kinds'
  answers were gathered into `Sixnet.Overlay.Kinds`, when each was a list of
  names or a function clause in the module that asked. They are written out
  below, and the code must still give every one of them.

  Two tables:

    * the door: who may declare a kind, through the API (alone, approved in the
      same call, and with a destination) and in a heartbeat, on a machine's
      node, a person's and a runtime's;
    * the service: once a service of the kind is approved, who has a path to
      it, who may be given one, whether a policy opens it, whether the node may
      hand it to a socket, and whether the gateway may be asked for it.

  `KINDS_PRINT=1 mix test` on this file prints what the code answers now, in
  the form the tables are written in.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  @kinds ~w(db preview egress api gateway ssh desk vmrunner site_runtime)
  @owners [:machine, :person, :runtime]
  # Each kind where it is found, and `api` a second time: on a person's device
  # it is the one kind both the gateway and the person's other devices reach.
  @services @kinds ++ ["api, on a person's device"]

  # ── The door ──────────────────────────────────────────────────────────────

  # kind => owner => [the API alone, what `Sixnet.Overlay.put_service/5`
  # answered underneath it, the API approving in the same call, the API with a
  # destination, a heartbeat].
  @door %{
    "api" => %{
      machine: ["200 declared", :declared, "200 approved", "422 invalid", "204 api declared"],
      runtime: ["200 declared", :declared, "200 approved", "422 invalid", "204 api declared"],
      person: ["200 declared", :declared, "200 approved", "422 invalid", "204 api declared"]
    },
    "db" => %{
      machine: ["200 declared", :declared, "200 approved", "200 declared", "204 db declared"],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 kind_not_allowed",
        "422 kind_refused"
      ],
      person: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 kind_not_allowed",
        "422 kind_refused"
      ]
    },
    "desk" => %{
      machine: ["200 declared", :declared, "200 approved", "422 invalid", "422 kind_refused"],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ],
      person: ["200 declared", :declared, "200 approved", "422 invalid", "422 kind_refused"]
    },
    "egress" => %{
      machine: ["200 declared", :declared, "200 approved", "422 invalid", "204 egress declared"],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ],
      person: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ]
    },
    "gateway" => %{
      machine: [
        "422 kind_not_allowed",
        :gateway_not_platform_owned,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ],
      person: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ]
    },
    "preview" => %{
      machine: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 kind_not_allowed",
        "422 kind_refused"
      ],
      runtime: ["200 declared", :declared, "200 approved", "200 declared", "204 preview declared"],
      person: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 kind_not_allowed",
        "422 kind_refused"
      ]
    },
    "site_runtime" => %{
      machine: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ],
      person: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ]
    },
    "ssh" => %{
      machine: ["200 declared", :declared, "200 approved", "422 invalid", "422 kind_refused"],
      runtime: [
        "422 kind_not_allowed",
        :kind_not_allowed_for_owner,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ],
      person: ["200 declared", :declared, "200 approved", "422 invalid", "422 kind_refused"]
    },
    "vmrunner" => %{
      machine: [
        "422 kind_not_allowed",
        :server_only,
        "422 kind_not_allowed",
        "422 invalid",
        "204 vmrunner declared"
      ],
      runtime: [
        "422 kind_not_allowed",
        :server_only,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ],
      person: [
        "422 kind_not_allowed",
        :server_only,
        "422 kind_not_allowed",
        "422 invalid",
        "422 kind_refused"
      ]
    }
  }

  # ── The service ───────────────────────────────────────────────────────────

  @service %{
    "api" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: nil,
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "api, on a person's device" => %{
      paths: [platform_default: :the_gateway, same_owner: :the_owners_other_device],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: nil,
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "db" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: "10.0.0.5:5432",
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "desk" => %{
      paths: [same_owner: :the_owners_other_device],
      from_the_gateway: "refused, no_grant",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: false,
      lease_request: 409,
      destination_shown: nil,
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "egress" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: nil,
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "gateway" => %{
      paths: [platform_default: :another_node],
      from_the_gateway: "refused, no_grant",
      from_a_peer: "allowed, platform_default",
      forwardable: false,
      in_the_gateways_directory: false,
      lease_request: 404,
      destination_shown: nil,
      a_path_for_a_peer: "200 active",
      an_operators_path: "200 active",
      approved_again: "404 not_found",
      from_a_stranger_under_an_open_policy: "allowed, platform_default"
    },
    "preview" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: "10.0.0.5:3000",
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "site_runtime" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: true,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: nil,
      a_path_for_a_peer: "409 gateway_only",
      an_operators_path: "409 gateway_only",
      approved_again: "200 approved",
      from_a_stranger_under_an_open_policy: "refused, port_not_declared"
    },
    "ssh" => %{
      paths: [same_owner: :the_owners_other_device],
      from_the_gateway: "refused, no_grant",
      from_a_peer: "refused, no_grant",
      forwardable: false,
      in_the_gateways_directory: false,
      lease_request: 409,
      destination_shown: nil,
      a_path_for_a_peer: "201 active",
      an_operators_path: "201 active",
      approved_again: "200 approved",
      from_a_stranger_under_an_open_policy: "allowed, acl_policy"
    },
    "vmrunner" => %{
      paths: [platform_default: :the_gateway],
      from_the_gateway: "allowed, platform_default",
      from_a_peer: "refused, no_grant",
      forwardable: true,
      in_the_gateways_directory: true,
      lease_request: 200,
      destination_shown: nil,
      a_path_for_a_peer: "409 gateway_only",
      an_operators_path: "409 gateway_only",
      approved_again: "200 approved",
      from_a_stranger_under_an_open_policy: "refused, port_not_declared"
    }
  }

  setup do
    %{node: gateway} = platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)

    %{credential: credential, network: network, base: "/networks/#{network}", gateway: gateway.id}
  end

  for kind <- @kinds do
    test "the door of #{kind}", ctx do
      kind = unquote(kind)

      answers =
        Map.new(@owners, fn owner ->
          {owner,
           [
             put(ctx, node_of(ctx, owner), 9001, %{kind: kind}),
             within(ctx, node_of(ctx, owner), 9005, kind),
             put(ctx, node_of(ctx, owner), 9002, %{kind: kind, approve: true}),
             put(ctx, node_of(ctx, owner), 9003, %{kind: kind, destination: "10.0.0.5:5432"}),
             heartbeat(ctx, node_of(ctx, owner), kind, 9004)
           ]}
        end)

      told(:door, kind, answers)
      assert answers == @door[kind]
    end
  end

  for kind <- @services do
    test "a service of #{kind}, once approved", ctx do
      kind = unquote(kind)
      %{id: id, node: node} = approved(ctx, kind)
      peer = machine_node!(ctx.credential, ctx.network)
      service = "#{ctx.base}/services/#{id}"

      before = %{
        paths: paths(ctx, id, node),
        from_the_gateway: check(ctx, ctx.gateway, node, id),
        from_a_peer: check(ctx, peer, node, id),
        forwardable: forwardable?(node, id),
        in_the_gateways_directory: Enum.any?(config(ctx.gateway)["leasable"], &(&1["id"] == id)),
        lease_request: status(call(ctx.credential, :get, "#{service}/lease-request")),
        destination_shown: call!(ctx.credential, :get, service, 200)["destination"]
      }

      asked = %{
        a_path_for_a_peer:
          answer(
            call(ctx.credential, :post, "#{ctx.base}/reach", %{
              node_id: peer,
              service_id: id,
              expires_at: in_an_hour()
            })
          ),
        an_operators_path:
          answer(
            call(ctx.credential, :post, "#{ctx.base}/reach", %{
              node_id: machine_node!(ctx.credential, ctx.network),
              service_id: id,
              basis: "machine_operator",
              basis_ref: UUIDv7.generate()
            })
          ),
        approved_again: answer(call(ctx.credential, :put, "#{service}/approval"))
      }

      # A policy that lets everything reach everything, asked of a third node
      # that was given no path.
      stranger = machine_node!(ctx.credential, ctx.network)

      call!(ctx.credential, :put, "#{ctx.base}/policy", 200, %{
        policy: ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] })
      })

      under_a_policy = %{from_a_stranger_under_an_open_policy: check(ctx, stranger, node, id)}

      answers = before |> Map.merge(asked) |> Map.merge(under_a_policy)
      told(:service, kind, answers)
      assert answers == @service[kind]
    end
  end

  # ── Making what is asked about ────────────────────────────────────────────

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

  # An approved service of the kind, however that kind comes to be: through the
  # API where a client may declare it, and otherwise by the one door it has.
  defp approved(ctx, kind) when kind in ~w(egress api),
    do: declared(ctx, node_of(ctx, :machine), %{kind: kind})

  defp approved(ctx, "db"),
    do: declared(ctx, node_of(ctx, :machine), %{kind: "db", destination: "10.0.0.5:5432"})

  defp approved(ctx, "preview"),
    do: declared(ctx, node_of(ctx, :runtime), %{kind: "preview", destination: "10.0.0.5:3000"})

  # On a person's device, with a second device of theirs in the network.
  defp approved(ctx, kind) when kind in ["ssh", "desk", "api, on a person's device"] do
    person = member!(ctx.credential, ctx.network)
    node = node!(ctx.network, %{user_id: person})
    _sibling = node!(ctx.network, %{user_id: person})
    declared(ctx, node, %{kind: kind |> String.split(",") |> hd()})
  end

  defp approved(ctx, "gateway") do
    %NodeService{id: id, node_id: node} = Grants.gateway_service(ctx.network)
    %{id: id, node: node}
  end

  defp approved(ctx, "vmrunner") do
    node = node_of(ctx, :machine)
    "204" <> _ = heartbeat(ctx, node, "vmrunner", 7470)

    [%{"id" => id}] =
      call!(ctx.credential, :get, "#{ctx.base}/services?kind=vmrunner", 200)["services"]

    call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)
    %{id: id, node: node}
  end

  defp approved(ctx, "site_runtime") do
    %{node: node} = site_computer!(ctx.credential, ctx.network)
    %{"id" => id} = call!(ctx.credential, :put, "#{ctx.base}/site-runtime", 200)
    %{id: id, node: node.id}
  end

  defp declared(ctx, node, body) do
    path = "#{ctx.base}/nodes/#{node}/services/9100"
    %{"id" => id} = call!(ctx.credential, :put, path, 200, Map.put(body, :approve, true))
    %{id: id, node: node}
  end

  # ── Asking ────────────────────────────────────────────────────────────────

  # What the API's own answer was made from: the two say the same today for
  # every refusal, and the words underneath are kept apart.
  defp within(ctx, node, port, kind) do
    actor = Actor.system(:test, network_id: ctx.network)
    network = Repo.get!(Network, ctx.network)
    attrs = %{kind: String.to_existing_atom(kind), port: port, destination: nil}

    case Overlay.put_service(actor, network, Repo.get!(Node, node), attrs) do
      {:ok, %NodeService{status: status}} -> status
      {:error, reason} -> reason
    end
  end

  defp put(ctx, node, port, body),
    do: answer(call(ctx.credential, :put, "#{ctx.base}/nodes/#{node}/services/#{port}", body))

  # What a heartbeat that advertises the kind is answered, and what it left on
  # the node.
  defp heartbeat(ctx, node, kind, port) do
    body = %{version: "0.4.1", services: [%{kind: kind, port: port}]}
    conn = beat(ctx.network, node, node_credential!(node), body)

    left =
      Repo.all(
        from(s in NodeService,
          where: s.node_id == ^node and s.port == ^port,
          select: {s.kind, s.status}
        )
      )

    case {conn.status, left} do
      {204, [{kind, state}]} -> "204 #{kind} #{state}"
      {204, []} -> "204 nothing declared"
      {status, []} -> "#{status} #{Jason.decode!(conn.resp_body)["error"]}"
    end
  end

  defp answer(%{status: status} = conn) do
    case Jason.decode!(conn.resp_body) do
      %{"error" => error} -> "#{status} #{error}"
      %{"state" => state} -> "#{status} #{state}"
      %{"status" => state} -> "#{status} #{state}"
    end
  end

  defp status(conn), do: conn.status

  # Every live path to the service, by its basis and whose node holds it.
  defp paths(ctx, service, node) do
    owner = Repo.get!(Node, node).user_id

    from(r in ReachGrant,
      join: n in Node,
      on: n.id == r.grantee_node_id,
      where: r.service_id == ^service and r.status == :active,
      select: {r.basis, r.grantee_node_id, n.user_id}
    )
    |> Repo.all()
    |> Enum.map(fn
      {basis, grantee, _owner} when grantee == ctx.gateway -> {basis, :the_gateway}
      {basis, _grantee, ^owner} when not is_nil(owner) -> {basis, :the_owners_other_device}
      {basis, _grantee, _other} -> {basis, :another_node}
    end)
    |> Enum.sort()
  end

  defp check(ctx, from, to, service) do
    port = Repo.get!(NodeService, service).port

    answer =
      call!(ctx.credential, :get, "#{ctx.base}/check?from=#{from}&to=#{to}&port=#{port}", 200)

    case answer do
      %{"allowed" => true, "basis" => basis} -> "allowed, #{basis}"
      %{"allowed" => false, "reason" => reason} -> "refused, #{reason}"
    end
  end

  defp config(node) do
    assert :ok = perform_job(RenderWorker, %{"node_id" => node})

    Repo.one!(
      from(c in NodeConfigRevision,
        where: c.node_id == ^node,
        order_by: [desc: c.revision],
        limit: 1,
        select: c.rendered
      )
    )
  end

  defp forwardable?(node, service) do
    node
    |> config()
    |> Map.fetch!("services")
    |> Enum.find(&(&1["id"] == service))
    |> Map.get("forwardable", false)
  end

  defp told(table, kind, answers) do
    if System.get_env("KINDS_PRINT"),
      do:
        IO.puts("#{table} #{inspect(kind)} => #{inspect(answers, limit: :infinity, width: 100)},")
  end
end
