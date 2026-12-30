defmodule Sixnet.Overlay.PlaceChangesHandsConcurrencyTest do
  @moduledoc """
  A place that changes hands between a person and a link, across real
  transactions, on connections of their own.

  What a sandboxed test cannot show, because it has one connection:

    * that a service declared or approved, and a path opened, beside a
      hand-over is either withdrawn by it or refused after it, whichever of
      the two is first. None is left on a place that is the other's.
    * that a hand-over stopped part of the way has changed nothing, and one
      stopped the moment it has committed has done all of it.
    * that a caller which asks for the place without the person's lock, while
      somebody else has it, is answered at once and hands nothing over.

  So this runs unsandboxed and deletes what it committed.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures
  import Sixnet.Unboxed, only: [discard_commits_on_exit: 0]

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.AccountsFixtures
  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Roster
  alias Sixnet.Overlay.Services
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  setup do
    discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    stub_head!()

    {provider_scope, consumer_scope} =
      unboxed(fn -> {overlay_scope_fixture(), overlay_scope_fixture()} end)

    organizations = [provider_scope.network_id, consumer_scope.network_id]

    on_exit(fn ->
      unboxed(fn ->
        nodes =
          Repo.all(
            from(g in NodeGrant, where: g.organization_id in ^organizations, select: g.node_id)
          )

        machines =
          Repo.all(
            from(c in NodeClaim,
              where: c.node_id in ^nodes and not is_nil(c.machine_id),
              select: c.machine_id
            )
          )

        Repo.delete_all(from(n in Node, where: n.id in ^nodes))
        Repo.delete_all(from(o in Network, where: o.id in ^organizations))
        Repo.delete_all(from(s in Subject, where: s.id in ^machines))
      end)
    end)

    unboxed(fn ->
      provider = Repo.get!(Network, provider_scope.network_id)
      consumer = Repo.get!(Network, consumer_scope.network_id)
      gateway_fixture(consumer_scope)

      # The provider's person has a phone, and the consumer's a laptop.
      {phone, _grant} = user_node_fixture(provider_scope)
      {laptop, _grant} = user_node_fixture(consumer_scope)

      {:ok, _policy, _checked} =
        Policies.set(actor(), provider, """
        { "exports": [ { "to": "#{consumer.slug}", "dst": ["*"], "ip": ["tcp:5432"] } ] }
        """)

      link =
        Repo.insert!(%OrgLink{
          provider_org_id: provider.id,
          consumer_org_id: consumer.id,
          status: :active,
          accepted_at: DateTime.utc_now()
        })

      :ok = OrgLinks.sync_link(actor(), link)

      %{
        consumer: consumer,
        provider: provider,
        link: link.id,
        owner: Repo.get!(Subject, provider_scope.id),
        phone: phone,
        laptop: laptop
      }
    end)
  end

  test "the scene: the phone is in the consumer by the link, and then its owner's", ctx do
    assert %NodeGrant{status: :active, link_id: link} = place(ctx)
    assert link == ctx.link
    own!(ctx)
    assert %NodeGrant{status: :active, link_id: nil} = place(ctx)
  end

  # Each writer beside a hand-over in each order. `:first` is the writer held
  # where it has its lock and has read whose the place is, the hand-over
  # waiting for it; `:second` is the writer asked for while the hand-over
  # holds the locks and has written nothing yet.
  describe "the place goes from its owner to the link, with" do
    setup ctx do
      own!(ctx)
      %{ssh: unboxed(fn -> declared!(ctx, 22, :ssh) end)}
    end

    for {name, write} <- [
          {"a service declared", :declare},
          {"a service approved", :approve},
          {"a path opened to a service on it", :path_to},
          {"a path opened that it holds", :path_from},
          {"a path a person allows", :allow}
        ] do
      test "#{name} just before: it goes with the place", ctx do
        prepared = prepare!(ctx, unquote(write))
        writer = held_at_the_place(fn -> write(ctx, unquote(write), prepared) end)
        leaving = Task.async(fn -> unboxed(fn -> leave(ctx) end) end)
        assert eventually(fn -> waiting_for_advisory_lock() >= 1 end)

        assert {:ok, _written} = resume(writer)
        assert {:ok, _left} = Task.await(leaving, 20_000)

        assert %NodeGrant{status: :active, link_id: link} = place(ctx)
        assert link == ctx.link
        assert opened(ctx) == {[], []}
      end

      test "#{name} just after: it is refused", ctx do
        prepared = prepare!(ctx, unquote(write))
        leaving = held_before_the_end(fn -> leave(ctx) end)
        writer = Task.async(fn -> unboxed(fn -> write(ctx, unquote(write), prepared) end) end)
        assert eventually(fn -> waiting_for_advisory_lock() >= 1 end)

        assert {:ok, _left} = resume(leaving)
        assert {:error, reason} = Task.await(writer, 20_000)
        assert reason in [:node_not_active, :service_removed]

        assert %NodeGrant{status: :active, link_id: link} = place(ctx)
        assert link == ctx.link
        assert opened(ctx) == {[], []}
      end
    end
  end

  describe "the place goes from the link to its owner, with" do
    test "a service declared while the hand-over is under way: refused, or its owner's", ctx do
      join!(ctx)
      taking = held_before_the_end(fn -> UserGrants.reconcile(ctx.owner.id) end)

      # Its first question is asked with no lock, while the place is the
      # link's still.
      assert {:error, :node_not_active} = unboxed(fn -> write(ctx, :declare, nil) end)

      assert {:ok, %{ensured: [_place]}} = resume(taking)
      assert {:ok, %NodeService{status: :declared}} = unboxed(fn -> write(ctx, :declare, nil) end)
    end

    test "a sync that asks for the link's guest at the same moment: it stays its owner's", ctx do
      join!(ctx)
      taking = held_before_the_end(fn -> UserGrants.reconcile(ctx.owner.id) end)

      syncing =
        Task.async(fn ->
          unboxed(fn ->
            Grants.ensure_link_guest(
              actor(),
              ctx.phone.id,
              ctx.consumer,
              ctx.link,
              {"phone", "p"}
            )
          end)
        end)

      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)
      assert {:ok, %{ensured: [_place]}} = resume(taking)
      assert {:ok, :already_member} = Task.await(syncing, 20_000)
      assert %NodeGrant{status: :active, link_id: nil} = place(ctx)
    end

    test "the link revoked at the same moment: it is its owner's, whichever is first", ctx do
      join!(ctx)
      taking = held_before_the_end(fn -> UserGrants.reconcile(ctx.owner.id) end)

      revoking =
        Task.async(fn ->
          unboxed(fn -> OrgLinks.revoke(actor(), ctx.provider, ctx.link) end)
        end)

      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)
      assert {:ok, %{ensured: [_place]}} = resume(taking)
      assert {:ok, %OrgLink{status: :revoked}} = Task.await(revoking, 20_000)
      assert %NodeGrant{status: :active, link_id: nil} = place(ctx)
    end
  end

  describe "the membership is read under the person's lock" do
    test "a caller without it, while another has it, is answered at once and hands nothing over",
         ctx do
      join!(ctx)
      test = self()

      holding =
        Task.async(fn ->
          unboxed(fn ->
            Repo.transact(fn ->
              :ok = UserGrants.lock(ctx.owner.id)
              send(test, :held)

              receive do
                :resume -> {:ok, :let_go}
              after
                20_000 -> raise "never told to resume"
              end
            end)
          end)
        end)

      assert_receive :held, 10_000
      ask = fn -> unboxed(fn -> Grants.ensure(actor(), ctx.phone, ctx.consumer) end) end

      assert {:error, :obsolete} = ask.()
      assert %NodeGrant{status: :active, link_id: link} = place(ctx)
      assert link == ctx.link

      send(holding.pid, :resume)
      assert {:ok, :let_go} = Task.await(holding, 20_000)

      assert {:ok, %NodeGrant{status: :active, link_id: nil}} = ask.()
    end

    test "a person removed while a grant is asked for has the link's place after it", ctx do
      join!(ctx)

      # The grant holds the person's lock and is about to hand over.
      granting =
        held_before_the_end(fn ->
          UserGrants.ensure_member_grant(actor(), seen(ctx), ctx.consumer)
        end)

      leaving = Task.async(fn -> unboxed(fn -> leave(ctx) end) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      assert {:ok, %NodeGrant{link_id: nil}} = resume(granting)
      assert {:ok, _left} = Task.await(leaving, 20_000)
      assert %NodeGrant{status: :active, link_id: link} = place(ctx)
      assert link == ctx.link
    end
  end

  describe "what was read before the locks is read again under them:" do
    test "the owner joins while the link's guest is asked for: the guest waits, and is not made",
         ctx do
      test = self()

      joining =
        Task.async(fn ->
          unboxed(fn ->
            Repo.transact(fn ->
              :ok = UserGrants.lock(ctx.owner.id)
              AccountsFixtures.organization_membership_fixture(ctx.consumer, ctx.owner)
              send(test, :held)

              receive do
                :resume -> {:ok, :joined}
              after
                20_000 -> raise "never told to resume"
              end
            end)
          end)
        end)

      assert_receive :held, 10_000
      asking = Task.async(fn -> unboxed(fn -> ask_for_the_guest(ctx) end) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      send(joining.pid, :resume)
      assert {:ok, :joined} = Task.await(joining, 20_000)
      assert {:ok, :already_member} = Task.await(asking, 20_000)
    end

    test "the device is another person's by then: it is left for the next pass", ctx do
      own!(ctx)
      withdrawn!(ctx)
      {:ok, _left} = unboxed(fn -> leave(ctx) end)
      assert %NodeGrant{status: :inactive, link_id: nil} = before = place(ctx)

      asking =
        paused_after(&(&1.source == "node_claims"), fn -> ask_for_the_guest(ctx) end)

      unboxed(fn ->
        [theirs] = Repo.all(from(c in NodeClaim, where: c.node_id == ^ctx.laptop.id))
        claims = from(c in NodeClaim, where: c.node_id == ^ctx.phone.id)
        {1, _} = Repo.update_all(claims, set: [user_id: theirs.user_id])
      end)

      assert {:ok, :left} = resume(asking)
      assert place(ctx) == before
    end

    test "the place becomes the device's own as the provider's end reaches its links' guests",
         ctx do
      %NodeGrant{} =
        there =
        unboxed(fn ->
          Repo.get_by!(NodeGrant, node_id: ctx.phone.id, organization_id: ctx.provider.id)
        end)

      ending =
        paused_after(
          &(&1.source == "node_grants" and &1.query =~ ~s(JOIN "org_links") and
              &1.query =~ ~s("provider_org_id" = )),
          fn -> Grants.deactivate(actor(), there, "an administrator's decision") end
        )

      own!(ctx)
      assert {:ok, %NodeGrant{status: :inactive}} = resume(ending)
      assert %NodeGrant{status: :active, link_id: nil} = place(ctx)
    end
  end

  describe "a decision about one device's place" do
    for decide <- [:put_place, :end_place] do
      test "waits for a release of the device and finds no claim after it: #{decide}", ctx do
        test = self()

        releasing =
          Task.async(fn ->
            unboxed(fn ->
              Repo.transact(fn ->
                :ok = UserGrants.lock(ctx.owner.id)
                {:ok, locked} = UserGrants.lock_organizations(ctx.owner.id)
                tenant_id = NodeClaims.tenant_of(ctx.provider.id)
                {:ok, node} = Nodes.release(actor(), ctx.phone, tenant_id, "let go", locked)
                send(test, :held)

                receive do
                  :resume -> {:ok, node}
                after
                  20_000 -> raise "never told to resume"
                end
              end)
            end)
          end)

        assert_receive :held, 10_000

        deciding =
          Task.async(fn ->
            unboxed(fn ->
              apply(UserGrants, unquote(decide), [actor(), ctx.phone, ctx.provider, nil])
            end)
          end)

        assert eventually(fn -> waiting_for_advisory_lock() == 1 end)
        send(releasing.pid, :resume)
        assert {:ok, _node} = Task.await(releasing, 20_000)
        assert {:error, :node_not_claimed} = Task.await(deciding, 20_000)
      end
    end

    # Neither claim is by an enrollment, so nothing but the claim itself says
    # that it is another.
    test "waits, and is refused where the claim is another after it", ctx do
      test = self()

      claiming =
        Task.async(fn ->
          unboxed(fn ->
            Repo.transact(fn ->
              :ok = UserGrants.lock(ctx.owner.id)
              claims = from(c in NodeClaim, where: c.node_id == ^ctx.phone.id)
              {1, _} = Repo.update_all(claims, set: [id: UUIDv7.generate()])
              send(test, :held)

              receive do
                :resume -> {:ok, :claimed}
              after
                20_000 -> raise "never told to resume"
              end
            end)
          end)
        end)

      assert_receive :held, 10_000

      ending =
        Task.async(fn ->
          unboxed(fn -> UserGrants.end_place(actor(), ctx.phone, ctx.provider, nil) end)
        end)

      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)
      send(claiming.pid, :resume)
      assert {:ok, :claimed} = Task.await(claiming, 20_000)
      assert {:error, :claim_changed} = Task.await(ending, 20_000)
    end

    test "waits for a reconcile, and what it ends stays ended", ctx do
      join!(ctx)
      taking = held_before_the_end(fn -> UserGrants.reconcile(ctx.owner.id) end)

      ending =
        Task.async(fn ->
          unboxed(fn -> UserGrants.end_place(actor(), ctx.phone, ctx.consumer, nil) end)
        end)

      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)
      assert {:ok, %{ensured: [_place]}} = resume(taking)
      assert {:ok, %NodeGrant{status: :inactive, link_id: nil}} = Task.await(ending, 20_000)

      assert {:ok, %{ensured: []}} = unboxed(fn -> UserGrants.reconcile(ctx.owner.id) end)
      assert %NodeGrant{status: :inactive} = place(ctx)
    end

    # In a transaction of its caller's, which alone can let go of the locks. On
    # its own it starts again.
    test "is refused where the device has a place in a network it has not locked", ctx do
      test = self()

      granting =
        Task.async(fn ->
          unboxed(fn ->
            Repo.transact(fn ->
              {:ok, place} = Grants.grant(actor(), ctx.laptop, ctx.provider)
              send(test, :held)

              receive do
                :resume -> {:ok, place}
              after
                20_000 -> raise "never told to resume"
              end
            end)
          end)
        end)

      assert_receive :held, 10_000
      ending = fn -> UserGrants.end_place(actor(), ctx.laptop, ctx.consumer, nil) end
      deciding = Task.async(fn -> unboxed(fn -> Repo.transact(ending) end) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      send(granting.pid, :resume)
      assert {:ok, _place} = Task.await(granting, 20_000)
      id = ctx.laptop.id
      assert {:error, {:revocation_orgs_changed, ^id}} = Task.await(deciding, 20_000)

      assert {:ok, %NodeGrant{status: :inactive}} = unboxed(ending)
    end
  end

  describe "a hand-over is whole or has not happened" do
    test "to the owner: stopped after the end, before the return, it has changed nothing", ctx do
      join!(ctx)
      before = everything(ctx)

      # The end is written by then, and the label is what is read next.
      killed_at(ended_and_reading_labels(), fn -> UserGrants.reconcile(ctx.owner.id) end)
      assert everything(ctx) == before

      # And the next run does it.
      assert {:ok, %{ensured: [%NodeGrant{link_id: nil}]}} =
               unboxed(fn -> UserGrants.reconcile(ctx.owner.id) end)
    end

    test "to the link: stopped after the end, before the return, it has changed nothing", ctx do
      own!(ctx)
      ssh = unboxed(fn -> declared!(ctx, 22, :ssh) end)
      {:ok, _approved} = unboxed(fn -> Services.approve(actor(), ssh, "test") end)
      before = everything(ctx)

      killed_at(ended_and_reading_labels(), fn -> leave(ctx) end)

      assert everything(ctx) == before
      assert unboxed(fn -> Sixnet.Subjects.live_membership(ctx.consumer.id, ctx.owner.id) end)
    end

    test "to the link: an error of the database's while the exports are read fails the removal",
         ctx do
      own!(ctx)
      before = everything(ctx)

      # Held with the links read and the exports not, and its connection ended.
      leaving =
        paused_after(
          &(&1.source == "org_links" and &1.query =~ ~s("consumer_org_id" = )),
          fn ->
            try do
              leave(ctx)
            rescue
              raised -> {:raised, raised.__struct__}
            end
          end
        )

      unboxed(fn ->
        Repo.query!("""
        SELECT pg_terminate_backend(pid) FROM pg_stat_activity
        WHERE datname = current_database() AND state = 'idle in transaction'
        """)
      end)

      assert {:raised, raised} = resume(leaving)
      assert raised in [DBConnection.ConnectionError, Postgrex.Error]
      assert everything(ctx) == before
      assert unboxed(fn -> Sixnet.Subjects.live_membership(ctx.consumer.id, ctx.owner.id) end)
    end

    test "to the link: there is no moment at which the owner has left and the device is nowhere",
         ctx do
      own!(ctx)
      killed_at(&(&1.query == "commit"), fn -> leave(ctx) end)

      refute unboxed(fn -> Sixnet.Subjects.live_membership(ctx.consumer.id, ctx.owner.id) end)
      assert %NodeGrant{status: :active, link_id: link} = place(ctx)
      assert link == ctx.link
    end
  end

  # ── What is done ──────────────────────────────────────────────────────────

  defp actor, do: Actor.system(:test)

  defp join!(ctx) do
    unboxed(fn -> AccountsFixtures.organization_membership_fixture(ctx.consumer, ctx.owner) end)
  end

  defp own!(ctx) do
    join!(ctx)
    {:ok, %{ensured: [place]}} = unboxed(fn -> UserGrants.reconcile(ctx.owner.id) end)
    place
  end

  defp leave(ctx), do: Roster.end_membership(ctx.owner, ctx.consumer)

  # As a sync or the sweep does, having read no lock.
  defp ask_for_the_guest(ctx),
    do: Grants.ensure_link_guest(actor(), ctx.phone.id, ctx.consumer, ctx.link, {"phone", "p"})

  # The provider exports nothing, and the consumer has nothing by the link.
  defp withdrawn!(ctx) do
    {:ok, _policy, _checked} = unboxed(fn -> Policies.set(actor(), ctx.provider, "{}") end)
  end

  defp seen(ctx) do
    Node |> Repo.get!(ctx.phone.id) |> Sixnet.Overlay.NodeClaims.seen_in(ctx.consumer.id)
  end

  defp declared!(ctx, port, kind) do
    {:ok, service} =
      Services.declare(actor(), ctx.phone, %{
        organization_id: ctx.consumer.id,
        kind: kind,
        port: port,
        destination: nil
      })

    service
  end

  # What a writer needs to be there before the two meet.
  defp prepare!(ctx, write) when write in [:path_to, :allow] do
    {:ok, approved} = unboxed(fn -> Services.approve(actor(), ctx.ssh, "test") end)
    approved
  end

  defp prepare!(ctx, :path_from) do
    unboxed(fn ->
      {:ok, service} =
        Services.declare(actor(), ctx.laptop, %{
          organization_id: ctx.consumer.id,
          kind: :ssh,
          port: 22,
          destination: nil
        })

      {:ok, approved} = Services.approve(actor(), service, "test")
      approved
    end)
  end

  defp prepare!(_ctx, _write), do: nil

  defp write(ctx, :declare, _prepared) do
    Services.declare(actor(), ctx.phone, %{
      organization_id: ctx.consumer.id,
      kind: :ssh,
      port: 2222,
      destination: nil
    })
  end

  defp write(ctx, :approve, _prepared), do: Services.approve(actor(), ctx.ssh, "test")

  defp write(ctx, :path_to, service), do: open(ctx, ctx.laptop, service)
  defp write(ctx, :path_from, service), do: open(ctx, ctx.phone, service)

  # What the Allow page's door writes with.
  defp write(ctx, :allow, service) do
    ReachGrants.grant_explicit(actor(), ctx.laptop.id, service, in_an_hour())
  end

  defp open(ctx, node, service) do
    ReachGrants.grant(Actor.system(:test, network_id: ctx.consumer.id), %{
      grantee_node_id: node.id,
      service_id: service.id,
      basis: :explicit,
      expires_at: in_an_hour()
    })
  end

  defp in_an_hour, do: DateTime.add(DateTime.utc_now(), 3600)

  # ── What is committed ─────────────────────────────────────────────────────

  defp place(ctx) do
    unboxed(fn ->
      Repo.get_by!(NodeGrant, node_id: ctx.phone.id, organization_id: ctx.consumer.id)
    end)
  end

  # The services on the phone in the consumer that are not removed, and the
  # paths to it or from it there that are active.
  defp opened(ctx) do
    unboxed(fn ->
      services =
        Repo.all(
          from(s in NodeService,
            where: s.node_id == ^ctx.phone.id and s.organization_id == ^ctx.consumer.id,
            where: s.status != :removed,
            order_by: s.id,
            select: {s.id, s.status}
          )
        )

      paths =
        Repo.all(
          from(r in ReachGrant,
            join: s in NodeService,
            on: s.id == r.service_id,
            where: r.organization_id == ^ctx.consumer.id and r.status == :active,
            where: r.grantee_node_id == ^ctx.phone.id or s.node_id == ^ctx.phone.id,
            order_by: r.id,
            select: r.id
          )
        )

      {services, paths}
    end)
  end

  defp everything(ctx) do
    events =
      unboxed(fn ->
        Repo.aggregate(
          from(e in NodeGrantEvent, where: e.organization_id == ^ctx.consumer.id),
          :count
        )
      end)

    {place(ctx), opened(ctx), events}
  end

  # ── Writers stopped part of the way ───────────────────────────────────────

  # Holds a writer where it has asked, under its lock, whose the place is: the
  # last of its reads of a place by link, which is the second for a writer that
  # asks once before it has the lock.
  defp held_at_the_place(fun) do
    paused_after(
      fn meta ->
        if meta.query =~ "pg_advisory_xact_lock", do: Process.put(:locked, true)

        Process.get(:locked) == true and meta.source == "node_grants" and
          meta.query =~ ~s("link_id" IS NULL)
      end,
      fun
    )
  end

  # Holds a hand-over, or the removal that makes one, where it has every lock
  # and is about to end the place: `end_once/4`'s read of it by its id.
  defp held_before_the_end(fun) do
    paused_after(
      &(&1.source == "node_grants" and &1.query =~ ~r/WHERE \(\w+\."id" = \$1\)$/),
      fun
    )
  end

  defp ended_and_reading_labels do
    fn meta ->
      if meta.query =~ ~s(INSERT INTO "node_grant_events"), do: Process.put(:ended, true)

      Process.get(:ended) == true and meta.source == "node_grants" and
        meta.query =~ ~r/^SELECT \w+\."id", \w+\."dns_label" FROM/
    end
  end

  # Runs `fun` on a connection of its own and kills its process at the first
  # statement `stop?` accepts, once the database has answered it.
  defp killed_at(stop?, fun) do
    handler = attach(fn meta -> if stop?.(meta), do: Process.exit(self(), :kill) end)

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(handler, :armed)
        unboxed(fun)
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 20_000
    # Its connection goes with it; wait for the database to have let go.
    assert eventually(fn -> open_transactions() == 0 end)
  end

  # Runs `fun` on a connection of its own and holds it at the first statement
  # `stop?` accepts, having told the test.
  defp paused_after(stop?, fun) do
    test = self()

    handler =
      attach(fn meta ->
        if stop?.(meta) do
          Process.put(Process.get(:handler), :spent)
          send(test, {:paused, self()})

          receive do
            :resume -> :ok
          after
            20_000 -> raise "never told to resume"
          end
        end
      end)

    task =
      Task.async(fn ->
        Process.put(:handler, handler)
        Process.put(handler, :armed)
        unboxed(fun)
      end)

    pid = task.pid
    assert_receive {:paused, ^pid}, 10_000
    task
  end

  defp resume(task) do
    send(task.pid, :resume)
    Task.await(task, 20_000)
  end

  # A handler that acts only in the process that armed it.
  defp attach(act) do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if Process.get(handler) == :armed, do: act.(meta)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    handler
  end

  defp waiting_for_advisory_lock do
    count("""
    SELECT count(*) FROM pg_locks
    WHERE locktype = 'advisory' AND NOT granted
      AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
    """)
  end

  # Transactions open in this database other than the one asking.
  defp open_transactions do
    count("""
    SELECT count(*) FROM pg_stat_activity
    WHERE datname = current_database() AND pid <> pg_backend_pid()
      AND state LIKE 'idle in transaction%'
    """)
  end

  defp count(sql) do
    %{rows: [[count]]} = unboxed(fn -> Repo.query!(sql) end)
    count
  end

  defp eventually(fun, tries \\ 200, _slept \\ :ok) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> eventually(fun, tries - 1, Process.sleep(25))
    end
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
