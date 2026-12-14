defmodule Sixnet.Overlay.EgressRefusalsTest do
  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Egress
  alias Sixnet.Overlay.EgressFact
  alias Sixnet.Overlay.EgressRefusals
  alias Sixnet.Repo

  setup do
    {:ok, egress_path_fixture(allowed_hosts: ["*.github.com"])}
  end

  defp attempt(ctx, host, port \\ 443) do
    {:ok, decision} =
      Egress.admit(ctx.relay_node, %{source_address: ctx.case_address, host: host, port: port})

    decision
  end

  test "groups the hosts the allowlist refused, most tried first, with when", ctx do
    attempt(ctx, "example.com")
    attempt(ctx, "example.com")
    %{fact_id: last} = attempt(ctx, "example.com")
    attempt(ctx, "cdn.example.net")

    %{hosts: hosts} = EgressRefusals.recent(ctx.organization.id)

    assert [
             %{host: "example.com", count: 3, last_at: last_at},
             %{host: "cdn.example.net", count: 1}
           ] = hosts

    assert last_at == Repo.get!(EgressFact, last).inserted_at
    assert Enum.all?(hosts, &(Map.keys(&1) |> Enum.sort() == [:count, :host, :last_at]))
  end

  test "only the window counts", ctx do
    %{fact_id: fact} = attempt(ctx, "example.com")
    written_at = Repo.get!(EgressFact, fact).inserted_at

    assert %{hosts: [%{host: "example.com"}]} =
             EgressRefusals.recent(ctx.organization.id, since: written_at)

    assert %{hosts: []} =
             EgressRefusals.recent(ctx.organization.id,
               since: DateTime.add(written_at, 1, :microsecond)
             )
  end

  test "an admitted host is not a refusal", ctx do
    %{decision: :admit} = attempt(ctx, "api.github.com")

    assert %{hosts: []} = EgressRefusals.recent(ctx.organization.id)
  end

  test "refusals for other reasons are counted apart, since allowing the host would not help",
       ctx do
    {:ok, %{decision: :refuse, reason: "unknown_source"}} =
      Egress.admit(ctx.relay_node, %{
        source_address: ctx.unknown_address,
        host: "example.com",
        port: 443
      })

    assert %{hosts: [], other: %{"unknown_source" => 1}} =
             EgressRefusals.recent(ctx.organization.id)
  end

  test "another organization's refusals are not this one's", ctx do
    other = egress_path_fixture(allowed_hosts: ["*.github.com"])

    {:ok, _decision} =
      Egress.admit(other.relay_node, %{
        source_address: other.case_address,
        host: "example.com",
        port: 443
      })

    assert %{hosts: []} = EgressRefusals.recent(ctx.organization.id)
  end
end
