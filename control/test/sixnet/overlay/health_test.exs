defmodule Sixnet.Overlay.HealthTest do
  use Sixnet.DataCase, async: false

  import Sixnet.OverlayFixtures

  import Ecto.Query

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Capver
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Head.Cursor
  alias Sixnet.Overlay.Health
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.Render.Store

  # Ages an enrollment's projection into the past so it reads as stalled. The
  # stalled count reads `inserted_at` (the mint stamp, set once and left alone by
  # a rebuild), so a test moves that clock, not `updated_at`.
  defp age_enrollment(enrollment, seconds) do
    old = DateTime.add(DateTime.utc_now(), -seconds, :second)

    {1, _} =
      Repo.update_all(
        from(row in Enrollment, where: row.id == ^enrollment.id),
        set: [inserted_at: old]
      )

    :ok
  end

  # Simulates the `updated_at` bump a `mix ledger.rebuild` writes: it rewrites
  # the projection (advancing `updated_at`) without changing the state or the
  # mint stamp. The stalled count must survive it.
  defp touch_updated_at(enrollment) do
    {1, _} =
      Repo.update_all(
        from(row in Enrollment, where: row.id == ^enrollment.id),
        set: [updated_at: DateTime.utc_now()]
      )

    :ok
  end

  defp stub_head_up do
    Req.Test.stub(Client, fn conn -> Req.Test.json(conn, %{"status" => "ok"}) end)
  end

  test "head reports reachable when the head answers 200" do
    stub_head_up()
    scope = overlay_scope_fixture()

    report = Health.report(network_of(scope))

    assert report.head.reachable == true
    assert is_integer(report.head.latency_ms)
    assert %DateTime{} = report.head.checked_at
  end

  test "head reports unreachable, with the elapsed time, on a transport error" do
    Req.Test.stub(Client, fn conn -> Req.Test.transport_error(conn, :timeout) end)
    scope = overlay_scope_fixture()

    report = Health.report(network_of(scope))

    assert report.head.reachable == false
    assert is_integer(report.head.latency_ms)
  end

  test "fan_out reports the gap between the change tail and the head's acked seq" do
    stub_head_up()
    scope = overlay_scope_fixture()
    {node, _grant} = machine_node_fixture(scope)
    {:ok, _} = Store.put_world(Repo, node.id, 1, %{"v" => 1})
    {:ok, _} = Store.put_world(Repo, node.id, 1, %{"v" => 2})

    {:ok, _cursor} = Cursor.record(Cursor.default_head_id(), 1)

    report = Health.report(network_of(scope))

    assert report.fan_out.max_seq == 2
    assert report.fan_out.head_acked_seq == 1
    assert report.fan_out.lag == 1
  end

  test "below_capver_floor lists nodes whose presence is under the floor" do
    stub_head_up()
    scope = overlay_scope_fixture()
    {node, _grant} = machine_node_fixture(scope)
    :ok = presence_fixture(node, %{capver: Capver.floor() - 1})

    report = Health.report(network_of(scope))

    assert Enum.any?(report.below_capver_floor, fn entry ->
             entry.node_id == node.id and entry.capver == Capver.floor() - 1 and
               entry.floor == Capver.floor()
           end)
  end

  test "stale_config_revisions lists a config rendered after the node's last heartbeat" do
    stub_head_up()
    scope = overlay_scope_fixture()
    {node, _grant} = machine_node_fixture(scope)

    # A heartbeat first, then a config rendered afterwards — the node has not
    # come back for it. The heartbeat is pinned into the past because Postgres
    # `now()` (the config's `at`) is frozen at this test's single transaction
    # start, so a fresh app-clock `last_seen_at` would read as newer than it.
    :ok = presence_fixture(node, %{capver: Capver.floor()})
    old = DateTime.add(DateTime.utc_now(), -3600, :second)

    {1, _} =
      Repo.update_all(
        from(presence in NodePresence, where: presence.node_id == ^node.id),
        set: [last_seen_at: old]
      )

    {:ok, _config} = Store.put_config(Repo, node.id, 1, %{"grants" => []})

    report = Health.report(network_of(scope))

    assert Enum.any?(report.stale_config_revisions, fn entry ->
             entry.node_id == node.id and entry.latest == 1
           end)
  end

  test "enrollment_refusals_24h counts recent refused and compromised enrollments" do
    stub_head_up()
    scope = overlay_scope_fixture()

    _refused =
      enrollment_fixture(scope, %{state: :registered})
      |> then(fn enrollment -> Overlay.refuse_enrollment(scope, enrollment, "test") end)

    report = Health.report(network_of(scope))

    assert report.enrollment_refusals_24h.refused >= 1
    assert is_list(report.enrollment_refusals_24h.sample)
  end

  test "stalled_enrollments counts a registered enrollment older than the bound" do
    stub_head_up()
    scope = overlay_scope_fixture()

    stalled = enrollment_fixture(scope, %{state: :registered})
    :ok = age_enrollment(stalled, 7200)

    report = Health.report(network_of(scope))

    assert report.stalled_enrollments == 1
  end

  test "stalled_enrollments survives a projection rebuild (reads inserted_at, not updated_at)" do
    stub_head_up()
    scope = overlay_scope_fixture()

    stalled = enrollment_fixture(scope, %{state: :registered})
    :ok = age_enrollment(stalled, 7200)
    # A rebuild rewrites the projection and bumps updated_at to now without
    # touching the state or the mint stamp. The stalled enrollment must not
    # vanish from the count.
    :ok = touch_updated_at(stalled)

    report = Health.report(network_of(scope))

    assert report.stalled_enrollments == 1
  end

  test "stalled_enrollments does not count a registered enrollment inside the bound" do
    stub_head_up()
    scope = overlay_scope_fixture()

    _fresh = enrollment_fixture(scope, %{state: :registered})

    report = Health.report(network_of(scope))

    assert report.stalled_enrollments == 0
  end

  test "stalled_enrollments does not count an exchanged enrollment, however old" do
    stub_head_up()
    scope = overlay_scope_fixture()

    exchanged = enrollment_fixture(scope, %{state: :exchanged})
    :ok = age_enrollment(exchanged, 7200)

    report = Health.report(network_of(scope))

    assert report.stalled_enrollments == 0
  end

  test "stalled_enrollments ignores issued and compromised enrollments, however old" do
    stub_head_up()
    scope = overlay_scope_fixture()

    issued = enrollment_fixture(scope, %{state: :issued})
    :ok = age_enrollment(issued, 7200)

    registered = enrollment_fixture(scope, %{state: :registered})
    {:ok, compromised} = Overlay.compromise_enrollment(scope, registered, "test")
    :ok = age_enrollment(compromised, 7200)

    report = Health.report(network_of(scope))

    assert report.stalled_enrollments == 0
  end

  test "stalled_enrollments is org-scoped: another org's stalled enrollment is not counted" do
    stub_head_up()
    scope = overlay_scope_fixture()
    other = overlay_scope_fixture()

    theirs = enrollment_fixture(other, %{state: :registered})
    :ok = age_enrollment(theirs, 7200)

    report = Health.report(network_of(scope))

    assert report.stalled_enrollments == 0
  end

  test "report/1 mutates nothing: no enrollment state changes when the count is read" do
    stub_head_up()
    scope = overlay_scope_fixture()

    stalled = enrollment_fixture(scope, %{state: :registered})
    :ok = age_enrollment(stalled, 7200)
    exchanged = enrollment_fixture(scope, %{state: :exchanged})

    _report = Health.report(network_of(scope))

    assert Repo.get!(Enrollment, stalled.id).state == :registered
    assert Repo.get!(Enrollment, exchanged.id).state == :exchanged
  end
end
