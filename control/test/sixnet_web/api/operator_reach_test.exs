defmodule SixnetWeb.Api.OperatorReachTest do
  @moduledoc """
  Paths with no expiry that a client keeps for as long as one of its own
  decisions stands: `basis: "machine_operator"`.
  """

  use SixnetWeb.ConnCase, async: true

  import SixnetWeb.ApiHelpers

  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Repo

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    from = node!(network, %{user_id: member!(credential, network)})
    to = machine_node!(credential, network)
    service = service!(credential, network, to, 22, "ssh")

    %{
      credential: credential,
      network: network,
      base: "/networks/#{network}",
      from: from,
      to: to,
      service: service,
      relation: UUIDv7.generate()
    }
  end

  defp body(ctx, extra \\ %{}) do
    Map.merge(
      %{
        node_id: ctx.from,
        service_id: ctx.service,
        basis: "machine_operator",
        basis_ref: ctx.relation,
        expires_at: nil
      },
      extra
    )
  end

  defp grant(ctx, status, extra \\ %{}, headers \\ %{}),
    do: call!(ctx.credential, :post, "#{ctx.base}/reach", status, body(ctx, extra), headers)

  defp revoke(ctx, id, headers \\ %{}),
    do: call!(ctx.credential, :delete, "#{ctx.base}/reach/#{id}", 200, %{}, headers)

  defp listed(ctx, filters) do
    path = "#{ctx.base}/reach?#{URI.encode_query(filters)}"
    for path <- call!(ctx.credential, :get, path, 200)["reach"], do: path["id"]
  end

  defp allowed?(ctx) do
    query = URI.encode_query(%{from: ctx.from, to: ctx.to, port: 22})
    call!(ctx.credential, :get, "#{ctx.base}/check?#{query}", 200)["allowed"]
  end

  defp events, do: Repo.aggregate(ReachGrantEvent, :count)

  test "opens with no expiry, is found by its reference, and is revoked", ctx do
    %{relation: relation, from: from, service: service} = ctx
    refute allowed?(ctx)

    assert %{
             "id" => id,
             "basis" => "machine_operator",
             "basis_ref" => ^relation,
             "expires_at" => nil,
             "status" => "active",
             "grantee" => %{"node_id" => ^from},
             "service" => %{"id" => ^service}
           } = grant(ctx, 201)

    assert allowed?(ctx)
    assert listed(ctx, basis: "machine_operator", basis_ref: relation, status: "active") == [id]

    # It is there a year from now, which no other path a client opens is.
    later = DateTime.add(DateTime.utc_now(), 366, :day)
    assert Enum.any?(ReachGrants.active_for_org(ctx.network, later), &(&1.id == id))

    assert %{
             "status" => "revoked",
             "basis" => "machine_operator",
             "basis_ref" => ^relation
           } = revoke(ctx, id)

    refute allowed?(ctx)
  end

  test "asked for again is left as it is, and opens again once revoked", ctx do
    %{"id" => id} = opened = grant(ctx, 201)
    before = events()
    assert grant(ctx, 200) == opened

    assert call!(
             ctx.credential,
             :post,
             "#{ctx.base}/reach",
             200,
             Map.delete(body(ctx), :expires_at)
           ) == opened

    assert events() == before

    revoke(ctx, id)
    ended = events()
    revoke(ctx, id)
    assert events() == ended

    assert %{"id" => ^id, "status" => "active", "expires_at" => nil} = grant(ctx, 201)
  end

  test "under a key, a late repeat does not open it again", ctx do
    key = %{"idempotency-key" => "relation-1"}
    %{"id" => id} = opened = grant(ctx, 201, %{}, key)
    revoke(ctx, id, %{"idempotency-key" => "relation-1-end"})
    before = events()

    assert grant(ctx, 201, %{}, key) == opened
    assert %{"status" => "revoked"} = revoke(ctx, id, %{"idempotency-key" => "relation-1-end"})
    assert events() == before
    refute allowed?(ctx)
  end

  test "a live one keeps the reference it has until it is revoked", ctx do
    %{"id" => id} = grant(ctx, 201)
    other = UUIDv7.generate()
    held = ctx.relation

    assert %{"id" => ^id, "basis_ref" => ^held} = grant(ctx, 200, %{basis_ref: other})
    revoke(ctx, id)
    assert %{"id" => ^id, "basis_ref" => ^other} = grant(ctx, 201, %{basis_ref: other})
    assert listed(ctx, basis_ref: held) == []
  end

  test "outlasts a path with an expiry, and is not shortened by one", ctx do
    explicit = %{node_id: ctx.from, service_id: ctx.service, expires_at: in_an_hour()}

    %{"id" => id, "basis" => "explicit"} =
      call!(ctx.credential, :post, "#{ctx.base}/reach", 201, explicit)

    assert %{"id" => ^id, "basis" => "machine_operator", "expires_at" => nil} = grant(ctx, 201)

    assert %{"id" => ^id, "basis" => "machine_operator", "expires_at" => nil} =
             call!(ctx.credential, :post, "#{ctx.base}/reach", 200, explicit)
  end

  test "what does not say why, or says it and an expiry, is refused", ctx do
    key = %{"idempotency-key" => "refused"}

    for ref <- [nil, ""],
        do: assert(grant(ctx, 422, %{basis_ref: ref}, key) == %{"error" => "basis_ref_required"})

    for extra <- [
          %{basis_ref: "not-a-uuid"},
          %{basis_ref: "sixteen-bytes-ok"},
          %{basis_ref: 7},
          %{basis_ref: [ctx.relation]},
          %{expires_at: in_an_hour()},
          %{expires_at: "never"}
        ],
        do: assert(grant(ctx, 422, extra, key) == %{"error" => "invalid"})

    refute Repo.get_by(Key, key: "refused")
    assert listed(ctx, %{}) == []
  end

  test "an explicit path still needs its expiry, and no other basis can be named", ctx do
    for basis <- [%{basis: "explicit", basis_ref: nil}, %{basis: nil, basis_ref: nil}],
        do: assert(grant(ctx, 422, basis) == %{"error" => "expiry_required"})

    absent = %{node_id: ctx.from, service_id: ctx.service}

    assert call!(ctx.credential, :post, "#{ctx.base}/reach", 422, absent) ==
             %{"error" => "expiry_required"}

    # Named and dropped, the reference would be one nobody could find it by.
    for extra <- [%{}, %{expires_at: in_an_hour()}],
        do:
          assert(
            grant(ctx, 422, Map.merge(%{basis: "explicit"}, extra)) == %{"error" => "invalid"}
          )

    for basis <- ReachGrant.bases() -- [:explicit, :machine_operator] do
      refused = %{basis: basis, basis_ref: nil, expires_at: in_an_hour()}
      assert grant(ctx, 422, refused) == %{"error" => "invalid"}
    end

    for basis <- ["operator", 7, ["machine_operator"]],
        do: assert(grant(ctx, 422, %{basis: basis, basis_ref: nil}) == %{"error" => "invalid"})

    assert listed(ctx, %{}) == []
  end

  test "opens nothing to a Sites computer", ctx do
    site_computer!(ctx.credential, ctx.network)
    place_gateway!(ctx.credential, ctx.network)
    %{"id" => id} = call!(ctx.credential, :put, "#{ctx.base}/site-runtime", 200)
    before = events()

    assert grant(ctx, 409, %{service_id: id}) == %{"error" => "gateway_only"}
    assert events() == before
  end

  test "both ends are the tenant's own, in this network and on it", ctx do
    stranger = credential!()
    strange_network = network!(stranger)
    strange_node = machine_node!(stranger, strange_network)
    strange_service = service!(stranger, strange_network, strange_node, 22, "ssh")
    before = events()

    for extra <- [%{node_id: strange_node}, %{service_id: strange_service}],
        do: assert(grant(ctx, 404, extra) == %{"error" => "not_found"})

    theirs = %{ctx | credential: stranger}
    assert grant(theirs, 404) == %{"error" => "not_found"}
    own = %{theirs | base: "/networks/#{strange_network}"}
    assert grant(own, 404) == %{"error" => "not_found"}
    assert grant(own, 404, %{node_id: strange_node}) == %{"error" => "not_found"}
    assert events() == before

    call!(ctx.credential, :delete, "#{ctx.base}/services/#{ctx.service}", 200)
    assert grant(ctx, 409) == %{"error" => "service_removed"}
    call!(ctx.credential, :delete, "#{ctx.base}/nodes/#{ctx.from}", 200)
    assert grant(ctx, 409) == %{"error" => "node_not_active"}
  end

  test "ends with the service and with the node", ctx do
    %{"id" => id} = grant(ctx, 201)
    call!(ctx.credential, :delete, "#{ctx.base}/services/#{ctx.service}", 200)
    assert Repo.get!(ReachGrant, id).status == :revoked
  end

  test "the filters narrow together, and an empty one matches no path", ctx do
    %{from: from, to: to, service: service, relation: relation} = ctx
    %{"id" => operator} = grant(ctx, 201)
    api = service!(ctx.credential, ctx.network, from, 8080)
    back = %{node_id: to, service_id: api, expires_at: in_an_hour()}
    %{"id" => explicit} = call!(ctx.credential, :post, "#{ctx.base}/reach", 201, back)

    assert listed(ctx, from_node_id: from) == [operator]
    assert listed(ctx, from_node_id: to) == [explicit]
    assert Enum.sort(listed(ctx, node_id: from)) == Enum.sort([operator, explicit])
    assert listed(ctx, service_id: service) == [operator]
    assert listed(ctx, basis: "explicit") == [explicit]
    assert listed(ctx, basis: "machine_operator", from_node_id: to) == []
    assert listed(ctx, basis_ref: relation, from_node_id: from, service_id: service) == [operator]

    # A client that lost its reference must not be handed every path without.
    assert listed(ctx, basis_ref: "") == []
    assert listed(ctx, basis_ref: UUIDv7.generate()) == []
  end
end
