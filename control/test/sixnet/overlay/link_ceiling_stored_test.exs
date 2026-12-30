defmodule Sixnet.Overlay.LinkCeilingStoredTest do
  @moduledoc """
  What a stored policy opens on every port at a link's device, read by all that
  read one: the two devices' Worlds, the network's map and a check each open
  what the device's own organization exports, and nothing where that is
  nothing, or where the rule names a group with the `link:` among its members.

  The validator takes no such member, so the row is written past it.
  `Sixnet.Overlay.PolicyCeilingsTest` is of the same rules without a database.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OrgLinkFixtures

  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.NetworkPolicy

  setup do
    ctx = linked!()
    Map.put(ctx, :selector, "link:#{ctx.partner_org.slug}/*")
  end

  test "opens what is exported and no more", ctx do
    store!(ctx.acme, opening(ctx, ctx.selector))

    assert %{worlds: [[rule], [rule]], map: [path], checks: [true, false]} = read(ctx)
    assert %{"port_ranges" => [[5432, 5432]], "protos" => [6]} = rule
    assert %{port_ranges: [[5432, 5432]], protos: [6]} = path
  end

  test "opens nothing where nothing is exported", ctx do
    store!(ctx.acme, opening(ctx, ctx.selector))
    store!(ctx.partner, %{"exports" => []})
    assert read(ctx) == %{worlds: [[], []], map: [], checks: [false, false]}
  end

  test "opens nothing to a group with the link in it", ctx do
    store!(ctx.acme, opening(ctx, "group:g"))
    assert read(ctx) == %{worlds: [[], []], map: [], checks: [false, false]}
  end

  defp opening(ctx, destination) do
    %{
      "groups" => %{"group:g" => [ctx.selector]},
      "grants" => [
        %{
          "src" => ["ada@acme.test"],
          "dst" => [destination],
          "ip" => [%{"proto" => nil, "port_ranges" => [[0, 65_535]]}]
        }
      ]
    }
  end

  defp store!(organization_id, policy) do
    {1, _} =
      NetworkPolicy
      |> where([policy], policy.organization_id == ^organization_id)
      |> Repo.update_all(set: [parsed_policy: policy])
  end

  # What is opened at the link's device, by each that says so.
  defp read(%{hosts: [host], guests: [guest]} = ctx) do
    address = guest_address(guest)

    %{
      worlds:
        for node <- [ctx.ada_laptop, host] do
          render(node)
          admits(node, address)
        end,
      map: for(%{target: ^host} = path <- Inspection.network(ctx.acme_org).connections, do: path),
      checks:
        for port <- [5432, 22] do
          match?({:allowed, _}, Inspection.check(ctx.acme_org, ctx.ada_laptop, address, port))
        end
    }
  end
end
