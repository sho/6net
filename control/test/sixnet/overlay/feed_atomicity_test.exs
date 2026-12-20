defmodule Sixnet.Overlay.FeedAtomicityTest do
  @moduledoc "A refusal or a traffic summary is kept with its event or not at all."

  # Not async: the trigger below locks the events table.
  use Sixnet.DataCase, async: false

  import Sixnet.OverlayFixtures

  alias Sixnet.Events
  alias Sixnet.Events.Event
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.ReachRefusal
  alias Sixnet.Overlay.ReachRefusalMute
  alias Sixnet.Overlay.ReachRefusalSweeper
  alias Sixnet.Overlay.Traffic.Bucket
  alias Sixnet.Overlay.Traffic.Store
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants

  setup do
    stub_head!()
    scope = overlay_scope_fixture()
    {:ok, tenant, _credential} = Tenants.create("tenant-#{System.unique_integer([:positive])}")

    Repo.update_all(from(n in Network, where: n.id == ^scope.network_id),
      set: [tenant_id: tenant.id]
    )

    Repo.update_all(from(s in Subject, where: s.id == ^scope.id), set: [tenant_id: tenant.id])

    {mac, mac_grant} = user_node_fixture(scope, name: "mac")
    {ryzen, ryzen_grant} = user_node_fixture(scope, name: "ryzen")
    refusal = reach_refusal_fixture(ryzen, mac_grant, ryzen_grant)
    Repo.delete_all(Event)
    :ok = Events.subscribe(scope.network_id)

    summary = %{
      organization_id: scope.network_id,
      bucket_start: ~U[2026-12-15 10:15:00.000000Z],
      bucket_seconds: 60,
      reporter_node_id: mac.id,
      peer_node_id: ryzen.id,
      peer_address: grant_address_string(ryzen_grant),
      rx_bytes: 123,
      tx_bytes: 987,
      seconds_seen: 1,
      last_handshake_at: nil
    }

    %{scope: scope, refusal: refusal.id, summary: summary}
  end

  # Goes away with the test's transaction.
  defp break_the_feed do
    Repo.query!("""
    CREATE FUNCTION events_refuse_insert() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'the feed is broken'; END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_insert BEFORE INSERT ON events
    FOR EACH ROW EXECUTE FUNCTION events_refuse_insert()
    """)
  end

  defp mend_the_feed, do: Repo.query!("DROP TRIGGER refuse_insert ON events")
  defp count(table), do: Repo.aggregate(table, :count)
  defp in_a_month, do: DateTime.add(DateTime.utc_now(), 31, :day)

  defp recorded do
    events = Repo.all(from(e in Event, order_by: e.id, select: {e.resource, e.record_id}))
    Repo.delete_all(Event)
    events
  end

  test "each refusal change is written with its event", %{scope: scope, refusal: id} do
    assert :ok = Overlay.mute_refusal(scope, id)
    assert {count(ReachRefusalMute), recorded()} == {1, [{"refusals", id}]}
    assert_received {:resource_changed, %Events{table: "reach_refusals"}}

    assert :ok = Overlay.unmute_refusal(scope, id)
    assert {count(ReachRefusalMute), recorded()} == {0, [{"refusals", id}]}
    assert_received {:resource_changed, %Events{table: "reach_refusals"}}

    assert {:ok, %{deleted: 1}} = ReachRefusalSweeper.sweep(in_a_month())
    assert {count(ReachRefusal), recorded()} == {0, [{"refusals", nil}]}
    assert_received {:resource_changed, %Events{table: "reach_refusals"}}
  end

  test "a traffic summary is written with one event for the batch", %{summary: summary} do
    assert Store.add([summary, %{summary | bucket_start: ~U[2026-12-15 10:16:00.000000Z]}]) == 2
    assert {count(Bucket), recorded()} == {2, [{"traffic", nil}]}

    break_the_feed()
    assert_raise Postgrex.Error, ~r/feed is broken/, fn -> Store.add([summary]) end
    assert Repo.aggregate(Bucket, :sum, :rx_bytes) |> Decimal.to_integer() == 246
  end

  test "a refusal change whose event cannot be written does not happen", ctx do
    %{scope: scope, refusal: id} = ctx
    break_the_feed()
    assert_raise Postgrex.Error, ~r/feed is broken/, fn -> Overlay.mute_refusal(scope, id) end
    assert count(ReachRefusalMute) == 0

    mend_the_feed()
    assert :ok = Overlay.mute_refusal(scope, id)
    Repo.query!("DROP FUNCTION events_refuse_insert()")
    break_the_feed()

    assert_raise Postgrex.Error, ~r/feed is broken/, fn -> Overlay.unmute_refusal(scope, id) end
    assert count(ReachRefusalMute) == 1

    assert_raise Postgrex.Error, ~r/feed is broken/, fn ->
      ReachRefusalSweeper.sweep(in_a_month())
    end

    assert count(ReachRefusal) == 1
  end
end
