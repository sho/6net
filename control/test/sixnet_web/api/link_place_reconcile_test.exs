defmodule SixnetWeb.Api.LinkPlaceReconcileTest do
  @moduledoc """
  A device that is in an organisation by a link is there because another
  organisation exports it, and it stays for as long as the export and the
  link do (docs/policy.md, "Links between organisations").

  So its place there is the link's to make and to end, and not its owner's
  memberships': `Sixnet.Overlay.UserGrants`, which makes a person's devices'
  places follow the person, neither ends that place where the person is no
  member nor brings it back where they are one. A person who is exported is
  ordinarily no member of the organisation they are exported to.

  Nor is such a place one the device is served from: whether the control
  channel is refused because an organisation is closed is asked of the
  device's own places.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OrgLinkFixtures
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo

  # The provider exports a machine's server and a person's phone to the
  # consumer, and there is a third organisation, which neither is in.
  setup do
    ctx = linked!()
    phone = node!(ctx.partner, %{user_id: ctx.ops_id})
    tag!(ctx, phone)

    other = network!(ctx.cred)
    gateway_fixture(Actor.new(:user, id: ctx.ada_id, network_id: other, role: :manage))
    settle()

    [server] = ctx.hosts
    Map.merge(ctx, %{phone: phone, server: server, other: other, ops: ctx.ops_id})
  end

  # The kinds of the events of a node's place in an organisation, in order.
  defp story(node, organization) do
    %NodeGrant{id: id} = Repo.get_by!(NodeGrant, node_id: node, organization_id: organization)

    Repo.all(
      from(e in NodeGrantEvent,
        where: e.node_grant_id == ^id,
        order_by: e.seq,
        select: {e.kind, e.payload["reason"]}
      )
    )
  end

  defp check(ctx, host) do
    query = URI.encode_query(%{from: ctx.ada_laptop, to: host, port: 5432})
    call!(ctx.cred, :get, "/networks/#{ctx.acme}/check?#{query}", 200)
  end

  # The device is in the consumer by the link as it was made, and the
  # consumer reaches it there.
  defp stands!(ctx, host) do
    link = ctx.link_id
    settle()

    assert %NodeGrant{status: :active, link_id: ^link} = guest = guest!(host, ctx.acme)
    assert story(host, ctx.acme) == [{"granted", nil}]
    assert %{"allowed" => true} = check(ctx, host)
    assert [%{"port_ranges" => [[5432, 5432]]}] = admits(host, guest_address(guest))
    assert %{"status" => "active"} = node_in(ctx, ctx.acme, host, 200)
  end

  # Ended there, as the consumer sees it.
  defp gone!(ctx, host) do
    settle()

    assert %NodeGrant{status: :inactive} = guest!(host, ctx.acme)
    assert %{"allowed" => false} = check(ctx, host)
  end

  defp node_in(ctx, network, node, status),
    do: call!(ctx.cred, :get, "/networks/#{network}/nodes/#{node}", status)

  defp member(ctx, network, person),
    do: call!(ctx.cred, :put, "/networks/#{network}/members/#{person}", 200)

  defp no_member(ctx, network, person),
    do: call(ctx.cred, :delete, "/networks/#{network}/members/#{person}")

  defp sweep, do: OrgLinks.sweep(Actor.system(:link_sweep))

  # What a person's reconcile did to a link's place before it was left to the
  # link, and so what the rows of an installation may hold: an end that says
  # the membership ended, written by the same writer for the same actor.
  defp ended_as_before!(ctx, host) do
    actor = Actor.system(:overlay_membership, network_id: ctx.acme)
    {:ok, _ended} = Grants.deactivate(actor, guest!(host, ctx.acme), "membership ended")
    :ok
  end

  describe "a place a link made is not ended by its owner's memberships" do
    test "the scene: both exported devices are in the consumer by the link", ctx do
      for host <- [ctx.phone, ctx.server], do: stands!(ctx, host)
    end

    test "the owner's reconcile leaves it, however often it runs, and the sweep has nothing to mend",
         ctx do
      for _ <- 1..2 do
        assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(ctx.ops)
        for host <- [ctx.phone, ctx.server], do: stands!(ctx, host)
        assert %{made: 0, ended: 0, refused: 0, failed: 0} = sweep()
      end
    end

    test "a membership written for the owner in another organisation leaves it", ctx do
      member(ctx, ctx.other, ctx.ops)
      assert_enqueued(worker: UserGrantWorker, args: %{user_id: ctx.ops})
      assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.ops})

      # The reconcile ran: the phone has its own place where its owner now is.
      assert %NodeGrant{status: :active, link_id: nil} = grant(ctx.phone, ctx.other)
      for host <- [ctx.phone, ctx.server], do: stands!(ctx, host)
    end

    test "a membership of the owner's ended in another organisation leaves it, in the request",
         ctx do
      member(ctx, ctx.other, ctx.ops)
      assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.ops})

      assert %{status: status} = no_member(ctx, ctx.other, ctx.ops)
      assert status in 200..299

      # The removal reconciles before it answers: the phone's own place there
      # has ended, with no job run.
      assert %NodeGrant{status: :inactive, link_id: nil} = grant(ctx.phone, ctx.other)
      assert {"deactivated", "membership ended"} = List.last(story(ctx.phone, ctx.other))
      for host <- [ctx.phone, ctx.server], do: stands!(ctx, host)
    end

    test "the owner joining the consumer and leaving it again leaves it, in the request", ctx do
      member(ctx, ctx.acme, ctx.ops)
      assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.ops})
      for host <- [ctx.phone, ctx.server], do: stands!(ctx, host)

      assert %{status: status} = no_member(ctx, ctx.acme, ctx.ops)
      assert status in 200..299

      # The link and the export stand, and so does the place they made.
      for host <- [ctx.phone, ctx.server], do: stands!(ctx, host)
      assert %{made: 0, ended: 0, refused: 0, failed: 0} = sweep()
    end

    test "another device of the owner's joining leaves it", ctx do
      tablet = node!(ctx.partner, %{user_id: ctx.ops})
      assert {:ok, %{ended: []}} = UserGrants.reconcile(ctx.ops)

      assert %NodeGrant{status: :active} = grant(tablet, ctx.partner)
      assert grant(tablet, ctx.acme) == nil
      stands!(ctx, ctx.phone)
    end
  end

  describe "a place a link made that is active is answered as it stands" do
    # What a registration's grant comes to, for a machine's device and for a
    # person's whose owner is a member there: the place that is there already,
    # and not a job with nothing left to grant.
    test "to the grant a registration owes, and nothing is written", ctx do
      member(ctx, ctx.acme, ctx.ops)

      for host <- [ctx.server, ctx.phone] do
        assert outcome(host, ctx.acme) == :granted
        stands!(ctx, host)
      end
    end

    test "to whoever asks for it", ctx do
      actor = Actor.system(:overlay_head, network_id: ctx.acme)
      consumer = Repo.get!(Network, ctx.acme)

      for host <- [ctx.server, ctx.phone] do
        %NodeGrant{id: id, host_index: index, link_id: link} = grant(host, ctx.acme)

        assert {:ok, %NodeGrant{id: ^id, host_index: ^index, link_id: ^link, status: :active}} =
                 Grants.ensure(actor, Repo.get!(Node, host), consumer)

        stands!(ctx, host)
      end
    end

    # Runs the job and answers the outcome it reports.
    defp outcome(node, organization) do
      test = self()
      handler = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler,
        [:sixnet, :overlay, :grant],
        fn _event, _measurements, meta, _config ->
          if meta.node_id == node, do: send(test, {handler, meta.outcome})
        end,
        nil
      )

      job = %{node_id: node, organization_id: organization, registered_event_id: nil}
      assert :ok = perform_job(GrantWorker, job)
      :telemetry.detach(handler)
      assert_received {^handler, outcome}
      outcome
    end
  end

  describe "a close ends no link's place, and refuses a device by its own places" do
    setup ctx do
      %{
        credentials: for(id <- [ctx.phone, ctx.server], into: %{}, do: {id, node_credential!(id)})
      }
    end

    test "the provider closed: both devices are refused until it reopens", ctx do
      for host <- [ctx.phone, ctx.server], do: admitted!(ctx, host)

      close!(ctx, ctx.partner)

      for host <- [ctx.phone, ctx.server] do
        refused!(ctx, host)
        left!(ctx, host)
        assert %{"allowed" => false} = check(ctx, host)
      end

      # Nor does anything that runs meanwhile end it, or let the device in.
      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(ctx.ops)
      assert %{made: 0, ended: 0} = sweep()
      for host <- [ctx.phone, ctx.server], do: refused!(ctx, host)

      reopen!(ctx, ctx.partner)

      for host <- [ctx.phone, ctx.server] do
        admitted!(ctx, host)
        stands!(ctx, host)
      end
    end

    test "the provider closed, the owner in a third organisation: the phone is served from there, until that closes too",
         ctx do
      member(ctx, ctx.other, ctx.ops)
      assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.ops})

      close!(ctx, ctx.partner)
      admitted!(ctx, ctx.phone)
      # A machine is one organisation's, and that one is closed.
      refused!(ctx, ctx.server)

      close!(ctx, ctx.other)
      refused!(ctx, ctx.phone)
      for host <- [ctx.phone, ctx.server], do: left!(ctx, host)

      reopen!(ctx, ctx.other)
      admitted!(ctx, ctx.phone)
      refused!(ctx, ctx.server)

      reopen!(ctx, ctx.partner)

      for host <- [ctx.phone, ctx.server] do
        admitted!(ctx, host)
        stands!(ctx, host)
      end
    end

    for third? <- [false, true] do
      test "the consumer closed, the owner in a third organisation: #{third?}: neither device is refused",
           ctx do
        if unquote(third?) do
          member(ctx, ctx.other, ctx.ops)
          assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.ops})
        end

        close!(ctx, ctx.acme)

        for host <- [ctx.phone, ctx.server] do
          admitted!(ctx, host)
          left!(ctx, host)
          assert %{"allowed" => false} = check(ctx, host)
        end

        reopen!(ctx, ctx.acme)

        for host <- [ctx.phone, ctx.server] do
          admitted!(ctx, host)
          stands!(ctx, host)
        end
      end
    end

    defp close!(ctx, network) do
      call!(ctx.cred, :put, "/networks/#{network}/closure", 200)
      settle()
    end

    defp reopen!(ctx, network) do
      call!(ctx.cred, :delete, "/networks/#{network}/closure", 200)
      settle()
    end

    # The link's place is active still, and was never ended.
    defp left!(ctx, host) do
      assert %NodeGrant{status: :active} = guest!(host, ctx.acme)
      assert story(host, ctx.acme) == [{"granted", nil}]
    end

    defp admitted!(ctx, host) do
      assert {:ok, %Node{id: ^host}} = Overlay.node_for_control(host, ctx.credentials[host])
      assert control_closed(ctx, host) == [false, false]
    end

    defp refused!(ctx, host) do
      assert {:error, :organization_closed} =
               Overlay.node_for_control(host, ctx.credentials[host])

      assert control_closed(ctx, host) == [true, true]
    end

    # As the tenant reads it of the device, and as it is answered when the
    # device presents its credential.
    defp control_closed(ctx, host) do
      verify = %{credential: ctx.credentials[host]}

      for answer <- [
            call!(ctx.cred, :get, "/nodes/#{host}", 200),
            call!(ctx.cred, :post, "/nodes/#{host}/verify-credential", 200, verify)
          ],
          do: answer["control_closed"]
    end
  end

  describe "it ends when what the link stands on goes" do
    test "the owner leaves the provider and stays in another organisation: its place in the provider ends, and the link's with it",
         ctx do
      member(ctx, ctx.other, ctx.ops)
      assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.ops})

      assert %{status: status} = no_member(ctx, ctx.partner, ctx.ops)
      assert status in 200..299

      assert %NodeGrant{status: :inactive} = grant(ctx.phone, ctx.partner)
      assert %NodeGrant{status: :active} = grant(ctx.phone, ctx.other)
      assert %Node{status: :active} = Repo.get!(Node, ctx.phone)

      assert story(ctx.phone, ctx.acme) ==
               [{"granted", nil}, {"deactivated", "provider node deactivated"}]

      gone!(ctx, ctx.phone)
      stands!(ctx, ctx.server)

      # And it stays ended: the export no longer names it.
      assert %{made: 0} = sweep()
      gone!(ctx, ctx.phone)
    end

    test "the owner's last membership ends: the device is let go, and the place with it", ctx do
      assert %{status: status} = no_member(ctx, ctx.partner, ctx.ops)
      assert status in 200..299

      assert %Node{status: :revoked} = Repo.get!(Node, ctx.phone)
      gone!(ctx, ctx.phone)
      stands!(ctx, ctx.server)

      assert %{made: 0} = sweep()
      gone!(ctx, ctx.phone)
    end
  end

  describe "a place a link made is not brought back by its owner's memberships" do
    # An ended place is still the link's, whatever ended it and whatever has
    # become of the link: its owner's memberships bring none back.
    test "ended as a membership's end, its link revoked since, it stays ended when its owner joins the consumer",
         ctx do
      ended_as_before!(ctx, ctx.phone)
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
      before = story(ctx.phone, ctx.acme)
      assert {"deactivated", "membership ended"} = List.last(before)

      member(ctx, ctx.acme, ctx.ops)
      assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.ops})
      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(ctx.ops)

      # Nor does the grant a registration of the device would owe there.
      job = %{node_id: ctx.phone, organization_id: ctx.acme, registered_event_id: nil}
      assert :ok = perform_job(GrantWorker, job)

      assert story(ctx.phone, ctx.acme) == before
      gone!(ctx, ctx.phone)
      assert %{made: 0, ended: 0} = sweep()
      assert story(ctx.phone, ctx.acme) == before
    end

    test "ended as a membership's end under a link that stands, it is the sweep that brings it back",
         ctx do
      link = ctx.link_id
      ended_as_before!(ctx, ctx.phone)
      before = story(ctx.phone, ctx.acme)

      member(ctx, ctx.acme, ctx.ops)
      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(ctx.ops)
      assert story(ctx.phone, ctx.acme) == before
      gone!(ctx, ctx.phone)

      assert %{made: 1, ended: 0} = sweep()
      assert story(ctx.phone, ctx.acme) == before ++ [{"reactivated", nil}]
      assert %NodeGrant{status: :active, link_id: ^link} = guest!(ctx.phone, ctx.acme)
      settle()
      assert %{"allowed" => true} = check(ctx, ctx.phone)
    end

    test "a machine's, ended with its link: the grant a registration owes does not bring it back",
         ctx do
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
      before = story(ctx.server, ctx.acme)
      assert {"deactivated", "link revoked"} = List.last(before)

      job = %{node_id: ctx.server, organization_id: ctx.acme, registered_event_id: nil}
      assert :ok = perform_job(GrantWorker, job)

      actor = Actor.system(:overlay_head, network_id: ctx.acme)
      [node, consumer] = [Repo.get!(Node, ctx.server), Repo.get!(Network, ctx.acme)]
      assert {:error, :obsolete} = Grants.ensure(actor, node, consumer)

      assert story(ctx.server, ctx.acme) == before
      gone!(ctx, ctx.server)
    end

    test "a place of its own that a membership's end ended is brought back as it always was",
         ctx do
      member(ctx, ctx.other, ctx.ops)
      assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.ops})
      assert %{status: status} = no_member(ctx, ctx.other, ctx.ops)
      assert status in 200..299
      assert %NodeGrant{status: :inactive} = grant(ctx.phone, ctx.other)

      member(ctx, ctx.other, ctx.ops)
      assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.ops})

      assert %NodeGrant{status: :active, link_id: nil} = grant(ctx.phone, ctx.other)

      assert story(ctx.phone, ctx.other) ==
               [{"granted", nil}, {"deactivated", "membership ended"}, {"reactivated", nil}]

      stands!(ctx, ctx.phone)
    end
  end
end
