defmodule Sixnet.Overlay.OrgLinksRevokeTest do
  @moduledoc """
  A link's revocation is one transaction, and it fails closed.

  The link's status, the end of its guests and the renders that close both
  ends are one commit. A guest whose end is refused does not stop it: the
  link and the other guests end, the answer is the same, and the render the
  revoke queued for that guest's node closes it while its guest row is still
  active.

  What happens across two real transactions, a revoke stopped part of the way
  and a guest asked for while a revoke is under way, is in
  `Sixnet.Overlay.OrgLinksConcurrencyTest`.

  Not `async`: some tests add a trigger or a constraint to a table, which
  holds a lock on that table until the test's transaction ends.
  """

  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import ExUnit.CaptureLog
  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Repo

  # A refused guest is logged at error. Kept off the console unless a test
  # fails.
  @moduletag capture_log: true

  defp actor, do: Actor.system(:test)

  defp status(%{id: id, __struct__: schema}), do: Repo.get!(schema, id).status

  defp check(ctx, host) do
    call!(
      ctx.cred,
      :get,
      "/networks/#{ctx.acme}/check?from=#{ctx.ada_laptop}&to=#{host}&port=5432&proto=tcp",
      200
    )["allowed"]
  end

  describe "a revoke" do
    test "ends the link and its guests and queues a render of both ends" do
      ctx = linked!(hosts: 2)
      [db, cache] = ctx.hosts
      before = queued()

      assert {:ok, %OrgLink{status: :revoked}} =
               OrgLinks.revoke(actor(), ctx.acme_org, ctx.link_id)

      assert status(ctx.link) == :revoked
      assert Enum.map(ctx.guests, &status/1) == [:inactive, :inactive]

      # The consumer's member, and both of the provider's hosts, which hold no
      # active grant in the consumer any more.
      nodes = queued_since(before)
      assert ctx.ada_laptop in nodes
      assert db in nodes
      assert cache in nodes
    end

    test "answers 200 through the API, from either side", %{} do
      ctx = linked!()

      answer = call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
      assert answer["status"] == "revoked"
      assert Enum.map(ctx.guests, &status/1) == [:inactive]

      # Asked again, of a link already revoked: the same answer.
      again = call!(ctx.cred, :delete, "/networks/#{ctx.acme}/links/#{ctx.link_id}", 200)
      assert again["status"] == "revoked"
    end

    test "of a link that was only offered writes no event and queues nothing" do
      ctx = linked!()
      {:ok, _revoked} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)

      {:ok, offered, _token} = OrgLinks.offer(actor(), ctx.partner_org, ctx.acme_org.slug)
      before = emptied_queue()
      events = grant_events()

      assert {:ok, %OrgLink{status: :revoked}} =
               OrgLinks.revoke(actor(), ctx.acme_org, offered.id)

      assert queued_since(before) == []
      assert grant_events() == events
    end

    test "of a link already revoked, with no guest left, queues nothing" do
      ctx = linked!()
      {:ok, _revoked} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)
      before = emptied_queue()

      assert {:ok, %OrgLink{status: :revoked}} =
               OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)

      assert queued_since(before) == []
    end

    test "queues a render of a node the provider exports that has no guest yet" do
      ctx = linked!()

      # Tagged, so exported, by a writer that is stopped before it makes the
      # guest.
      newcomer = node!(ctx.partner, %{machine_id: machine!(ctx.cred, ctx.partner)})

      stopped_at(
        fn meta ->
          meta.source == "org_links" and meta.query =~ ~s("provider_org_id" = ) and
            not (meta.query =~ "JOIN")
        end,
        fn ->
          Grants.set_tags(
            Actor.new(:user, id: ctx.ops_id, network_id: ctx.partner, role: :manage),
            newcomer,
            ctx.partner,
            ["tag:shared-db"]
          )
        end
      )

      assert grant(newcomer, ctx.acme) == nil
      before = emptied_queue()

      assert {:ok, %OrgLink{status: :revoked}} =
               OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)

      assert newcomer in queued_since(before)
    end

    test "of an active link with no guest at all still queues both ends" do
      ctx = linked!()
      [host] = ctx.hosts
      [guest] = ctx.guests

      # Ended behind the link's back: the link is active and the host is still
      # exported, with no guest.
      {:ok, _ended} = Grants.deactivate_link_guest(actor(), guest, "test")
      before = emptied_queue()

      assert {:ok, %OrgLink{status: :revoked}} =
               OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)

      nodes = queued_since(before)
      assert ctx.ada_laptop in nodes
      assert host in nodes
    end

    test "queues a render of a guest's node that the provider no longer exports" do
      ctx = linked!()
      [host] = ctx.hosts
      [guest] = ctx.guests

      # The export is withdrawn by a writer stopped before it ends the guest:
      # the host is one of nobody's nodes once the revoke has ended the guest,
      # neither the consumer's nor among the exports.
      stopped_at(
        fn meta ->
          meta.source == "org_links" and meta.query =~ ~s("provider_org_id" = ) and
            not (meta.query =~ "JOIN")
        end,
        fn -> Sixnet.Overlay.Policies.set(actor(), ctx.partner_org, export_nothing()) end
      )

      assert status(guest) == :active
      before = emptied_queue()

      assert {:ok, %OrgLink{status: :revoked}} =
               OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)

      assert status(guest) == :inactive
      assert host in queued_since(before)
    end

    test "is not found from an organization the link does not join" do
      ctx = linked!()
      stranger = Repo.get!(Sixnet.Overlay.Network, network!(ctx.cred))

      assert {:error, :not_found} = OrgLinks.revoke(actor(), stranger, ctx.link_id)
      assert status(ctx.link) == :active
    end
  end

  describe "a guest whose end the application refuses" do
    test "is left, and the link and the other guests end all the same" do
      ctx = linked!(hosts: 3)
      [first, refusing, last] = ctx.guests
      spoil!(refusing)

      {answer, reported} =
        refusals(fn -> OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id) end)

      assert {:ok, %OrgLink{status: :revoked}} = answer
      assert status(ctx.link) == :revoked
      assert status(first) == :inactive
      assert status(last) == :inactive
      assert status(refusing) == :active

      # Counted once, with the link and the node.
      assert [{%{count: 1}, metadata}] = reported
      assert metadata.source == :revoke
      assert metadata.link_id == ctx.link_id
      assert metadata.node_id == refusing.node_id
      assert %Ecto.Changeset{valid?: false} = metadata.reason
    end

    test "is logged at error with its link and its node" do
      ctx = linked!()
      [refusing] = ctx.guests
      spoil!(refusing)

      log =
        capture_log([level: :error], fn ->
          assert {:ok, _revoked} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)
        end)

      assert log =~ "a link guest's write was refused (revoke)"
      assert log =~ "link=#{ctx.link_id}"
      assert log =~ "node=#{refusing.node_id}"
    end

    test "answers 200 through the API" do
      ctx = linked!()
      [refusing] = ctx.guests
      spoil!(refusing)

      capture_log(fn ->
        answer = call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
        assert answer["status"] == "revoked"
      end)

      assert status(refusing) == :active
    end

    test "has its host closed by the revoke's own renders, with its row still active" do
      ctx = linked!(hosts: 2)
      [host, _other] = ctx.hosts
      [refusing, _ended] = ctx.guests
      address = guest_address(refusing)
      spoil!(refusing)

      # Before: the host admits the consumer's member on the guest address.
      assert [%{"port_ranges" => [[5432, 5432]]}] = admits(host, address)
      assert check(ctx, host)

      before = queued()
      capture_log(fn -> {:ok, _} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id) end)
      assert status(refusing) == :active

      # Only what the revoke itself queued is run.
      nodes = queued_since(before)
      assert host in nodes
      for node <- nodes, do: render(node)

      assert admits(host, address) == []
      assert admits(ctx.ada_laptop, address) == []
      refute check(ctx, host)
    end

    test "is ended by a second revoke once nothing refuses it" do
      ctx = linked!()
      [refusing] = ctx.guests
      spoil!(refusing)
      capture_log(fn -> {:ok, _} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id) end)
      assert status(refusing) == :active

      mend!(refusing)
      before = emptied_queue()

      assert {:ok, %OrgLink{status: :revoked}} =
               OrgLinks.revoke(actor(), ctx.acme_org, ctx.link_id)

      assert status(refusing) == :inactive
      assert refusing.node_id in queued_since(before)
    end
  end

  describe "a guest whose end the database refuses" do
    # Each way arrives as a different error; all three are one guest's
    # refusal, rolled back to its savepoint.
    for {how, refuse, error} <- [
          {"with a trigger that raises", :refuse_in_the_database!, Postgrex.Error},
          {"with a constraint no changeset declares", :constrain!, Ecto.ConstraintError},
          {"by turning the row's update away", :turn_away!, Ecto.StaleEntryError}
        ] do
      test "#{how}, is left, and the link and the other guests end all the same" do
        ctx = linked!(hosts: 3)
        [first, refusing, last] = ctx.guests
        apply(Sixnet.OrgLinkFixtures, unquote(refuse), [refusing])
        events = grant_events()

        {answer, reported} =
          refusals(fn ->
            capture_log(fn ->
              send(self(), {:answer, OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)})
            end)

            assert_received {:answer, answer}
            answer
          end)

        assert {:ok, %OrgLink{status: :revoked}} = answer
        assert status(ctx.link) == :revoked
        assert status(first) == :inactive
        assert status(last) == :inactive
        assert status(refusing) == :active

        # The two that ended, and nothing of the one that did not.
        assert grant_events() == events + 2

        assert [{%{count: 1}, %{node_id: node_id, reason: %unquote(error){}}}] = reported
        assert node_id == refusing.node_id

        # The renders the same transaction queued are there, the refusing
        # guest's host among them.
        assert refusing.node_id in Enum.map(queued(), &elem(&1, 1))
      end
    end
  end

  describe "a sync" do
    test "that changes no guest still queues both ends, for the ports may have changed" do
      ctx = linked!()
      [host] = ctx.hosts
      events = grant_events()
      before = emptied_queue()

      assert :ok = OrgLinks.sync_link(actor(), ctx.link)

      assert grant_events() == events
      nodes = queued_since(before)
      assert ctx.ada_laptop in nodes
      assert host in nodes
    end
  end

  describe "a sync of a link that exports nothing and has no guest" do
    test "still queues the consumer's nodes, as it always has" do
      ctx = linked!()

      call!(ctx.cred, :put, "/networks/#{ctx.partner}/policy", 200, %{policy: export_nothing()})
      [guest] = ctx.guests
      assert status(guest) == :inactive
      events = grant_events()
      before = emptied_queue()

      assert :ok = OrgLinks.sync_link(actor(), ctx.link)

      assert grant_events() == events
      assert ctx.ada_laptop in queued_since(before)
    end
  end

  describe "ensure_link_guest/5" do
    test "makes no guest under a link that has been revoked" do
      ctx = linked!()
      [host] = ctx.hosts
      {:ok, _revoked} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)
      events = grant_events()

      assert {:error, :link_not_active} =
               Grants.ensure_link_guest(
                 actor(),
                 host,
                 ctx.acme_org,
                 ctx.link_id,
                 {"db", "partner"}
               )

      assert grant_events() == events
      assert grant(host, ctx.acme).status == :inactive
    end

    test "makes no guest when a sync runs with a link it read before the revoke" do
      ctx = linked!()
      [guest] = ctx.guests
      stale = Repo.preload(ctx.link, [:provider_org, :consumer_org])
      assert stale.status == :active

      {:ok, _revoked} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)
      events = grant_events()

      # Not a refusal either: nothing is reported for a link that went away.
      {:ok, reported} = refusals(fn -> OrgLinks.sync_link(actor(), stale) end)

      assert reported == []
      assert grant_events() == events
      assert status(guest) == :inactive
    end

    test "makes no guest in an organization the link does not lead into" do
      ctx = linked!()
      [host] = ctx.hosts
      other = Repo.get!(Sixnet.Overlay.Network, network!(ctx.cred))

      assert {:error, :link_not_active} =
               Grants.ensure_link_guest(actor(), host, other, ctx.link_id, {"db", "partner"})

      assert grant(host, other.id) == nil
    end
  end

  describe "deactivate_link_guest/4" do
    test "queues the guest's own node as well as the consumer's" do
      ctx = linked!()
      [guest] = ctx.guests
      before = queued()

      assert {:ok, %{status: :inactive}} = Grants.deactivate_link_guest(actor(), guest, "test")

      nodes = queued_since(before)
      assert guest.node_id in nodes
      assert ctx.ada_laptop in nodes
    end

    # A guest read under one link and taken over by another before its end.
    defp taken_over!(ctx) do
      [stale] = ctx.guests
      spoil!(stale)
      capture_log(fn -> {:ok, _} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id) end)
      mend!(stale)
      assert status(stale) == :active

      {:ok, newer, token} = OrgLinks.offer(actor(), ctx.partner_org, ctx.acme_org.slug)
      {:ok, _active} = OrgLinks.accept(actor(), ctx.acme_org, token)
      assert %{status: :active, link_id: link_id} = Repo.get!(Sixnet.Overlay.NodeGrant, stale.id)
      assert link_id == newer.id
      {stale, newer}
    end

    for only <- [:stray, :under_link] do
      test "with only: #{inspect(only)}, leaves a guest another link has taken over" do
        ctx = linked!()
        {stale, newer} = taken_over!(ctx)
        events = grant_events()
        before = emptied_queue()

        assert {:ok, :left} =
                 Grants.deactivate_link_guest(actor(), stale, "test", only: unquote(only))

        assert %{status: :active, link_id: link_id} =
                 Repo.get!(Sixnet.Overlay.NodeGrant, stale.id)

        assert link_id == newer.id
        assert grant_events() == events
        assert queued_since(before) == []
      end
    end

    test "with no :only, ends the guest whichever link holds it now" do
      ctx = linked!()
      {stale, _newer} = taken_over!(ctx)

      assert {:ok, %{status: :inactive}} = Grants.deactivate_link_guest(actor(), stale, "test")
    end

    test "with only: :stray, leaves a guest whose link is active" do
      ctx = linked!()
      [guest] = ctx.guests
      events = grant_events()

      assert {:ok, :left} = Grants.deactivate_link_guest(actor(), guest, "test", only: :stray)
      assert status(guest) == :active
      assert grant_events() == events

      # Under the link it was read under, it is still this caller's to end.
      assert {:ok, %{status: :inactive}} =
               Grants.deactivate_link_guest(actor(), guest, "test", only: :under_link)
    end

    test "with :only, leaves a guest that has been ended meanwhile" do
      ctx = linked!()
      [guest] = ctx.guests
      {:ok, _ended} = Grants.deactivate_link_guest(actor(), guest, "test")
      events = grant_events()

      for only <- [:stray, :under_link] do
        assert {:ok, :left} = Grants.deactivate_link_guest(actor(), guest, "test", only: only)
      end

      assert grant_events() == events
    end
  end

  describe "deactivate_link_guest_under_savepoint/3" do
    test "refuses to run outside a transaction" do
      ctx = linked!()
      [guest] = ctx.guests

      # The sandbox's own transaction is not one the repository reports.
      assert_raise ArgumentError, ~r/must run inside a transaction/, fn ->
        Grants.deactivate_link_guest_under_savepoint(actor(), guest, "test")
      end
    end

    test "leaves the transaction usable after a refusal, and nothing of the refused end in it" do
      ctx = linked!()
      [guest] = ctx.guests
      spoil!(guest)
      events = grant_events()

      assert {:ok, :carried_on} =
               Repo.transact(fn ->
                 :ok = Grants.lock_org(Sixnet.Overlay.NodeGrantEvent, ctx.acme)

                 assert {:error, %Ecto.Changeset{}} =
                          Grants.deactivate_link_guest_under_savepoint(actor(), guest, "test")

                 # A statement after the refusal runs.
                 assert %{rows: [[1]]} = Repo.query!("SELECT 1")
                 {:ok, :carried_on}
               end)

      # The `deactivated` the append inserted before its projection refused
      # went with the savepoint.
      assert grant_events() == events
      assert status(guest) == :active
    end

    test "ends the guest and queues no render: its caller queues them all at once" do
      ctx = linked!()
      [guest] = ctx.guests
      before = emptied_queue()

      assert {:ok, :ok} =
               Repo.transact(fn ->
                 :ok = Grants.lock_org(Sixnet.Overlay.NodeGrantEvent, ctx.acme)
                 {:ok, Grants.deactivate_link_guest_under_savepoint(actor(), guest, "test")}
               end)

      assert status(guest) == :inactive
      assert queued_since(before) == []
    end

    test "writes nothing for a guest that was not active when its caller read it" do
      ctx = linked!()
      [guest] = ctx.guests
      {:ok, ended} = Grants.deactivate_link_guest(actor(), guest, "test")
      events = grant_events()

      assert {:ok, :ok} =
               Repo.transact(fn ->
                 {:ok, Grants.deactivate_link_guest_under_savepoint(actor(), ended, "test")}
               end)

      assert grant_events() == events
    end

    test "does not catch what is raised that is no refused write" do
      ctx = linked!()
      [guest] = ctx.guests

      # An actor the ledger cannot read is a caller's mistake, not a refusal.
      assert_raise KeyError, fn ->
        Repo.transact(fn ->
          {:ok, Grants.deactivate_link_guest_under_savepoint(%{}, guest, "test")}
        end)
      end

      assert status(guest) == :active
    end
  end
end
