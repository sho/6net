defmodule SixnetWeb.Api.ReplaceNodeTest do
  @moduledoc """
  `replace: true` at a machine's enrolment: the call revokes nothing, and the
  machine's older nodes are revoked once a node has joined by it.

  The revocation is a job's, run here by hand. Beside other writers it is
  `Sixnet.Overlay.ReplacementConcurrencyTest`'s, and one that fails part way
  `Sixnet.Overlay.ReplacementFailureTest`'s.
  """

  # Not async: these revoke nodes that have keys, which takes one lock for the
  # whole installation (see `SixnetWeb.Api.SharedDeviceTest`).
  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.EnrollmentSweeper
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.ReplacementWorker
  alias Sixnet.Overlay.Roster
  alias Sixnet.Repo

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    machine = machine!(credential, network)

    %{
      credential: credential,
      network: network,
      base: "/networks/#{network}",
      machine: machine,
      old: node!(network, %{machine_id: machine})
    }
  end

  defp replace!(ctx, body \\ %{}, headers \\ %{}) do
    path = "#{ctx.base}/subjects/#{ctx.machine}/enrollments"
    call!(ctx.credential, :post, path, 201, Map.put(body, :replace, true), headers)
  end

  defp material!(ctx, body \\ %{}), do: replace!(ctx, body)["enrollment"]

  # The node that registers with this material, and has not exchanged it.
  defp registered!(material), do: Repo.get!(Node, register!(material).id)

  defp trade(node, material),
    do: EnrollmentFlow.exchange(node, asked(material))

  defp attach(node, material),
    do: EnrollmentFlow.attach(Repo.get!(Node, node), asked(material))

  defp asked(%{"enrollment_id" => id, "nonce" => nonce}), do: %{enrollment_id: id, nonce: nonce}

  # The node that has joined with this material: registered and exchanged.
  defp joined!(material) do
    node = registered!(material)
    assert {:ok, _exchanged} = trade(node, material)
    node.id
  end

  defp jobs do
    Repo.all(
      from(job in Oban.Job, where: job.worker == ^inspect(ReplacementWorker), order_by: job.id)
    )
  end

  defp run(jobs), do: for(job <- jobs, do: ReplacementWorker.perform(job))

  defp status(node), do: Repo.get!(Node, node).status

  defp told(ctx, node), do: call!(ctx.credential, :get, "/nodes/#{node}", 200)["status"]

  defp live(ctx), do: Enum.map(Nodes.active_for_machine(ctx.machine), & &1.id)

  defp revocations(node) do
    Repo.all(
      from(event in NodeEvent,
        where: event.node_id == ^node and event.kind in ["revoked", "claim_ended"]
      )
    )
  end

  describe "the call" do
    test "names the nodes that will go, and revokes none", ctx do
      second = node!(ctx.network, %{machine_id: ctx.machine})

      assert %{"replaced" => [], "replaces" => replaces, "enrollment" => %{}} = replace!(ctx)
      assert replaces == [ctx.old, second]
      assert live(ctx) == [ctx.old, second]
      assert revocations(ctx.old) == []
      assert told(ctx, ctx.old) == "active"
      assert jobs() == []
    end

    test "answers the same for a machine with no live node, with `replace` and without", ctx do
      path = "#{ctx.base}/subjects/#{machine!(ctx.credential, ctx.network)}/enrollments"

      [without, with_it] =
        for body <- [%{}, %{replace: true}], do: call!(ctx.credential, :post, path, 201, body)

      assert %{"replaced" => [], "replaces" => []} = with_it
      assert Map.delete(without, "enrollment") == Map.delete(with_it, "enrollment")
      assert Map.keys(without["enrollment"]) == Map.keys(with_it["enrollment"])

      node = joined!(with_it["enrollment"])
      assert run(jobs()) == [:ok]
      assert status(node) == :active
    end

    test "tells a person's enrolment of no `replaces`", ctx do
      path = "#{ctx.base}/members/#{member!(ctx.credential, ctx.network)}/enrollments"
      body = call!(ctx.credential, :post, path, 201, %{label: "laptop"})
      assert Map.delete(body, "enrollment") == %{"replaced" => []}
    end
  end

  describe "a machine keeps its node" do
    test "while nothing has joined, and when the enrolment is taken back", ctx do
      material = material!(ctx)
      path = "/enrollments/#{material["enrollment_id"]}"
      assert %{"status" => "refused"} = call!(ctx.credential, :delete, path, 200)

      assert jobs() == []
      assert live(ctx) == [ctx.old]
    end

    test "when the enrolment lapses", ctx do
      material = material!(ctx)
      later = DateTime.add(DateTime.utc_now(), 3600, :second)
      assert {:ok, _swept} = EnrollmentSweeper.sweep(later)

      path = "/enrollments/#{material["enrollment_id"]}"
      assert %{"status" => "expired"} = call!(ctx.credential, :get, path, 200)
      assert jobs() == []
      assert live(ctx) == [ctx.old]
    end

    test "when the new node has registered and not exchanged", ctx do
      node = ctx |> material!() |> registered!()
      assert jobs() == []
      assert live(ctx) == [ctx.old, node.id]
    end

    test "when an exchange is refused", ctx do
      material = material!(ctx)
      node = registered!(material)
      assert trade(node, %{material | "nonce" => "another"}) == {:error, :refused}

      {:ok, _closed} = Roster.close_network(Repo.get!(Network, ctx.network))
      assert trade(node, material) == {:error, :organization_closed}
      assert jobs() == []
      assert live(ctx) == [ctx.old, node.id]
    end

    # The machine would have none left.
    test "when the new one was let go of before the job ran", ctx do
      new = ctx |> material!() |> joined!()
      call!(ctx.credential, :delete, "/nodes/#{new}", 200)

      assert run(jobs()) == [:ok]
      assert live(ctx) == [ctx.old]
    end

    test "when an enrolment that does not replace is used beside it", ctx do
      machine = machine!(ctx.credential, ctx.network)
      path = "#{ctx.base}/subjects/#{machine}/enrollments"
      [one, two] = for _ <- 1..2, do: call!(ctx.credential, :post, path, 201)["enrollment"]
      nodes = [joined!(one), joined!(two)]

      assert jobs() == []
      assert Enum.map(nodes, &status/1) == [:active, :active]
    end
  end

  describe "a node that joins takes the machine's older ones out" do
    test "by the exchange, once it has committed", ctx do
      material = material!(ctx, %{reason: "a new disk"})
      between = node!(ctx.network, %{machine_id: ctx.machine})
      node = registered!(material)
      assert {:ok, first} = trade(node, material)

      # The exchange queues it and does not wait for it.
      assert [job] = jobs()
      assert live(ctx) == [ctx.old, between, node.id]

      # An answer that was lost is asked for again, and queues no other.
      assert trade(node, material) == {:ok, first}
      assert jobs() == [job]

      assert run([job]) == [:ok]
      assert live(ctx) == [node.id]
      assert [%{kind: "revoked", payload: %{"reason" => "a new disk"}}] = revocations(ctx.old)

      # Run again, it revokes nothing more.
      assert run([job]) == [:ok]
      assert length(revocations(ctx.old)) == 1
      assert live(ctx) == [node.id]
    end

    test "by an attach, for a device that is on the network already", ctx do
      other = credential!()
      device = machine_node!(other, network!(other))
      material = material!(ctx)

      assert {:ok, %{node_id: ^device}} = attach(device, material)
      assert live(ctx) == [ctx.old, device]
      assert {:ok, _again} = attach(device, material)
      assert [job] = jobs()

      assert run([job]) == [:ok]
      assert live(ctx) == [device]
      assert status(ctx.old) == :revoked
    end

    test "in a network that has closed since", ctx do
      node = ctx |> material!() |> joined!()
      call!(ctx.credential, :put, "#{ctx.base}/closure", 200)

      assert run(jobs()) == [:ok]
      assert {status(ctx.old), status(node)} == {:revoked, :active}
    end

    test "and not from another tenant that has one of them too", ctx do
      other = credential!()
      network = network!(other)
      place_gateway!(other, network)
      path = "/networks/#{network}/subjects/#{machine!(other, network)}/enrollments"
      theirs = call!(other, :post, path, 201)["enrollment"]
      assert {:ok, _attached} = attach(ctx.old, theirs)

      ctx |> material!() |> joined!()
      assert run(jobs()) == [:ok]

      assert told(ctx, ctx.old) == "revoked"
      assert call!(other, :get, "/nodes/#{ctx.old}", 200)["status"] == "active"
      assert status(ctx.old) == :active
      assert [%{tenant_id: tenant}] = NodeClaims.live(ctx.old)
      assert tenant == NodeClaims.tenant_of(network)
    end
  end

  describe "of two enrolments that replace, the node that registered last stays" do
    for {name, exchanged, ran} <- [
          {"as they registered", [0, 1], [0, 1]},
          {"as they registered, the jobs the other way", [0, 1], [1, 0]},
          {"the other way", [1, 0], [0, 1]}
        ] do
      test "exchanged #{name}", ctx do
        materials = for _ <- 1..2, do: material!(ctx)
        nodes = Enum.map(materials, &registered!/1)
        pairs = Enum.zip(nodes, materials)

        for at <- unquote(exchanged) do
          {node, material} = Enum.at(pairs, at)
          assert {:ok, _exchanged} = trade(node, material)
        end

        assert [_one, _two] = waiting = jobs()
        assert run(for at <- unquote(ran), do: Enum.at(waiting, at)) == [:ok, :ok]
        assert live(ctx) == [List.last(nodes).id]
      end
    end

    test "a job that comes after a newer join revokes nothing of it", ctx do
      first = ctx |> material!() |> joined!()
      [late] = jobs()
      second = ctx |> material!() |> joined!()
      [^late, job] = jobs()

      assert run([job]) == [:ok]
      assert live(ctx) == [second]
      assert run([late]) == [:ok]
      assert live(ctx) == [second]
      assert length(revocations(first)) == 1
    end
  end

  describe "the revocation is told" do
    defp events(ctx, cursor \\ 0) do
      body = call!(ctx.credential, :get, "/events?after=#{cursor}&limit=500", 200)
      {body["events"], body["cursor"]}
    end

    # What `change` puts on the change stream about a node.
    defp events_of(ctx, node, change) do
      {_before, cursor} = events(ctx)
      change.()
      {events, _cursor} = events(ctx, cursor)
      for %{"record_id" => ^node} = event <- events, do: Map.drop(event, ~w(position occurred_at))
    end

    test "on the change stream as one made at once is, and by `GET /nodes/:id`", ctx do
      other = machine_node!(ctx.credential, ctx.network)
      node = Repo.get!(Node, other)
      actor = Actor.system(:test, network_id: ctx.network)
      tenant = NodeClaims.tenant_of(ctx.network)

      at_once =
        events_of(ctx, other, fn ->
          assert {:ok, [_revoked]} = Nodes.release_together(actor, [node], tenant, "replaced")
        end)

      ctx |> material!() |> joined!()
      assert told(ctx, ctx.old) == "active"
      by_the_job = events_of(ctx, ctx.old, fn -> assert run(jobs()) == [:ok] end)

      assert [%{"resource" => "nodes", "network_id" => network} | _] = by_the_job
      assert network == ctx.network
      assert by_the_job == Enum.map(at_once, &%{&1 | "record_id" => ctx.old})
      assert told(ctx, ctx.old) == "revoked"
    end

    # The entry a `DELETE` by the same person has.
    test "in the timeline as made by whoever asked for the replacement", ctx do
      person = member!(ctx.credential, ctx.network)
      headers = Map.put(acting(person), "x-sixnet-actor-display", "Ada")
      other = machine_node!(ctx.credential, ctx.network)
      call!(ctx.credential, :delete, "/nodes/#{other}", 200, %{}, headers)

      %{"enrollment" => material} = replace!(ctx, %{}, headers)
      joined!(material)
      assert run(jobs()) == [:ok]

      [deleted, replaced] =
        for node <- [other, ctx.old] do
          path = "#{ctx.base}/timeline?limit=200&node_id=#{node}"
          %{"events" => events} = call!(ctx.credential, :get, path, 200)
          [entry] = for %{"type" => "revoked", "ledger" => "node_events"} = e <- events, do: e
          Map.drop(entry, ~w(at event_id subject))
        end

      assert %{"actor" => %{"kind" => "user", "display" => "Ada"}} = replaced
      assert replaced == deleted
      assert [%{actor_subject_id: ^person}] = revocations(ctx.old)
    end
  end

  test "the README's query names a machine with two live nodes, the newest last", ctx do
    query = readme_query()
    refute query =~ ~r/\b(insert|update|delete|alter|drop)\b/i
    listed = fn -> for [_, _, id, nodes] <- Repo.query!(query).rows, do: {uuid(id), nodes} end
    machine = ctx.machine
    refute List.keymember?(listed.(), machine, 0)

    node = ctx |> material!() |> joined!()
    assert {^machine, nodes} = List.keyfind(listed.(), machine, 0)
    assert Enum.map(nodes, &uuid/1) == [ctx.old, node]

    run(jobs())
    refute List.keymember?(listed.(), machine, 0)
  end

  defp uuid(binary), do: Ecto.UUID.load!(binary)

  defp readme_query do
    [_before, rest] =
      "README.md"
      |> File.read!()
      |> String.split("### A machine's node is replaced when the new one joins", parts: 2)

    [_before, rest] = String.split(rest, "```sql\n", parts: 2)
    [query, _after] = String.split(rest, "```", parts: 2)
    query
  end
end
