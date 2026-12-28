defmodule Sixnet.Overlay.NodeWithNoPlaceTest do
  @moduledoc """
  A node that had a World and has no live place left is written that World
  again with nothing of any network in it: no address, no name and no rule.

    1. With no link at all: a node whose only grant is deactivated.
    2. Through a link: a provider's node that is exported to a consumer loses
       its place in the provider. Its queued render can run before its
       exports are ended (`Grants.deactivate/3` ends them after its commit),
       and then it keeps the guest address and the rule to it, because the
       guest place is still live. When the guest is ended the node has no
       place, the reconciler finds it owed, and that render takes the guest
       address and the rule out.
  """

  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.Renders
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  setup do
    platform!()
    cred = credential!()
    acme = network!(cred)
    partner = network!(cred)
    acme_org = Repo.get!(Network, acme)
    partner_org = Repo.get!(Network, partner)

    ada_id = UUIDv7.generate()
    ops_id = UUIDv7.generate()
    call!(cred, :put, "/people/#{ada_id}", 200, %{label: "ada", handle: "ada@acme.test"})
    call!(cred, :put, "/people/#{ops_id}", 200, %{label: "ops", handle: "ops@partner.test"})
    call!(cred, :put, "/networks/#{acme}/members/#{ada_id}", 200)
    call!(cred, :put, "/networks/#{partner}/members/#{ops_id}", 200)

    gateway_fixture(Actor.new(:user, id: ada_id, network_id: acme, role: :manage))
    gateway_fixture(Actor.new(:user, id: ops_id, network_id: partner, role: :manage))

    ada_laptop = node!(acme, %{user_id: ada_id})
    partner_db = node!(partner, %{machine_id: machine!(cred, partner)})

    # The provider exports its tagged node to the consumer on tcp 5432.
    call!(cred, :put, "/networks/#{partner}/policy", 200, %{
      policy: """
      {
        "tagOwners": { "tag:shared-db": ["*"] },
        "exports": [ { "to": "#{acme_org.slug}", "dst": ["tag:shared-db"], "ip": ["tcp:5432"] } ]
      }
      """
    })

    call!(
      cred,
      :put,
      "/networks/#{partner}/nodes/#{partner_db}/tags",
      200,
      %{tags: ["tag:shared-db"]},
      acting(ops_id)
    )

    %{"token" => token} =
      call!(cred, :post, "/networks/#{partner}/links", 201, %{consumer_slug: acme_org.slug})

    call!(cred, :post, "/networks/#{acme}/links/accept", 200, %{token: token})

    # The consumer lets one member reach it.
    call!(cred, :put, "/networks/#{acme}/policy", 200, %{
      policy: """
      {
        "grants": [
          { "src": ["ada@acme.test"], "dst": ["link:#{partner_org.slug}/*"], "ip": ["tcp:5432"] }
        ]
      }
      """
    })

    guest =
      NodeGrant
      |> Repo.get_by!(node_id: partner_db, organization_id: acme)
      |> Repo.preload(:organization)

    settle()

    %{
      acme: acme,
      partner: partner,
      ada_laptop: ada_laptop,
      partner_db: partner_db,
      guest: guest,
      guest_address: Render.address(guest)
    }
  end

  # Renders every node the reconciler's raw comparison says is owed.
  defp settle(rounds \\ 4) do
    case Renders.stale_node_ids(slack_seconds: 0) do
      owed when owed != [] and rounds > 0 ->
        for id <- owed, do: perform_job(RenderWorker, %{node_id: id})
        settle(rounds - 1)

      _settled ->
        :ok
    end
  end

  defp render_jobs do
    Repo.all(
      from(job in Oban.Job,
        where: job.worker == "Sixnet.Overlay.RenderWorker",
        select: {job.id, fragment("?->>'node_id'", job.args)}
      )
    )
  end

  defp outcome(node_id) do
    Repo.one(
      from(mark in "overlay_render_marks",
        where: mark.node_id == type(^node_id, Ecto.UUID),
        select: mark.outcome
      )
    )
  end

  defp admits(world, address),
    do: Enum.filter(world.rendered["filters"], &(&1["dst"] == "#{address}/128"))

  test "a node whose only grant is deactivated holds no address and no rule", ctx do
    held = Store.latest_world(ctx.ada_laptop)
    assert held.rendered["addresses"] != []
    assert held.rendered["filters"] != []

    own = Repo.get_by!(NodeGrant, node_id: ctx.ada_laptop, organization_id: ctx.acme)
    {:ok, _ended} = Grants.deactivate(Actor.system(:test), own, "hand-over")

    # The node is owed a render and is given one.
    assert ctx.ada_laptop in Renders.stale_node_ids(slack_seconds: 0)
    assert :ok = perform_job(RenderWorker, %{node_id: ctx.ada_laptop})
    assert outcome(ctx.ada_laptop) == "ungranted"

    # The World it held, written again with nothing of the network in it.
    now = Store.latest_world(ctx.ada_laptop)
    assert now.revision == held.revision + 1
    assert now.rendered["addresses"] == []
    assert now.rendered["names"] == []
    assert now.rendered["filters"] == []

    assert Map.drop(now.rendered, ~w(addresses names filters dns revision)) ==
             Map.drop(held.rendered, ~w(addresses names filters dns revision))

    # Rendered again, nothing is written.
    assert :ok = perform_job(RenderWorker, %{node_id: ctx.ada_laptop})
    assert Store.latest_world(ctx.ada_laptop).revision == now.revision
  end

  test "an exported node that loses its place in the provider loses its guest address and the rule to it",
       ctx do
    # Before: the host's World admits the consumer's member on the guest
    # address, tcp 5432.
    assert [%{"port_ranges" => [[5432, 5432]]}] =
             admits(Store.latest_world(ctx.partner_db), ctx.guest_address)

    jobs = render_jobs()
    own = Repo.get_by!(NodeGrant, node_id: ctx.partner_db, organization_id: ctx.partner)

    # `Grants.deactivate/3` is two steps: its transaction, then
    # `OrgLinks.deactivate_node_exports/3`. The process is killed between
    # them so the node's queued render can be run first, as a queue may.
    test = self()

    :telemetry.attach(
      "hand-over",
      [:sixnet, :repo, :query],
      fn _event, _measure, meta, _config ->
        if Process.get(:stop_between) && meta.source == "node_grants" &&
             meta.query =~ ~s(JOIN "org_links") do
          Process.exit(self(), :kill)
        end
      end,
      nil
    )

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", [test])
        Process.put(:stop_between, true)
        Grants.deactivate(Actor.system(:test), own, "hand-over")
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 10_000
    :telemetry.detach("hand-over")

    # The first step queued the node's render. It runs now: the node still
    # holds its guest place, so it is narrowed and not skipped.
    queued = render_jobs() -- jobs
    assert Enum.any?(queued, fn {_id, node} -> node == ctx.partner_db end)
    for {_id, node} <- queued, do: perform_job(RenderWorker, %{node_id: node})

    narrowed = Store.latest_world(ctx.partner_db)
    assert narrowed.rendered["addresses"] == [ctx.guest_address]

    # The second step, as `Grants.deactivate/3` would have run it.
    :ok = OrgLinks.deactivate_node_exports(Actor.system(:test), ctx.partner_db, ctx.partner)
    assert Repo.get!(NodeGrant, ctx.guest.id).status == :inactive

    # The reconciler finds the node owed and renders it; the consumer's
    # member is rendered too and loses the path.
    assert ctx.partner_db in Renders.stale_node_ids(slack_seconds: 0)
    settle()
    assert outcome(ctx.partner_db) == "ungranted"
    assert admits(Store.latest_world(ctx.ada_laptop), ctx.guest_address) == []

    # The node has no live place, and its World lists no address and admits
    # nobody.
    left = Store.latest_world(ctx.partner_db)
    assert left.revision == narrowed.revision + 1
    assert left.rendered["addresses"] == []
    assert left.rendered["filters"] == []
  end
end
