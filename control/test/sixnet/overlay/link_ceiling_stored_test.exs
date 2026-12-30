defmodule Sixnet.Overlay.LinkCeilingStoredTest do
  @moduledoc """
  A stored policy with a `link:` selector among a group's members, read by all
  that read one: the two devices' Worlds, the network's map and a check each
  open at the link's device what its own organization exports, and nothing
  where that is nothing.

  The validator takes no such member, so the row is written past it.
  `Sixnet.Overlay.PolicyCeilingsTest` is of the same rule without a database.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OrgLinkFixtures

  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.NetworkPolicy

  setup do
    ctx = linked!()

    parsed = %{
      Repo.get_by!(NetworkPolicy, organization_id: ctx.acme).parsed_policy
      | "groups" => %{"group:g" => ["link:#{ctx.partner_org.slug}/*"]},
        "grants" => [
          %{
            "src" => ["ada@acme.test"],
            "dst" => ["group:g"],
            "ip" => [%{"proto" => nil, "port_ranges" => [[0, 65_535]]}]
          }
        ]
    }

    {1, _} =
      NetworkPolicy
      |> where([policy], policy.organization_id == ^ctx.acme)
      |> Repo.update_all(set: [parsed_policy: parsed])

    ctx
  end

  test "opens what is exported and no more", ctx do
    [host] = ctx.hosts
    [guest] = ctx.guests

    for node <- [ctx.ada_laptop, host] do
      render(node)

      assert [%{"port_ranges" => [[5432, 5432]], "protos" => [6]}] =
               admits(node, guest_address(guest))
    end

    assert [%{port_ranges: [[5432, 5432]], protos: [6]}] = connections_to(ctx, host)
    assert {:allowed, _} = check(ctx, guest, 5432)
    assert {:denied, _} = check(ctx, guest, 22)
  end

  test "opens nothing where nothing is exported", ctx do
    [host] = ctx.hosts
    [guest] = ctx.guests

    {1, _} =
      NetworkPolicy
      |> where([policy], policy.organization_id == ^ctx.partner)
      |> Repo.update_all(set: [parsed_policy: %{"exports" => []}])

    for node <- [ctx.ada_laptop, host] do
      render(node)
      assert admits(node, guest_address(guest)) == []
    end

    assert connections_to(ctx, host) == []
    assert {:denied, _} = check(ctx, guest, 5432)
  end

  defp connections_to(ctx, host),
    do: for(%{target: ^host} = path <- Inspection.network(ctx.acme_org).connections, do: path)

  defp check(ctx, guest, port),
    do: Inspection.check(ctx.acme_org, ctx.ada_laptop, guest_address(guest), port)
end
