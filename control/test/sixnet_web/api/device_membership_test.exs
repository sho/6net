defmodule SixnetWeb.Api.DeviceMembershipTest do
  @moduledoc """
  A person's device is in the networks the person is in, whichever came
  first: over HTTP as the tenant and as the head, with the jobs run by hand so
  a test decides what runs late.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects

  setup do
    platform!()
    credential = credential!()
    %{credential: credential, ada: person!(credential)}
  end

  defp person!(credential) do
    id = UUIDv7.generate()
    call!(credential, :put, "/people/#{id}", 200, %{label: "Ada"})
    id
  end

  defp join!(ctx, network),
    do: call!(ctx.credential, :put, "/networks/#{network}/members/#{ctx.ada}", 200)

  defp leave!(ctx, network),
    do: call!(ctx.credential, :delete, "/networks/#{network}/members/#{ctx.ada}", 200)

  # The tenant mints Ada's key in `network` and the head reports the laptop
  # that presented it. What the registration queued is left queued.
  defp register_laptop!(ctx, network) do
    path = "/networks/#{network}/members/#{ctx.ada}/enrollments"
    %{"enrollment" => material} = call!(ctx.credential, :post, path, 201, %{label: "laptop"})
    register!(material)
  end

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  # Takes the laptop's queued grant for `network` off the queue, to run later.
  defp hold_grant_job!(laptop, network) do
    [job] =
      for %{args: %{"node_id" => node, "organization_id" => org}} = job <-
            all_enqueued(worker: GrantWorker),
          node == laptop.id and org == network,
          do: job

    Repo.delete!(job)
    job.args
  end

  defp address(ctx, network, laptop) do
    %{"nodes" => nodes} = call!(ctx.credential, :get, "/networks/#{network}/nodes", 200)
    Enum.find_value(nodes, &(&1["node_id"] == laptop.id && &1["address"]))
  end

  defp grant(laptop, network),
    do: Repo.get_by(NodeGrant, node_id: laptop.id, organization_id: network)

  # What the head enforces for the laptop, and for the gateway in `network`.
  defp world(laptop), do: as_head(:get, "/world/#{laptop.head_node_id}")

  defp gateway_world(network) do
    %{node_id: id} = Grants.gateway_service(network)
    as_head(:get, "/world/#{Repo.get!(Node, id).head_node_id}")
  end

  # Whether the gateway in `network` is told of the laptop's address there.
  defp gateway_knows?(network, %NodeGrant{} = grant) do
    {:ok, %{address: given}} = Grants.address(grant)
    address = given |> :inet.ntoa() |> to_string()
    inspect(gateway_world(network), limit: :infinity) =~ ~r/#{address}(?![0-9a-f])/
  end

  defp prefix(ctx, network) do
    %{"prefix" => prefix} = call!(ctx.credential, :get, "/networks/#{network}", 200)
    written_before(prefix)
  end

  # What every address in an organization's /80 starts with, as it is written.
  # Organizations share a /64, so the first one of a /64, whose fifth hextet is
  # zero, is told from the others by the `::` that zero is written as.
  defp written_before(prefix) do
    start = String.trim_trailing(prefix, "::/80")
    if length(String.split(start, ":")) == 5, do: start <> ":", else: start <> "::"
  end

  # The membership, the grant, the API and the documents the head enforces all
  # say the laptop is not in `network`.
  defp assert_out!(ctx, network, laptop) do
    assert is_nil(Subjects.live_membership(network, ctx.ada))
    refute match?(%NodeGrant{status: :active}, grant(laptop, network))
    assert is_nil(address(ctx, network, laptop))

    world = world(laptop)
    refute Enum.any?(world["addresses"], &String.starts_with?(&1, prefix(ctx, network)))
    refute inspect(world["filters"], limit: :infinity) =~ prefix(ctx, network)

    with %NodeGrant{} = ended <- grant(laptop, network),
         do: refute(gateway_knows?(network, ended))
  end

  test "a first device gets an address in every network its person had joined", ctx do
    [a, b] = [network!(ctx.credential), network!(ctx.credential)]
    for network <- [a, b], do: join!(ctx, network)
    run_jobs()

    # Nobody has a device, so neither network has a gateway.
    assert is_nil(Grants.gateway_service(a))
    assert is_nil(Grants.gateway_service(b))

    laptop = register_laptop!(ctx, a)
    run_jobs()

    in_a = address(ctx, a, laptop)
    in_b = address(ctx, b, laptop)
    assert String.starts_with?(in_a, prefix(ctx, a))
    assert String.starts_with?(in_b, prefix(ctx, b))

    # And the head is told of both, in one World.
    assert Enum.sort(world(laptop)["addresses"]) == Enum.sort([in_a, in_b])
  end

  describe "a registration's grant that runs after the person was removed" do
    setup ctx do
      [personal, acme] = [network!(ctx.credential), network!(ctx.credential)]
      for network <- [personal, acme], do: join!(ctx, network)
      run_jobs()
      # Acme has a gateway already, so the registration queues a grant there.
      place_gateway!(ctx.credential, acme)

      laptop = register_laptop!(ctx, personal)
      stale = hold_grant_job!(laptop, acme)
      Map.merge(ctx, %{personal: personal, acme: acme, laptop: laptop, stale: stale})
    end

    test "gives nothing when the grant was never made", ctx do
      leave!(ctx, ctx.acme)
      run_jobs()

      assert :ok = perform_job(GrantWorker, ctx.stale)
      run_jobs()

      assert is_nil(grant(ctx.laptop, ctx.acme))
      assert_out!(ctx, ctx.acme, ctx.laptop)

      # The laptop is still on the network, through the place Ada kept.
      assert Repo.get!(Node, ctx.laptop.id).status == :active
      assert address(ctx, ctx.personal, ctx.laptop)
    end

    test "does not bring back the grant the removal ended", ctx do
      run_jobs()
      assert address(ctx, ctx.acme, ctx.laptop)
      assert gateway_knows?(ctx.acme, grant(ctx.laptop, ctx.acme))

      leave!(ctx, ctx.acme)
      run_jobs()
      assert_out!(ctx, ctx.acme, ctx.laptop)

      assert :ok = perform_job(GrantWorker, ctx.stale)
      run_jobs()

      assert %NodeGrant{status: :inactive} = grant(ctx.laptop, ctx.acme)
      assert_out!(ctx, ctx.acme, ctx.laptop)
    end

    test "leaves a person who came back with the one address they had", ctx do
      run_jobs()
      before = address(ctx, ctx.acme, ctx.laptop)
      leave!(ctx, ctx.acme)
      join!(ctx, ctx.acme)

      assert :ok = perform_job(GrantWorker, ctx.stale)
      run_jobs()
      assert address(ctx, ctx.acme, ctx.laptop) == before
    end
  end

  test "a registration asks for its person's networks to be reconciled", ctx do
    network = network!(ctx.credential)
    join!(ctx, network)
    run_jobs()
    refute_enqueued(worker: UserGrantWorker, args: %{user_id: ctx.ada})

    register_laptop!(ctx, network)
    assert_enqueued(worker: UserGrantWorker, args: %{user_id: ctx.ada})
  end
end
