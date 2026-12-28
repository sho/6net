defmodule Sixnet.Overlay.OrgLinksCloseTest do
  @moduledoc """
  A network that is closed, or reopened, while a link joins it to another.

  The link and its guests are left as they are, and the render leaves the
  link out for as long as either end is closed. So the close and the reopen
  have to queue a render of both ends. The consumer's close always did. The
  provider's close queued the provider's own nodes only, and the consumer's
  members kept their paths to the provider's hosts in their Worlds.

  That a close's renders are queued by its own commit is in
  `Sixnet.Overlay.OrgLinksConcurrencyTest`.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.Roster
  alias Sixnet.Repo

  defp close!(network_id),
    do: {:ok, _closed} = Roster.close_network(Repo.get!(Network, network_id))

  defp reopen!(network_id),
    do: {:ok, _reopened} = Roster.reopen_network(Repo.get!(Network, network_id))

  # Runs what `fun` queued, and nothing else, and answers the nodes it queued.
  defp run(fun) do
    before = emptied_queue()
    fun.()
    nodes = queued_since(before)
    for node <- nodes, do: render(node)
    nodes
  end

  # Everything a node's World says of an address: a rule to or from it, a
  # name for it.
  defp mentions(node_id, address) do
    world = Store.latest_world(node_id).rendered

    for key <- ["filters", "dns"],
        entry <- world[key],
        inspect(entry) =~ address,
        do: {key, entry}
  end

  defp revision(node_id), do: Store.latest_world(node_id).rendered["revision"]

  defp check(ctx, host) do
    call!(
      ctx.cred,
      :get,
      "/networks/#{ctx.acme}/check?from=#{ctx.ada_laptop}&to=#{host}&port=5432&proto=tcp",
      200
    )
  end

  defp status(%{id: id, __struct__: schema}), do: Repo.get!(schema, id).status

  describe "the provider's network is closed" do
    test "the consumer's member is rendered by the close, and loses the path and the name" do
      ctx = linked!()
      [host] = ctx.hosts
      [guest] = ctx.guests
      address = guest_address(guest)

      assert [{"dns", _name}, {"filters", %{"port_ranges" => [[5432, 5432]]}}] =
               Enum.sort(mentions(ctx.ada_laptop, address))

      assert check(ctx, host)["allowed"]

      rendered = run(fn -> close!(ctx.partner) end)

      assert ctx.ada_laptop in rendered
      assert mentions(ctx.ada_laptop, address) == []

      # Nothing is ended: the link and the guest are as they were.
      assert status(ctx.link) == :active
      assert status(guest) == :active
    end

    test "`check` answers what it answered before this was rendered" do
      ctx = linked!()
      [host] = ctx.hosts

      # The close as it was: the provider's own nodes rendered, and the
      # consumer's member not.
      before = emptied_queue()
      close!(ctx.partner)
      asked_before = check(ctx, host)
      assert %{"allowed" => false, "reason" => "no_grant"} = asked_before

      for node <- queued_since(before), do: render(node)
      assert check(ctx, host) == asked_before
    end

    test "a reopen renders the member again, and the path and the name are back" do
      ctx = linked!()
      [guest] = ctx.guests
      address = guest_address(guest)
      whole = mentions(ctx.ada_laptop, address)

      run(fn -> close!(ctx.partner) end)
      assert mentions(ctx.ada_laptop, address) == []

      rendered = run(fn -> reopen!(ctx.partner) end)

      assert ctx.ada_laptop in rendered
      assert mentions(ctx.ada_laptop, address) == whole
    end

    test "every node with a place in the consumer is queued, once" do
      ctx = linked!()
      [host] = ctx.hosts
      other = another_provider!(ctx)
      settle()

      in_the_consumer =
        Repo.all(
          from(g in NodeGrant,
            where: g.organization_id == ^ctx.acme and g.status == :active,
            select: g.node_id
          )
        )

      before = emptied_queue()
      close!(ctx.partner)
      queued = for {_id, node} <- queued() -- before, do: node

      assert queued == Enum.uniq(queued)
      assert Enum.sort(in_the_consumer -- queued) == []

      # The member, the provider's own host, and the host another provider
      # exports into the same consumer.
      assert ctx.ada_laptop in queued
      assert host in queued
      assert other.host in queued
    end

    # The reopen has as much to put back as the close took away, at both
    # ends: were only the provider's own nodes rendered, its host would
    # admit the member again while the member had no rule for the host.
    test "every node with a place in the consumer is queued by the reopen too, once, and both ends have the path back" do
      ctx = linked!()
      [host] = ctx.hosts
      [guest] = ctx.guests
      address = guest_address(guest)
      other = another_provider!(ctx)
      settle()
      whole = mentions(ctx.ada_laptop, address)
      assert [{"filters", _rule}, {"dns", _name}] = whole
      assert [%{"port_ranges" => [[5432, 5432]]}] = admits(host, address)

      in_the_consumer =
        Repo.all(
          from(g in NodeGrant,
            where: g.organization_id == ^ctx.acme and g.status == :active,
            select: g.node_id
          )
        )

      run(fn -> close!(ctx.partner) end)
      assert mentions(ctx.ada_laptop, address) == []
      assert admits(host, address) == []

      before = emptied_queue()
      reopen!(ctx.partner)
      queued = for {_id, node} <- queued() -- before, do: node

      assert queued == Enum.uniq(queued)
      assert Enum.sort(in_the_consumer -- queued) == []
      assert ctx.ada_laptop in queued
      assert host in queued
      assert other.host in queued

      for node <- queued, do: render(node)
      assert [%{"port_ranges" => [[5432, 5432]]}] = admits(host, address)
      assert mentions(ctx.ada_laptop, address) == whole
    end

    test "a node whose place in the consumer has ended is not queued" do
      ctx = linked!()

      {:ok, _ended} =
        Grants.deactivate(Actor.system(:test), grant(ctx.ada_laptop, ctx.acme), "left")

      settle()

      before = emptied_queue()
      close!(ctx.partner)

      refute ctx.ada_laptop in queued_since(before)
    end

    test "the provider's own host keeps its guest address and loses the rule to it" do
      ctx = linked!()
      [host] = ctx.hosts
      [guest] = ctx.guests
      address = guest_address(guest)
      assert [%{"port_ranges" => [[5432, 5432]]}] = admits(host, address)

      assert host in run(fn -> close!(ctx.partner) end)

      # Its only live place is the guest place, so it is not rendered whole.
      # The World it has is written again cut down to what a whole render
      # would write, and a closed provider exports the host to nobody. The
      # guest place is live, so the address stays.
      assert admits(host, address) == []
      assert address in Store.latest_world(host).rendered["addresses"]

      # Open again, it is rendered whole and has the rule back.
      assert host in run(fn -> reopen!(ctx.partner) end)
      assert [%{"port_ranges" => [[5432, 5432]]}] = admits(host, address)
    end
  end

  describe "a network with no active link is closed" do
    setup do
      ctx = linked!()

      own = fn network_id ->
        Repo.all(
          from(g in NodeGrant,
            where: g.organization_id == ^network_id and g.status == :active,
            select: g.node_id
          )
        )
      end

      %{ctx: ctx, own: own}
    end

    test "whose link was revoked: its own nodes are queued and nobody else's", %{
      ctx: ctx,
      own: own
    } do
      {:ok, _revoked} = OrgLinks.revoke(Actor.system(:test), ctx.partner_org, ctx.link_id)
      own_nodes = own.(ctx.partner)

      before = emptied_queue()
      close!(ctx.partner)

      assert Enum.sort(queued_since(before)) == Enum.sort(own_nodes)
      refute ctx.ada_laptop in queued_since(before)
    end

    test "whose link is only offered: its own nodes are queued and nobody else's", %{
      ctx: ctx,
      own: own
    } do
      {:ok, _revoked} = OrgLinks.revoke(Actor.system(:test), ctx.partner_org, ctx.link_id)

      {:ok, %OrgLink{status: :pending}, _token} =
        OrgLinks.offer(Actor.system(:test), ctx.partner_org, ctx.acme_org.slug)

      before = emptied_queue()
      close!(ctx.partner)

      assert Enum.sort(queued_since(before)) == Enum.sort(own.(ctx.partner))
    end

    test "whose consumer is closed already: the consumer's nodes are not queued again", %{
      ctx: ctx,
      own: own
    } do
      close!(ctx.acme)

      before = emptied_queue()
      close!(ctx.partner)

      assert Enum.sort(queued_since(before)) == Enum.sort(own.(ctx.partner))
    end

    test "that is only a consumer: its own nodes, which the hosts are among", %{
      ctx: ctx,
      own: own
    } do
      [host] = ctx.hosts

      before = emptied_queue()
      close!(ctx.acme)

      queued = queued_since(before)
      assert Enum.sort(queued) == Enum.sort(own.(ctx.acme))
      assert host in queued
      assert ctx.ada_laptop in queued
    end
  end

  describe "the consumer's network is closed" do
    test "as it always was: the host stops admitting, and a reopen brings it back" do
      ctx = linked!()
      [host] = ctx.hosts
      [guest] = ctx.guests
      address = guest_address(guest)
      whole = admits(host, address)
      assert [%{"port_ranges" => [[5432, 5432]]}] = whole

      rendered = run(fn -> close!(ctx.acme) end)

      assert host in rendered
      assert admits(host, address) == []
      assert %{"allowed" => false, "reason" => "network_closed"} = check(ctx, host)
      assert status(ctx.link) == :active
      assert status(guest) == :active

      run(fn -> reopen!(ctx.acme) end)

      assert admits(host, address) == whole
      assert check(ctx, host)["allowed"]
    end
  end

  describe "what a consumer's node is given" do
    test "is one new revision at the close and one at the reopen, and none without a link" do
      ctx = linked!()
      first = revision(ctx.ada_laptop)

      run(fn -> close!(ctx.partner) end)
      assert revision(ctx.ada_laptop) == first + 1

      run(fn -> reopen!(ctx.partner) end)
      assert revision(ctx.ada_laptop) == first + 2

      # With the link revoked, the provider's close is nothing to the member.
      {:ok, _revoked} = OrgLinks.revoke(Actor.system(:test), ctx.partner_org, ctx.link_id)
      settle()
      unlinked = revision(ctx.ada_laptop)

      run(fn -> close!(ctx.partner) end)
      assert revision(ctx.ada_laptop) == unlinked
    end
  end
end
