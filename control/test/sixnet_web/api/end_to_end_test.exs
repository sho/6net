defmodule SixnetWeb.Api.EndToEndTest do
  @moduledoc """
  Two tenants each drive a network from nothing to carrying traffic and back,
  over HTTP alone: the control API as the tenant, and `/overlay/head` as the
  head. Only the head's own answers are stubbed, and the background jobs are
  run by hand.
  """

  use SixnetWeb.ConnCase, async: true

  import SixnetWeb.ApiHelpers

  setup do
    platform!()
    :ok
  end

  # A machine joins as a real one does: the tenant mints its key, the head
  # reports the node that presented it, and the queue gives it its address.
  defp enrol!(credential, network) do
    machine = machine!(credential, network)
    path = "/networks/#{network}/subjects/#{machine}/enrollments"
    key = %{"idempotency-key" => "enrol-#{machine}"}

    %{"enrollment" => material} = call!(credential, :post, path, 201, %{}, key)
    assert %{"enrollment" => ^material} = call!(credential, :post, path, 201, %{}, key)
    "hskey-auth-" <> ordinal = preauth_key(material)
    ordinal_id = System.unique_integer([:positive])

    registration = %{
      preauth_key_id: "pak-" <> ordinal,
      node_key: "nodekey:#{ordinal_id}",
      machine_key: "mkey:#{ordinal_id}",
      head_node_id: "hn-#{ordinal_id}"
    }

    %{"node_id" => node} = as_head(:post, "/register", registration)
    run_jobs()

    assert %{"node_id" => ^node, "address" => "fd06:" <> _, "owner" => %{"kind" => "machine"}} =
             call!(credential, :get, "/networks/#{network}/nodes/#{node}", 200)

    %{id: node, head_node_id: registration.head_node_id, machine: machine}
  end

  defp preauth_key(material) do
    [key] =
      for {_name, "hskey-auth-" <> _ = value} <- material, do: value

    key
  end

  defp as_head(method, path, body \\ %{}) do
    secret = Application.get_env(:sixnet, Sixnet.Overlay)[:head_shared_secret]

    build_conn()
    |> put_req_header("authorization", "Bearer " <> secret)
    |> put_req_header("content-type", "application/json")
    |> dispatch(@endpoint, method, "/overlay/head" <> path, Jason.encode!(body))
    |> json_response(200)
  end

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true)

  # The ports `to` is open on for `from`, in the document the head enforces,
  # which must be the one the tenant is shown.
  defp enforced_ports(tenant, from, to) do
    run_jobs()
    world = as_head(:get, "/world/#{to.head_node_id}")

    assert %{"world" => %{"revision" => revision, "rendered" => shown}} =
             read(tenant, "/nodes/#{to.id}/world")

    assert revision == world["revision"]
    assert shown["filters"] == world["filters"]

    [from, to] =
      for node <- [from, to], do: read(tenant, "/nodes/#{node.id}")["address"] <> "/128"

    for %{"src" => ^from, "dst" => ^to, "ports" => ports} <- world["filters"],
        port <- ports,
        do: port
  end

  defp read(tenant, path, status \\ 200),
    do: call!(tenant.credential, :get, tenant.base <> path, status)

  defp change(tenant, method, path, status, body \\ %{}) do
    key = %{"idempotency-key" => "key-#{System.unique_integer([:positive])}"}
    changed = call!(tenant.credential, method, tenant.base <> path, status, body, key)
    # Every reply is lost once. The retry must be told the same and do nothing.
    assert changed == call!(tenant.credential, method, tenant.base <> path, status, body, key)
    changed
  end

  defp events(tenant, cursor) do
    %{"events" => events, "cursor" => cursor} =
      call!(tenant.credential, :get, "/events?after=#{cursor}&limit=500", 200)

    {events, cursor}
  end

  defp tenant! do
    credential = credential!()
    network = network!(credential)
    %{credential: credential, network: network, base: "/networks/#{network}"}
  end

  defp open_a_path(tenant) do
    from = enrol!(tenant.credential, tenant.network)
    to = enrol!(tenant.credential, tenant.network)
    assert enforced_ports(tenant, from, to) == []

    # Declared, approved, and still nobody reaches it.
    %{"id" => service, "state" => "declared"} =
      change(tenant, :put, "/nodes/#{to.id}/services/8080", 200, %{kind: "api"})

    assert %{"state" => "approved"} = change(tenant, :put, "/services/#{service}/approval", 200)
    assert enforced_ports(tenant, from, to) == []

    grant = %{node_id: from.id, service_id: service, expires_at: in_an_hour()}
    %{"id" => reach} = change(tenant, :post, "/reach", 201, grant)
    assert enforced_ports(tenant, from, to) == [8080]

    Map.merge(tenant, %{from: from, to: to, service: service, reach: reach})
  end

  test "two tenants, from an empty network to an exit, neither touching the other" do
    one = open_a_path(tenant!())
    {_events, cursor} = events(one, 0)

    two = open_a_path(tenant!())
    {_events, other_cursor} = events(two, 0)

    # What the second did is nothing to the first.
    assert events(one, cursor) == {[], cursor}

    assert %{"status" => "revoked"} = change(one, :delete, "/reach/#{one.reach}", 200)
    assert enforced_ports(one, one.from, one.to) == []
    assert enforced_ports(two, two.from, two.to) == [8080]

    %{"id" => exit} =
      change(one, :put, "/nodes/#{one.to.id}/services/8443", 200, %{kind: "egress"})

    change(one, :put, "/services/#{exit}/approval", 200)

    assert %{"selected_service_id" => ^exit} =
             change(one, :put, "/exit", 200, %{service_id: exit})

    assert %{"allowed_hosts" => ["*.example.com"]} =
             change(one, :put, "/exit/allowed-hosts", 200, %{hosts: ["*.example.com"]})

    assert %{"selected_service_id" => nil, "allowed_hosts" => [], "exits" => []} =
             read(two, "/exits")

    # Everything since the cursor, once each though every call was sent twice.
    {events, last} = events(one, cursor)
    assert Enum.all?(events, &(&1["network_id"] == one.network))

    named = Enum.map(events, &{&1["resource"], &1["record_id"]})
    assert hd(named) == {"reach", one.reach}
    assert Enum.count(named, &(&1 == {"reach", one.reach})) == 1
    assert Enum.count(named, &(&1 == {"services", exit})) == 2
    assert Enum.take(named, -2) == [{"exit", nil}, {"exit", nil}]

    assert events(one, last) == {[], last}
    assert events(two, other_cursor) == {[], other_cursor}

    # And neither can name what is the other's.
    for path <- ["/nodes/#{two.to.id}/world", "/services/#{two.service}", "/reach/#{two.reach}"],
        do: read(one, path, 404)

    call!(one.credential, :get, two.base, 404)
  end
end
