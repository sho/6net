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
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.EnrollmentSweeper
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.LinkSweepWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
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

    test "is refused where the network may not revoke one of them, and mints nothing", ctx do
      {:ok, _unplaced} =
        Overlay.enroll_node(Actor.system(:test, network_id: ctx.network), %{
          name: "unplaced",
          head_node_id: "hn-unplaced",
          machine_id: ctx.machine
        })

      path = "#{ctx.base}/subjects/#{ctx.machine}/enrollments"

      assert %{"error" => "unavailable"} =
               call!(ctx.credential, :post, path, 503, %{replace: true})

      refute Repo.exists?(from(e in Enrollment, where: e.machine_id == ^ctx.machine))
    end

    test "tells a person's enrolment of no `replaces`", ctx do
      path = "#{ctx.base}/members/#{member!(ctx.credential, ctx.network)}/enrollments"
      body = call!(ctx.credential, :post, path, 201, %{label: "laptop"})
      assert Map.delete(body, "enrollment") == %{"replaced" => []}
    end
  end

  test "a machine's older node is released once it is replaced, by its own credential", ctx do
    secret = node_credential!(ctx.old)
    path = "/nodes/#{ctx.old}/verify-released"
    material = material!(ctx)
    joined!(material)
    assert call!(ctx.credential, :post, path, 401, %{credential: secret})

    assert run(jobs()) == [:ok]
    answer = %{"node_id" => ctx.old, "released" => true}
    assert call!(ctx.credential, :post, path, 200, %{credential: secret}) == answer
    path = "/nodes/#{ctx.old}/verify-credential"
    assert call!(ctx.credential, :post, path, 401, %{credential: secret})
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
      assert [%{max_attempts: 10} = job] = jobs()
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

  describe "a device that is the machine's node already, attached with the material" do
    # Another tenant's machine has the device too.
    defp shared!(node) do
      other = credential!()
      network = network!(other)
      place_gateway!(other, network)
      path = "/networks/#{network}/subjects/#{machine!(other, network)}/enrollments"
      assert {:ok, _} = attach(node, call!(other, :post, path, 201)["enrollment"])
      grants!()
      %{credential: other, network: network}
    end

    # Runs the grants that are queued, as the queue would.
    defp grants! do
      waiting = from(job in Oban.Job, where: job.worker == ^inspect(GrantWorker))

      for job <- Repo.all(waiting) do
        assert GrantWorker.perform(job) == :ok
        Repo.delete!(job)
      end
    end

    # The row's own `updated_at` moves whenever the node's stream is written.
    defp claims(node) do
      for claim <- NodeClaims.live(node), do: {claim.tenant_id, %{claim | updated_at: nil}}
    end

    defp place(network, node),
      do: Repo.get_by!(NodeGrant, node_id: node, organization_id: network)

    defp entries(ctx, node) do
      path = "#{ctx.base}/timeline?limit=200&node_id=#{node}"
      call!(ctx.credential, :get, path, 200)["events"]
    end

    for has <- [:another_tenant, :nobody_else] do
      test "stays its node, by a claim renewed at once, when #{has} has it too", ctx do
        other = if unquote(has) == :another_tenant, do: shared!(ctx.old)
        tenant = NodeClaims.tenant_of(ctx.network)
        {[{^tenant, held}], theirs} = Enum.split_with(claims(ctx.old), &(elem(&1, 0) == tenant))
        assert length(theirs) == if(other, do: 1, else: 0)
        place = place(ctx.network, ctx.old)

        material = material!(ctx, %{reason: "a new login"})
        assert {:ok, answer} = attach(ctx.old, material)
        assert answer == %{node_id: ctx.old, network_id: ctx.network}

        # One claim of this tenant's, a new one, and the other's as it was.
        assert {[{^tenant, renewed}], ^theirs} =
                 Enum.split_with(claims(ctx.old), &(elem(&1, 0) == tenant))

        assert renewed.id != held.id
        assert renewed.enrollment_id == material["enrollment_id"]
        assert renewed.machine_id == ctx.machine

        # Its place is there before the queued grant has run, and after.
        kept = Map.take(place, [:id, :status, :host_index, :dns_label])
        assert Map.take(place(ctx.network, ctx.old), Map.keys(kept)) == kept
        grants!()
        assert Map.take(place(ctx.network, ctx.old), Map.keys(kept)) == kept

        path = "/enrollments/#{material["enrollment_id"]}"
        joined = call!(ctx.credential, :get, path, 200)
        assert {joined["status"], joined["node_id"]} == {"exchanged", ctx.old}

        # A lost answer is asked for again, and writes nothing.
        written = length(entries(ctx, ctx.old))
        assert attach(ctx.old, material) == {:ok, answer}
        assert length(entries(ctx, ctx.old)) == written

        # The job finds nothing to revoke, and not the node it was made for.
        assert [job] = jobs()
        assert run([job]) == [:ok]
        assert live(ctx) == [ctx.old]
        assert told(ctx, ctx.old) == "active"
        assert status(ctx.old) == :active
        assert [%{kind: "claim_ended", payload: payload}] = revocations(ctx.old)
        assert %{"reason" => "a new login"} = payload
      end
    end

    test "is not one of the older nodes its job takes", ctx do
      second = node!(ctx.network, %{machine_id: ctx.machine})
      assert {:ok, _attached} = attach(ctx.old, material!(ctx))
      assert live(ctx) == [second, ctx.old]

      assert run(jobs()) == [:ok]
      assert live(ctx) == [ctx.old]
      assert status(second) == :revoked
    end

    test "is not taken by the job of the join it had before", ctx do
      first = ctx |> material!() |> joined!()
      [late] = jobs()
      assert {:ok, _attached} = attach(first, material!(ctx))

      assert run([late]) == [:ok]
      assert live(ctx) == [ctx.old, first]
      assert run(jobs()) == [:ok, :ok]
      assert live(ctx) == [first]
    end

    # What a device that was let go of and is attached again is told as.
    test "is told of as one let go of and attached again", ctx do
      again = machine_node!(ctx.credential, ctx.network)
      for node <- [again, ctx.old], do: shared!(node)
      for node <- [again, ctx.old], do: service!(ctx.credential, ctx.network, node, 8080)

      machine = Repo.get!(Node, again).machine_id
      path = "#{ctx.base}/subjects/#{machine}/enrollments"

      told = fn node, change ->
        before = ctx |> entries(node) |> Enum.map(& &1["event_id"])

        events =
          events_of(ctx, node, fn ->
            change.()
            grants!()
          end)

        entries = Enum.reject(entries(ctx, node), &(&1["event_id"] in before))

        {Enum.map(events, &Map.delete(&1, "record_id")),
         Enum.map(entries, &{&1["ledger"], &1["type"], &1["actor"]["kind"]})}
      end

      let_go =
        told.(again, fn ->
          call!(ctx.credential, :delete, "/nodes/#{again}", 200)
          assert {:ok, _} = attach(again, call!(ctx.credential, :post, path, 201)["enrollment"])
        end)

      renewed = told.(ctx.old, fn -> assert {:ok, _} = attach(ctx.old, material!(ctx)) end)

      # The older claim ends at the attach, and so after the enrolment's minting.
      {events, entries} = renewed
      assert events == elem(let_go, 0)
      assert Enum.sort(entries) == Enum.sort(elem(let_go, 1))
      assert {"node_events", "claimed", "system"} in entries
      assert {"node_service_events", "removed", "tenant"} in entries
    end

    # The network exports to the machine's, and the tenant lets the device go
    # from it before the machine has it.
    test "is attached where its place there is a link's that has ended", ctx do
      from = network!(ctx.credential)
      place_gateway!(ctx.credential, from)
      device = machine_node!(ctx.credential, from)
      shared!(device)
      consumer = Repo.get!(Network, ctx.network).slug
      export = %{to: consumer, dst: ["tag:db"], ip: ["tcp:5432"]}
      policy = Jason.encode!(%{tagOwners: %{"tag:db" => ["*"]}, exports: [export]})
      call!(ctx.credential, :put, "/networks/#{from}/policy", 200, %{policy: policy})
      path = "/networks/#{from}/nodes/#{device}/tags"
      call!(ctx.credential, :put, path, 200, %{tags: ["tag:db"]})
      path = "/networks/#{from}/links"
      offer = call!(ctx.credential, :post, path, 201, %{consumer_slug: consumer})
      path = "#{ctx.base}/links/accept"
      call!(ctx.credential, :post, path, 200, %{token: offer["token"]})
      assert LinkSweepWorker.perform(%Oban.Job{args: %{}}) == :ok
      call!(ctx.credential, :delete, "/nodes/#{device}", 200)
      assert %{status: :inactive, link_id: link} = place(ctx.network, device)
      assert is_binary(link)

      for _ <- 1..2 do
        assert {:ok, %{node_id: ^device}} = attach(device, material!(ctx))
        grants!()
        assert %{status: :inactive, link_id: ^link} = place(ctx.network, device)
      end

      assert run(jobs()) == [:ok, :ok]
      assert live(ctx) == [device]
    end

    test "is refused where the tenant has it as another machine's or a person's", ctx do
      person = member!(ctx.credential, ctx.network)

      theirs = [
        machine_node!(ctx.credential, ctx.network),
        node!(ctx.network, %{user_id: person})
      ]

      for node <- theirs do
        before = {claims(node), entries(ctx, node)}
        material = material!(ctx)
        assert attach(node, material) == {:error, :already_claimed}
        assert {claims(node), entries(ctx, node)} == before

        path = "/enrollments/#{material["enrollment_id"]}"
        assert %{"status" => "issued"} = call!(ctx.credential, :get, path, 200)
      end

      assert jobs() == []
    end

    test "is refused by an enrolment that does not replace", ctx do
      machine = machine!(ctx.credential, ctx.network)
      path = "#{ctx.base}/subjects/#{machine}/enrollments"
      material = call!(ctx.credential, :post, path, 201)["enrollment"]
      node = node!(ctx.network, %{machine_id: machine})

      assert attach(node, material) == {:error, :already_claimed}
      assert %{"error" => "machine_has_live_node"} = call!(ctx.credential, :post, path, 409)
      assert revocations(node) == []
    end

    test "is refused once it is revoked, and with a nonce that is not the enrolment's", ctx do
      material = material!(ctx)
      assert attach(ctx.old, %{material | "nonce" => "another"}) == {:error, :refused}
      assert revocations(ctx.old) == []

      call!(ctx.credential, :delete, "/nodes/#{ctx.old}", 200)
      assert attach(ctx.old, material) == {:error, :refused}
      assert jobs() == []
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

    # Neither would be older than the other, and both would stay.
    test "and of two that registered at one time, the one with the later claim id", ctx do
      nodes = for _ <- 1..2, do: ctx |> material!() |> joined!()
      claims = from(claim in NodeClaim, where: claim.node_id in ^nodes)
      Repo.update_all(claims, set: [claimed_at: DateTime.utc_now()])
      last = Repo.one!(from(c in claims, order_by: [desc: c.id], limit: 1, select: c.node_id))

      assert run(jobs()) == [:ok, :ok]
      assert live(ctx) == [last]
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
