defmodule SixnetWeb.Api.EventsTest do
  @moduledoc "The events feed over the control API: what a client that was away reads."

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo

  setup do
    platform!()
    [one, two] = for _tenant <- 1..2, do: credential!()
    %{one: one, two: two, network: network!(one), other_network: network!(two)}
  end

  defp read(credential, query \\ ""), do: call!(credential, :get, "/events?" <> query, 200)

  # Reads to the end from a cursor, a page at a time, as a client does.
  defp catch_up(credential, cursor, limit) do
    case read(credential, "after=#{cursor}&limit=#{limit}") do
      %{"events" => [], "cursor" => ^cursor} ->
        {[], cursor}

      %{"events" => events, "cursor" => next} ->
        assert length(events) <= limit
        {rest, last} = catch_up(credential, next, limit)
        {events ++ rest, last}
    end
  end

  defp named(events), do: Enum.map(events, &{&1["resource"], &1["record_id"]})

  test "a client that was away catches up from its cursor, and sees only its own", ctx do
    %{one: one, two: two, network: network, other_network: other_network} = ctx
    node = machine_node!(one, network)
    other_node = machine_node!(two, other_network)
    {_seen, cursor} = catch_up(one, 0, 100)
    {_seen, other_cursor} = catch_up(two, 0, 100)

    # Both tenants change things in turn while neither is reading.
    changed =
      for port <- 8001..8005 do
        {service!(one, network, node, port), service!(two, other_network, other_node, port)}
      end

    call!(one, :delete, "/networks/#{network}/services/#{elem(hd(changed), 0)}", 200)

    for {credential, cursor, ids, network_id} <- [
          {one, cursor, Enum.map(changed, &elem(&1, 0)), network},
          {two, other_cursor, Enum.map(changed, &elem(&1, 1)), other_network}
        ] do
      {events, last} = catch_up(credential, cursor, 3)

      assert Enum.all?(events, &(&1["network_id"] == network_id))

      services = for {"services", id} <- named(events), do: id
      # Declared and approved, in the order it happened.
      assert Enum.take(services, 10) == Enum.flat_map(ids, &[&1, &1])

      # No gap, which would say that somebody else's events are numbered too.
      assert Enum.map(events, & &1["position"]) == Enum.to_list((cursor + 1)..last)

      # A cursor answers the same again, so a reply that was lost is harmless.
      assert {^events, ^last} = catch_up(credential, cursor, 100)
      assert {[], ^last} = catch_up(credential, last, 100)
    end

    {events, _last} = catch_up(one, cursor, 100)
    assert List.last(named(events)) == {"services", elem(hd(changed), 0)}
  end

  test "names the part of the API to read again", ctx do
    %{one: one, network: network} = ctx
    base = "/networks/#{network}"
    from = machine_node!(one, network)
    to = machine_node!(one, network)

    after_this = fn change ->
      {_seen, cursor} = catch_up(one, 0, 500)
      result = change.()
      {events, _last} = catch_up(one, cursor, 500)
      {result, events |> named() |> Enum.uniq()}
    end

    {service, events} = after_this.(fn -> service!(one, network, to, 8443, "egress") end)
    assert {"services", service} in events

    grant = %{node_id: from, service_id: service, expires_at: in_an_hour()}

    {%{"id" => reach}, events} =
      after_this.(fn -> call!(one, :post, "#{base}/reach", 201, grant) end)

    assert events == [{"reach", reach}]

    {_reply, events} =
      after_this.(fn -> call!(one, :put, "#{base}/exit", 200, %{service_id: service}) end)

    assert events == [{"exit", nil}]

    {_reply, events} = after_this.(fn -> call!(one, :delete, "#{base}/nodes/#{from}", 200) end)
    assert {"nodes", from} in events
    assert {"reach", reach} in events

    person = member!(one, network)
    source = machine_node!(one, network)

    place = fn node ->
      NodeGrant
      |> Repo.get_by!(node_id: node, organization_id: network)
      |> Repo.preload(:organization)
    end

    {refusal, events} =
      after_this.(fn ->
        reach_refusal_fixture(Repo.get!(Node, to), place.(source), place.(to))
      end)

    assert events == [{"refusals", nil}]
    mute = "#{base}/refusals/#{refusal.id}/mute"
    {_reply, events} = after_this.(fn -> call!(one, :put, mute, 200, %{}, acting(person)) end)
    assert events == [{"refusals", refusal.id}]
  end

  test "a replayed call adds no event", ctx do
    node = machine_node!(ctx.one, ctx.network)
    path = "/networks/#{ctx.network}/nodes/#{node}/services/8080"
    send = fn -> call!(ctx.one, :put, path, 200, %{kind: "api"}, %{"idempotency-key" => "k"}) end

    send.()
    {_events, cursor} = catch_up(ctx.one, 0, 100)
    send.()
    assert {[], ^cursor} = catch_up(ctx.one, cursor, 100)
  end

  test "a cursor this feed never gave out is refused", ctx do
    assert %{"events" => [], "cursor" => 0} = read(ctx.one)
    machine_node!(ctx.one, ctx.network)
    {_events, last} = catch_up(ctx.one, 0, 100)

    for cursor <- [last + 1, 9_223_372_036_854_775_807] do
      assert %{"error" => "unknown_cursor"} =
               call!(ctx.one, :get, "/events?after=#{cursor}", 410)
    end

    for query <-
          ~w(after=-1 after=x after=9223372036854775808 limit=0 limit=501 wait=31 after[]=1) do
      assert %{"error" => "invalid"} = call!(ctx.one, :get, "/events?#{query}", 422)
    end
  end

  test "a wait with nothing to say ends with the same cursor", ctx do
    assert %{"events" => [], "cursor" => 0} = read(ctx.one, "wait=1")
  end
end
