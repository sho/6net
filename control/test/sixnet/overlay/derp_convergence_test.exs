defmodule Sixnet.Overlay.DerpConvergenceTest do
  @moduledoc """
  A change to the relay map is a change to the settings, which no ledger
  records. These prove it reaches every node's World once an operator asks,
  and that the report says truthfully how far it has got.
  """

  # Writes the application env.
  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureIO
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.DerpConvergence
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Release

  @old %{id: 900, code: "sixnet", name: "6net", host: "derp.test"}
  @new %{id: 901, code: "new", name: "New", host: "relay-b.example"}

  setup do
    overlay = Application.get_env(:sixnet, Sixnet.Overlay)
    login_origin = Application.get_env(:sixnet, :login_origin)
    Application.put_env(:sixnet, :login_origin, "https://login.example")

    on_exit(fn ->
      Application.put_env(:sixnet, Sixnet.Overlay, overlay)

      if login_origin,
        do: Application.put_env(:sixnet, :login_origin, login_origin),
        else: Application.delete_env(:sixnet, :login_origin)
    end)

    stub_head!()

    scope = overlay_scope_fixture()
    gateway = gateway_fixture(scope)
    {laptop, _grant} = user_node_fixture(scope)
    {server, _grant} = machine_node_fixture(scope)
    nodes = [gateway.node, laptop, server]
    Enum.each(nodes, &render/1)
    Repo.delete_all(Oban.Job)

    %{scope: scope, nodes: nodes, ids: nodes |> Enum.map(& &1.id) |> Enum.sort()}
  end

  defp regions(list) do
    overlay = Application.get_env(:sixnet, Sixnet.Overlay)

    Application.put_env(
      :sixnet,
      Sixnet.Overlay,
      Keyword.put(overlay, :derp_regions, Jason.encode!(list))
    )
  end

  defp render(node), do: perform_job(RenderWorker, %{"node_id" => node.id})

  defp queued,
    do: all_enqueued(worker: RenderWorker) |> Enum.map(& &1.args["node_id"]) |> Enum.sort()

  defp run_queued do
    for job <- all_enqueued(worker: RenderWorker), do: perform_job(RenderWorker, job.args)
    Repo.delete_all(Oban.Job)
  end

  defp worlds(node) do
    Repo.all(
      from(w in WorldRevision,
        where: w.node_id == ^node.id,
        order_by: w.revision,
        select: w.rendered
      )
    )
  end

  defp latest(node), do: node |> worlds() |> List.last()

  describe "rerender/0" do
    test "queues one render per active node, and none for a revoked one", ctx do
      {gone, _grant} = user_node_fixture(ctx.scope)
      {:ok, _revoked} = Nodes.revoke(ctx.scope, gone, "gone")
      Repo.delete_all(Oban.Job)

      assert DerpConvergence.rerender() == {:ok, %{nodes: 3, already_queued: 0}}
      assert queued() == ctx.ids
    end

    test "run again, queues no second render for a node that has one waiting", ctx do
      assert {:ok, %{nodes: 3, already_queued: 0}} = DerpConvergence.rerender()
      assert {:ok, %{nodes: 3, already_queued: 3}} = DerpConvergence.rerender()
      assert queued() == ctx.ids
    end

    test "with the map unchanged, the renders write nothing", ctx do
      before = Enum.map(ctx.nodes, &length(worlds(&1)))

      {:ok, _queued} = DerpConvergence.rerender()
      run_queued()

      assert Enum.map(ctx.nodes, &length(worlds(&1))) == before
    end
  end

  describe "a second region" do
    test "reaches every World once rendered, and the report counts it", ctx do
      regions([Map.put(@old, :preferred, true), @new])

      assert DerpConvergence.report() == %{
               current: [900, 901],
               active: 3,
               regions: %{900 => 3},
               behind: Enum.map(ctx.ids, &{&1, :not_queued}),
               without_world: []
             }

      {:ok, _queued} = DerpConvergence.rerender()
      # One node renders, and the report is between the two.
      [first | _rest] = ctx.nodes
      :ok = render(first)

      assert %{regions: %{900 => 3, 901 => 1}, behind: behind} = DerpConvergence.report()
      assert behind == Enum.map(ctx.ids -- [first.id], &{&1, :queued})

      run_queued()

      assert DerpConvergence.report() == %{
               current: [900, 901],
               active: 3,
               regions: %{900 => 3, 901 => 3},
               behind: [],
               without_world: []
             }

      for node <- ctx.nodes do
        assert %{"Regions" => %{"900" => old, "901" => _new}, "HomeParams" => params} =
                 latest(node)["derp_map"]

        assert params == %{"RegionScore" => %{"900" => 0.1, "901" => 1}}
        # The region nodes are connected to is as it was: nothing closes.
        assert [%{"derp_map" => %{"Regions" => %{"900" => ^old}}} | _later] = worlds(node)
      end

      # What was stored reads back equal to what a render would write.
      {:ok, _queued} = DerpConvergence.rerender()
      before = Enum.map(ctx.nodes, &length(worlds(&1)))
      run_queued()
      assert Enum.map(ctx.nodes, &length(worlds(&1))) == before
    end

    test "a change of preference alone leaves every node behind until rendered", ctx do
      regions([Map.put(@old, :preferred, true), @new])
      {:ok, _queued} = DerpConvergence.rerender()
      run_queued()

      regions([Map.put(@old, :draining, true), Map.put(@new, :preferred, true)])

      assert %{regions: %{900 => 3, 901 => 3}, behind: behind} = DerpConvergence.report()
      assert behind == Enum.map(ctx.ids, &{&1, :not_queued})

      {:ok, _queued} = DerpConvergence.rerender()
      run_queued()

      assert %{behind: []} = DerpConvergence.report()

      for node <- ctx.nodes do
        assert latest(node)["derp_map"]["HomeParams"] ==
                 %{"RegionScore" => %{"900" => 1000, "901" => 0.1}}
      end
    end

    test "dropped from the map and rendered, is named in no World", ctx do
      regions([Map.put(@old, :draining, true), Map.put(@new, :preferred, true)])
      {:ok, _queued} = DerpConvergence.rerender()
      run_queued()

      regions([Map.put(@new, :preferred, true)])
      {:ok, _queued} = DerpConvergence.rerender()
      run_queued()

      assert DerpConvergence.report() == %{
               current: [901],
               active: 3,
               regions: %{901 => 3},
               behind: [],
               without_world: []
             }

      for node <- ctx.nodes do
        assert latest(node)["derp_map"] |> Map.fetch!("Regions") |> Map.keys() == ["901"]
        refute Map.has_key?(latest(node)["derp_map"], "HomeParams")
      end
    end
  end

  describe "why a node is behind" do
    setup do
      regions([Map.put(@old, :preferred, true), @new])
    end

    defp reasons, do: Map.new(DerpConvergence.report().behind)

    defp set_job(node, changes) do
      Repo.update_all(
        from(job in Oban.Job, where: fragment("?->>'node_id'", job.args) == ^node.id),
        set: changes
      )
    end

    test "a render waiting or running is queued, and one that failed says which", ctx do
      [waiting, retrying, discarded] = ctx.nodes
      assert reasons() == Map.new(ctx.ids, &{&1, :not_queued})

      {:ok, _queued} = DerpConvergence.rerender()
      set_job(retrying, state: "retryable")
      set_job(discarded, state: "discarded")

      assert reasons() == %{
               waiting.id => :queued,
               retrying.id => :retrying,
               discarded.id => :failed
             }

      set_job(waiting, state: "executing")
      assert reasons()[waiting.id] == :queued
    end

    # The render worker writes nothing for a node whose network has no
    # gateway, so its World keeps the map it had however often it is rendered.
    test "a node whose network has no gateway says so, and stays behind", ctx do
      [gateway, laptop, server] = ctx.nodes

      Repo.delete_all(
        from(grant in Sixnet.Overlay.NodeGrant, where: grant.node_id == ^gateway.id)
      )

      {:ok, _queued} = DerpConvergence.rerender()
      assert reasons() == Map.new(ctx.ids, &{&1, :queued})
      run_queued()

      assert reasons() == %{
               gateway.id => :ungranted,
               laptop.id => :awaiting_gateway,
               server.id => :awaiting_gateway
             }

      assert DerpConvergence.report().regions == %{900 => 3}

      printed = capture_io(fn -> Release.relay_map_report() end)

      assert printed =~
               "node #{laptop.id} does not have the configured map: a network of its has no " <>
                 "gateway, so it is not rendered until one is placed"

      assert printed =~ "node #{gateway.id} does not have the configured map: it has no place"

      # Asked again, it is queued again, and then is where it was.
      {:ok, _queued} = DerpConvergence.rerender()
      assert reasons()[laptop.id] == :queued
      run_queued()
      assert reasons()[laptop.id] == :awaiting_gateway
    end
  end

  test "a node nothing has rendered is reported apart, and not as behind", ctx do
    node = ungranted_node_fixture(ctx.scope)

    assert %{active: 4, behind: [], without_world: [id], regions: %{900 => 3}} =
             DerpConvergence.report()

    assert id == node.id
  end

  describe "the operator's commands" do
    test "queue the renders and say how many", ctx do
      assert capture_io(fn -> Release.rerender_relay_map() end) =~
               "queued a render of 3 active nodes (0 had one queued already)"

      assert queued() == ctx.ids
    end

    test "print each region's count and each node that is behind", ctx do
      regions([Map.put(@old, :preferred, true), @new])
      [first | rest] = ctx.nodes
      :ok = render(first)

      printed = capture_io(fn -> Release.relay_map_report() end)

      assert printed =~ "configured map: regions 900, 901"
      assert printed =~ "active nodes: 3"
      assert printed =~ "region 900: named in 3 nodes' World"
      assert printed =~ "region 901: named in 1 nodes' World"
      assert printed =~ "2 behind, 0 with no World, 1 current"
      refute printed =~ first.id

      for node <- rest do
        assert printed =~
                 "node #{node.id} does not have the configured map: no render is queued; " <>
                   "run rerender_relay_map"
      end
    end
  end
end
