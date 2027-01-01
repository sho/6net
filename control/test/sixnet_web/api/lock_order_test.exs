defmodule SixnetWeb.Api.LockOrderTest do
  @moduledoc """
  The control API's calls take their advisory locks in the one order
  `Sixnet.Overlay` gives, with the `Idempotency-Key`'s before them all.

  The keys are read from the queries one caller makes, a transaction at a time,
  as `Sixnet.Overlay.DerpLockOrderTest` reads them.
  """

  # Not async, for the same reason as that one.
  use SixnetWeb.ConnCase, async: false

  import SixnetWeb.ApiHelpers

  @order ~w(idempotency: user_grants enrollment_events node_grant_events:org:
            node_service_events:org: reach_grant_events:org: org_egress_events:org:
            node_events: overlay:render overlay:derp_revocations)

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
      # Another of the person's, for the paths an approval opens.
      sibling: node!(network, %{user_id: person}),
      machine: machine_node!(credential, network)
    }
  end

  test "declaring a service and approving it at once", ctx do
    for {kind, port} <- [{"desk", 7443}, {"ssh", 22}, {"api", 8080}, {"egress", 8443}] do
      # An exit is a machine's and no person's.
      node = if kind == "egress", do: ctx.machine, else: ctx.node
      path = "#{ctx.base}/nodes/#{node}/services/#{port}"
      taken = locks(ctx, :put, path, %{kind: kind, approve: true, rekind: true})
      assert "node_service_events:org:" in taken
      # Approving an exit opens no path; the rest open the owner's.
      assert "reach_grant_events:org:" in taken == (kind != "egress")

      # And over a removed service of another kind.
      %{"services" => services} = call!(ctx.credential, :get, "#{ctx.base}/services", 200)
      %{"id" => id} = Enum.find(services, &(&1["port"] == port))
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      other = if kind in ["desk", "egress"], do: "api", else: "desk"
      locks(ctx, :put, path, %{kind: other, approve: true, rekind: true})
    end
  end

  # A Desk door takes the locks that changes to a Desk's links take
  # (`Sixnet.Overlay.Services.lock_door_organizations/1`), the organization's
  # exits' among them, which nothing else about declaring or approving a
  # service takes. Counted, since a door takes them at two places: before it
  # reads the port, and before it appends. Withdrawing any service takes the
  # exits' lock once more, for the exit it may have been.
  test "a Desk door takes its links' locks where no other kind does", ctx do
    links = fn taken -> Enum.count(taken, &(&1 == "org_egress_events:org:")) end

    for {kind, port, expected} <- [
          {"desk", 7443, [declared: 4, approved: 2, removed: 3, declared_again: 4]},
          {"ssh", 22, [declared: 0, approved: 0, removed: 1, declared_again: 0]},
          {"api", 8080, [declared: 0, approved: 0, removed: 1, declared_again: 0]}
        ] do
      path = "#{ctx.base}/nodes/#{ctx.node}/services/#{port}"
      declared = locks(ctx, :put, path, %{kind: kind})
      %{"services" => services} = call!(ctx.credential, :get, "#{ctx.base}/services", 200)
      %{"id" => id} = Enum.find(services, &(&1["port"] == port))
      approved = locks(ctx, :put, "#{ctx.base}/services/#{id}/approval", %{})
      removed = locks(ctx, :delete, "#{ctx.base}/services/#{id}", %{})
      again = locks(ctx, :put, path, %{kind: kind})

      assert {kind,
              [
                declared: links.(declared),
                approved: links.(approved),
                removed: links.(removed),
                declared_again: links.(again)
              ]} == {kind, expected}
    end
  end

  test "opening an operator's path and ending it", ctx do
    service = service!(ctx.credential, ctx.network, ctx.machine, 22, "ssh")

    body = %{
      node_id: ctx.node,
      service_id: service,
      basis: "machine_operator",
      basis_ref: UUIDv7.generate()
    }

    taken = locks(ctx, :post, "#{ctx.base}/reach", body)
    assert "reach_grant_events:org:" in taken

    %{"reach" => [%{"id" => id}]} =
      call!(ctx.credential, :get, "#{ctx.base}/reach?basis=machine_operator", 200)

    assert "reach_grant_events:org:" in locks(ctx, :delete, "#{ctx.base}/reach/#{id}", %{})
  end

  test "replacing a computer's node, and revoking what it has", ctx do
    site = site_computer!(ctx.credential, ctx.network)
    computer = "#{ctx.base}/computers/#{site.computer}"

    taken = locks(ctx, :post, "#{computer}/enrollments", %{machine_id: site.machine})

    for lock <- ~w(enrollment_events node_grant_events:org: node_events:),
        do: assert(lock in taken)

    computer_node!(ctx.network, site.machine, site.computer)
    computer_node!(ctx.network, site.machine, site.computer)
    taken = locks(ctx, :delete, "#{computer}/nodes", %{})

    for lock <- ~w(enrollment_events node_grant_events:org: node_events:),
        do: assert(lock in taken)
  end

  test "removing a computer, a machine of its and a runtime", ctx do
    for kind <- [:computer, :machine, :runtime] do
      site = site_computer!(ctx.credential, ctx.network)
      # Two nodes and an unused enrolment each.
      computer_node!(ctx.network, site.machine, site.computer)
      path = "#{ctx.base}/computers/#{site.computer}/enrollments"
      waiting = UUIDv7.generate()
      made = %{kind: "machine", label: "guest", computer_id: site.computer}
      call!(ctx.credential, :put, "#{ctx.base}/subjects/#{waiting}", 200, made)
      call!(ctx.credential, :post, path, 201, %{machine_id: waiting})

      id =
        case kind do
          :computer -> site.computer
          :machine -> site.machine
          :runtime -> runtime_with_nodes!(ctx)
        end

      taken = locks(ctx, :delete, "#{ctx.base}/subjects/#{id}", %{})

      for lock <- ~w(enrollment_events node_grant_events:org: node_events: overlay:render),
          do: assert(lock in taken)
    end
  end

  # As any other call that takes several takes them, whoever holds the nodes.
  test "a removal locks its nodes in the order of their ids", ctx do
    site = site_computer!(ctx.credential, ctx.network)
    other = UUIDv7.generate()
    made = %{kind: "machine", label: "guest", computer_id: site.computer}
    call!(ctx.credential, :put, "#{ctx.base}/subjects/#{other}", 200, made)

    # One machine has the first and the third, the other the second. So a machine
    # at a time is not the order of the ids, whichever machine comes first.
    [second, third] =
      for machine <- [other, site.machine],
          do: computer_node!(ctx.network, machine, site.computer).node.id

    nodes = [site.node.id, second, third]
    assert nodes == Enum.sort(nodes)

    path = "#{ctx.base}/subjects/#{site.computer}"
    {conn, transactions} = capture(fn -> call(ctx.credential, :delete, path) end)
    assert conn.status == 200

    locked = for "node_events:" <> id <- List.flatten(transactions), id in nodes, do: id
    assert Enum.uniq(locked) == nodes
  end

  defp runtime_with_nodes!(ctx) do
    id = UUIDv7.generate()
    call!(ctx.credential, :put, "#{ctx.base}/subjects/#{id}", 200, %{kind: "runtime", label: "r"})
    for _ <- 1..2, do: node!(ctx.network, %{case_runtime_id: id})
    actor = Sixnet.Actor.system(:test, network_id: ctx.network)
    subject = Sixnet.Repo.get!(Sixnet.Subjects.Subject, id)
    {:ok, _minted} = Sixnet.Overlay.create_enrollment_for_runtime(actor, subject)
    id
  end

  test "taking back an enrolment, open and used", ctx do
    actor = Sixnet.Actor.system(:test, network_id: ctx.network)
    person = member!(ctx.credential, ctx.network)
    machine = machine!(ctx.credential, ctx.network)

    for {owner, first} <- [{%{user_id: person}, "user_grants"}, {%{machine_id: machine}, nil}],
        state <- [:issued, :exchanged] do
      enrollment = Sixnet.OverlayFixtures.enrollment_fixture(actor, Map.put(owner, :state, state))
      taken = locks(ctx, :delete, "/enrollments/#{enrollment.id}", %{})
      assert "enrollment_events" in taken
      if first, do: assert(first in taken)
      assert "node_events:" in taken == (state == :exchanged)
    end
  end

  test "asking for approval, letting a device in, and stopping", ctx do
    place_gateway!(ctx.credential, ctx.network)
    path = "#{ctx.base}/device-approval"
    assert "node_grant_events:org:" in locks(ctx, :put, path, %{})
    place = "#{ctx.base}/nodes/#{ctx.node}/place"
    locks(ctx, :delete, place, %{enrollment_id: nil})
    locks(ctx, :put, place, %{enrollment_id: nil})
    locks(ctx, :delete, place, %{enrollment_id: nil})
    assert "node_grant_events:org:" in locks(ctx, :delete, path, %{})
  end

  test "keeping a device out, and letting it back", ctx do
    place_gateway!(ctx.credential, ctx.network)
    absence = "#{ctx.base}/nodes/#{ctx.node}/absence"

    for verb <- [:put, :delete] do
      taken = locks(ctx, verb, absence, %{enrollment_id: nil}, acting(ctx.person))
      for lock <- ~w(user_grants node_grant_events:org: node_events:), do: assert(lock in taken)
    end
  end

  # Makes the call under a key and answers every lock of `@order` it took,
  # having checked each transaction's own.
  defp locks(ctx, verb, path, body, headers \\ %{}) do
    headers = Map.put(headers, "idempotency-key", UUIDv7.generate())
    {conn, transactions} = capture(fn -> call(ctx.credential, verb, path, body, headers) end)
    assert conn.status in [200, 201], conn.resp_body
    assert [_ | _] = transactions

    for keys <- transactions do
      ranks = keys |> Enum.map(&rank/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()
      assert ranks == Enum.sort(ranks), "#{verb} #{path} took #{inspect(keys, limit: :infinity)}"

      # Nor is a node's taken for the first time once the installation's is held.
      {before, later} = Enum.split_while(keys, &(&1 != "overlay:render"))
      late = for "node_events:" <> _id = key <- later, key not in before, do: key
      assert late == [], "#{verb} #{path} took #{inspect(late)} after the installation's"
    end

    taken = for key <- List.flatten(transactions), rank = rank(key), do: Enum.at(@order, rank)
    assert "idempotency:" in taken
    taken
  end

  defp rank(key), do: Enum.find_index(@order, &String.starts_with?(key, &1))

  defp capture(fun) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:sixnet, :repo, :query],
      fn _event, _measurements, %{query: query} = metadata, _config ->
        cond do
          self() != test -> :ok
          query in ["begin", "commit", "rollback"] -> send(test, {:lock, :edge})
          query =~ "advisory_xact_lock" -> send(test, {:lock, metadata.params})
          true -> :ok
        end
      end,
      nil
    )

    result = fun.()
    :telemetry.detach(handler)
    {result, drain([]) |> Enum.chunk_by(&(&1 == :edge)) |> Enum.reject(&(hd(&1) == :edge))}
  end

  defp drain(taken) do
    receive do
      {:lock, :edge} -> drain([:edge | taken])
      {:lock, [key]} when is_binary(key) -> drain([key | taken])
      {:lock, _other} -> drain(taken)
    after
      0 -> Enum.reverse(taken)
    end
  end
end
