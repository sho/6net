defmodule SixnetWeb.Api.LongNamesTest do
  @moduledoc """
  The name a place is given has at most 63 characters between its dots, the
  number included, and is still no other device's (`Sixnet.Overlay.Grants`,
  "The label is minted once").
  """

  use SixnetWeb.ConnCase, async: true

  import Ecto.Query
  import ExUnit.CaptureIO
  import Sixnet.OrgLinkFixtures
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Release
  alias Sixnet.Repo

  # As long as a device's name is cut to before it has a number.
  @long String.duplicate("a", 60)

  setup do
    linked!()
  end

  # A device of this person's in a network, with this name.
  defp device!(network, person, name) do
    scope = Actor.system(:test, network_id: network)
    {_node, place} = granted_node_fixture(scope, %{user_id: person}, name: name)
    place
  end

  # The label a place has from here on, by an event as it is given.
  defp labelled!(%NodeGrant{} = place, label) do
    {:ok, _events, labelled} =
      Ledger.append_now_projected(
        Repo,
        NodeGrantEvent.ledger_spec(),
        place.id,
        Actor.system(:test),
        [%{kind: "relabeled", payload: %{"dns_label" => label, "link_id" => place.link_id}}],
        organization_id: place.organization_id
      )

    labelled
  end

  # The place shows another name, and another device is given the one it had.
  # Then a write to the place, which gives it a new one.
  defp renamed!(ctx, %NodeGrant{} = place) do
    row = from(g in NodeGrant, where: g.id == ^place.id)
    Repo.update_all(row, set: [dns_label: "another"])
    other = labelled!(device!(ctx.acme, ctx.ada_id, "other"), place.dns_label)
    assert other.dns_label == place.dns_label
    {:ok, renamed} = Grants.set_tags(Actor.system(:test), place.node_id, ctx.acme, [])
    renamed
  end

  defp membership!(ctx, method),
    do: call!(ctx.cred, method, "/networks/#{ctx.acme}/members/#{ctx.ops_id}", 200)

  test "a place that is given a new name more than once", ctx do
    first = device!(ctx.acme, ctx.ada_id, @long)
    second = renamed!(ctx, first)
    assert second.dns_label == @long <> "-2"

    # `-2-2` does not fit. Cut, it would be the name another device has.
    third = renamed!(ctx, second)
    assert third.dns_label == @long <> "-3"
  end

  test "two devices whose names with the provider differ only after the cut", ctx do
    slug =
      String.slice("p#{System.unique_integer([:positive])}" <> String.duplicate("s", 63), 0, 63)

    Repo.update_all(from(o in Network, where: o.id == ^ctx.partner), set: [slug: slug])

    labels =
      for {name, last} <- [{"one", "b"}, {"two", "c"}] do
        machine = %{machine_id: machine!(ctx.cred, ctx.partner)}
        scope = Actor.system(:test, network_id: ctx.partner)
        {node, place} = granted_node_fixture(scope, machine, name: name)
        labelled!(place, String.duplicate("a", 63) <> last)
        tag!(ctx, node.id)
        grant(node.id, ctx.acme).dns_label
      end

    assert labels == [
             String.duplicate("a", 63) <> "." <> slug,
             String.duplicate("a", 61) <> "-2." <> slug
           ]
  end

  test "a cut name is not one another device has had as its own", ctx do
    kept = String.duplicate("a", 63)
    phone = device!(ctx.partner, ctx.ops_id, "phone").node_id
    tag!(ctx, phone)
    membership!(ctx, :put)
    {:ok, _counts} = UserGrants.reconcile(ctx.ops_id)
    labelled!(grant(phone, ctx.acme), kept)
    membership!(ctx, :delete)
    assert %NodeGrant{link_id: link, dns_label: by_link} = grant(phone, ctx.acme)
    assert link == ctx.link_id
    refute by_link == kept

    place = labelled!(device!(ctx.acme, ctx.ada_id, "laptop"), kept <> "b")
    assert renamed!(ctx, place).dns_label == String.duplicate("a", 61) <> "-2"
  end

  describe "a long name that has a number" do
    test "has it by a link too, whichever of the two devices is there first", ctx do
      [first, second] = for _ <- 1..2, do: device!(ctx.partner, ctx.ops_id, @long)
      assert second.dns_label == @long <> "-2"

      for place <- [second, first] do
        tag!(ctx, place.node_id)

        assert grant(place.node_id, ctx.acme).dns_label ==
                 "#{place.dns_label}.#{ctx.partner_org.slug}"
      end
    end

    test "has it when the place is the device's own again, though the other has gone", ctx do
      other = device!(ctx.acme, ctx.ada_id, @long)
      phone = device!(ctx.partner, ctx.ops_id, @long).node_id
      tag!(ctx, phone)
      membership!(ctx, :put)
      {:ok, _counts} = UserGrants.reconcile(ctx.ops_id)
      assert grant(phone, ctx.acme).dns_label == @long <> "-2"

      membership!(ctx, :delete)
      assert grant(phone, ctx.acme).dns_label == "#{@long}.#{ctx.partner_org.slug}"
      Repo.delete!(Repo.get!(Node, other.node_id))

      membership!(ctx, :put)
      {:ok, _counts} = UserGrants.reconcile(ctx.ops_id)
      assert %NodeGrant{link_id: nil, dns_label: name} = grant(phone, ctx.acme)
      assert name == @long <> "-2"
    end
  end

  describe "a label that is not what the slug rule makes of it is slugged:" do
    for {label, slugged} <- [
          {"db--x", "db-x"},
          {"-db.x-", "db.x"},
          {String.duplicate("a", 59) <> "--22", String.duplicate("a", 59)}
        ] do
      test "#{label}, by a link and when the place is the device's own again", ctx do
        place = labelled!(device!(ctx.partner, ctx.ops_id, "phone"), unquote(label))
        phone = place.node_id
        tag!(ctx, phone)
        assert grant(phone, ctx.acme).dns_label == "#{unquote(slugged)}.#{ctx.partner_org.slug}"

        membership!(ctx, :put)
        {:ok, _counts} = UserGrants.reconcile(ctx.ops_id)
        labelled!(grant(phone, ctx.acme), unquote(label))
        membership!(ctx, :delete)
        membership!(ctx, :put)
        {:ok, _counts} = UserGrants.reconcile(ctx.ops_id)
        assert %NodeGrant{link_id: nil, dns_label: name} = grant(phone, ctx.acme)
        assert name == unquote(slugged)
      end
    end
  end

  test "a longer name written before stands, and is not listed, until the place is given one",
       ctx do
    longer = String.duplicate("a", 64)
    place = labelled!(device!(ctx.acme, ctx.ada_id, "laptop"), longer)

    assert {:ok, %NodeGrant{dns_label: ^longer}} =
             Grants.set_tags(Actor.system(:test), place.node_id, ctx.acme, [])

    assert capture_io(fn -> Release.misnamed_places() end) =~ "0 places have another name"
    assert renamed!(ctx, place).dns_label == String.duplicate("a", 63)
  end
end

defmodule SixnetWeb.Api.ManyLongNamesTest do
  @moduledoc """
  The number that a long name is given makes room for itself, digit by digit.

  Not `async`: it makes a hundred devices, in a transaction that holds the
  prefix's lock to its end, and every other test that makes a network would wait
  for it.
  """

  use SixnetWeb.ConnCase, async: false

  import Sixnet.OrgLinkFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Actor

  # As long as a device's name is cut to before it has a number.
  @long String.duplicate("a", 60)

  test "a hundred devices of one long name" do
    ctx = linked!()
    scope = Actor.system(:test, network_id: ctx.acme)

    labels =
      for _ <- 1..101 do
        name = @long <> "tail"
        {_node, place} = granted_node_fixture(scope, %{user_id: ctx.ada_id}, name: name)
        place.dns_label
      end

    assert Enum.take(labels, 3) == [@long, @long <> "-2", @long <> "-3"]
    assert Enum.at(labels, 98) == @long <> "-99"
    # One character makes room for the third digit.
    assert Enum.drop(labels, 99) == for(n <- 100..101, do: String.duplicate("a", 59) <> "-#{n}")
    assert Enum.uniq(labels) == labels
  end
end
