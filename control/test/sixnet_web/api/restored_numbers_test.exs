defmodule SixnetWeb.Api.RestoredNumbersTest do
  @moduledoc """
  Configuration numbers after the database was put back from a backup
  (`Sixnet.Overlay.ConfigFloor`): once the operator has run
  `Sixnet.Release.restored/0`, every number is past any given out before.

  The backup is a copy of the rows a render writes, and restoring puts them
  back as they were. Everything else is done over HTTP, as the tenant and as
  the device.
  """

  # Not async, for the reason `Sixnet.Overlay.NodeLedgerTest` is not.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.ConfigFloor
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.TenantRevision
  alias Sixnet.Overlay.TenantRevisionMark
  alias Sixnet.Overlay.TenantRevisions
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias SixnetWeb.OverlayRouter

  # What a render writes, and the floor.
  @kept ~w(node_config_revisions world_revisions overlay_tenant_revisions
           overlay_tenant_revision_marks node_trust_reports overlay_config_floor)

  setup do
    _gateway = platform!()
    one = tenant!()
    %{one: one, laptop: join!(one)}
  end

  defp tenant! do
    name = "tenant-#{System.unique_integer([:positive])}"
    {:ok, _tenant, credential} = Tenants.create(name, login_origin: "https://login.example")
    network = network!(credential)
    %{credential: credential, network: network, person: member!(credential, network)}
  end

  defp mint!(tenant) do
    path = "/networks/#{tenant.network}/members/#{tenant.person}/enrollments"
    call!(tenant.credential, :post, path, 201, %{label: "laptop"})["enrollment"]
  end

  defp join!(tenant) do
    material = mint!(tenant)
    laptop = Map.put(register!(material), :credential, nil)
    run_jobs()
    exchange = Map.take(material, ~w(enrollment_id nonce))

    assert {200, %{"node_credential" => credential}} =
             as_device(laptop, tenant.network, :post, "/overlay/enroll/exchange", exchange)

    %{laptop | credential: credential}
  end

  defp attach!(tenant, laptop, from) do
    material = Map.take(mint!(tenant), ~w(enrollment_id nonce))
    assert {200, _attached} = as_device(laptop, from, :post, "/overlay/enroll/attach", material)
    run_jobs()
  end

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp as_device(laptop, network, method, path, body \\ %{}) do
    conn =
      Plug.Test.conn(method, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-overlay-peer", address!(network, laptop.id))
      |> put_req_header("x-node-capver", "2")

    conn =
      if laptop.credential,
        do: put_req_header(conn, "authorization", "Bearer " <> laptop.credential),
        else: conn

    conn = OverlayRouter.call(conn, OverlayRouter.init([]))
    {conn.status, if(conn.resp_body != "", do: Jason.decode!(conn.resp_body))}
  end

  defp asks(laptop, tenant, since),
    do:
      as_device(
        laptop,
        tenant.network,
        :get,
        "/overlay/self/config?since=#{since}&timeout_ms=0"
      )

  # The tenant's claim is given another end, which the device's config names.
  # Answers the number of the config that was stored for it.
  defp changes!(tenant, laptop, days) do
    at = DateTime.utc_now() |> DateTime.add(days, :day) |> DateTime.to_iso8601()
    before = Store.latest_config(laptop.id)
    path = "/nodes/#{laptop.id}/claim-expiry"
    call!(tenant.credential, :put, path, 200, %{expires_at: at, shorten: true})
    run_jobs()

    stored = Store.latest_config(laptop.id)
    refute before && stored.revision == before.revision
    assert stored.rendered["revision"] == stored.revision
    stored.revision
  end

  # `without` is a node that had been given no config yet.
  defp backed_up!(name, opts \\ []) do
    for table <- @kept, do: Repo.query!("CREATE TEMP TABLE #{name}_#{table} AS TABLE #{table}")

    if id = opts[:without],
      do:
        Repo.query!("DELETE FROM #{name}_node_config_revisions WHERE node_id = $1", [
          Ecto.UUID.dump!(id)
        ])

    :ok
  end

  defp restored!(name) do
    for table <- @kept do
      Repo.query!("DELETE FROM #{table}")
      Repo.query!("INSERT INTO #{table} SELECT * FROM #{name}_#{table}")
    end

    :ok
  end

  # The floor raised to another time than it is, by both clocks.
  defp raised_at(at), do: ConfigFloor.raise_to_clock(Repo, database: at, host: at)

  defp in_seconds(seconds), do: DateTime.add(DateTime.utc_now(), seconds, :second)

  describe "after a restore, and the command" do
    test "a device is given no number at or below one it was given before", ctx do
      new = join!(ctx.one)
      backed_up!("first", without: new.id)
      given = for days <- [30, 40, 50], do: changes!(ctx.one, ctx.laptop, days)
      given_new = [Store.latest_config(new.id).revision, changes!(ctx.one, new, 30)]

      restored!("first")
      assert Store.latest_config(ctx.laptop.id).revision < hd(given)
      assert Store.latest_config(new.id) == nil
      assert capture_io(fn -> Release.restored() end) =~ ~r/numbered past \d+ from now on/

      floor = ConfigFloor.number(Repo)
      assert floor > Enum.max(given ++ given_new)

      for days <- [60, 70], do: assert(changes!(ctx.one, ctx.laptop, days) > floor)
      for days <- [60, 70], do: assert(changes!(ctx.one, new, days) > floor)
    end

    test "a device that asks with a number from before it is given the document", ctx do
      backed_up!("first")
      lost = changes!(ctx.one, ctx.laptop, 30)
      assert {304, nil} = asks(ctx.laptop, ctx.one, lost)

      restored!("first")
      capture_io(fn -> Release.restored() end)
      assert {200, _config} = asks(ctx.laptop, ctx.one, lost)

      now = changes!(ctx.one, ctx.laptop, 60)
      assert {200, %{"revision" => ^now}} = asks(ctx.laptop, ctx.one, lost)
      assert {304, nil} = asks(ctx.laptop, ctx.one, now)
    end

    test "the same backup restored again gives out none of the first restore's numbers", ctx do
      backed_up!("first")
      given = [changes!(ctx.one, ctx.laptop, 30)]

      restored!("first")
      assert {:ok, {:raised, _number}} = ConfigFloor.raise_to_clock(Repo)
      given = given ++ for days <- [40, 50], do: changes!(ctx.one, ctx.laptop, days)

      restored!("first")
      assert ConfigFloor.number(Repo) == 0
      assert {:ok, {:raised, _number}} = raised_at(in_seconds(600))
      assert changes!(ctx.one, ctx.laptop, 60) > Enum.max(given)
    end

    test "a tenant's own numbers for a device two tenants have go on by one", ctx do
      two = tenant!()
      attach!(two, ctx.laptop, ctx.one.network)
      changes!(two, ctx.laptop, 20)
      backed_up!("first")
      held = kept(ctx.laptop)
      changes!(two, ctx.laptop, 30)

      restored!("first")
      assert kept(ctx.laptop) == held
      capture_io(fn -> Release.restored() end)
      newest = for days <- [40, 50], do: changes!(two, ctx.laptop, days)

      assert Enum.min(newest) > ConfigFloor.number(Repo)
      assert through(ctx.laptop) == List.last(newest)
      rows = kept(ctx.laptop)
      assert held -- rows == []

      for {_tenant, numbers} <- Enum.group_by(rows, &elem(&1, 0), &elem(&1, 1)),
          do: assert(numbers == Enum.to_list(hd(numbers)..List.last(numbers)))

      assert Enum.map(rows -- held, &elem(&1, 2)) == newest
    end

    for mine <- [:first, :second] do
      test "what the #{mine} tenant of a device two have is shown of it is its own, as it was",
           ctx do
        %{one: one, laptop: laptop} = ctx
        two = tenant!()
        attach!(two, laptop, one.network)
        changes!(one, laptop, 20)
        changes!(two, laptop, 20)
        {mine, other} = if unquote(mine) == :first, do: {one, two}, else: {two, one}
        backed_up!("first")
        before = %{mine: shown(mine, laptop), other: shown(other, laptop)}
        changes!(other, laptop, 25)

        restored!("first")
        capture_io(fn -> Release.restored() end)
        assert shown(mine, laptop) == before.mine
        assert shown(other, laptop) == before.other

        # The other's changes are no change to what this one is shown, and its
        # own is its next number.
        for days <- [30, 40], do: changes!(other, laptop, days)
        assert shown(mine, laptop) == before.mine
        refute Jason.encode!(before.mine) =~ other.network
        assert number(shown(other, laptop)) == number(before.other) + 2

        changes!(mine, laptop, 50)
        assert number(shown(mine, laptop)) == number(before.mine) + 1
      end
    end

    test "a device two tenants have is numbered on, however many configs it has", ctx do
      two = tenant!()
      attach!(two, ctx.laptop, ctx.one.network)
      changes!(two, ctx.laptop, 20)
      stored_again!(ctx.laptop, TenantRevisions.fill_limit() + 1)
      held = kept(ctx.laptop)
      capture_io(fn -> Release.restored() end)

      log =
        capture_log(fn -> send(self(), {:stored, changes!(two, ctx.laptop, 30)}) end)

      assert_received {:stored, stored}
      refute log =~ "tenant revisions not filled"
      assert through(ctx.laptop) == stored
      assert [{tenant, number, ^stored}] = kept(ctx.laptop) -- held
      assert number == newest(held, tenant) + 1
    end

    test "a tenant's numbers that are higher than its cut gives go on by one", ctx do
      two = tenant!()
      attach!(two, ctx.laptop, ctx.one.network)
      changes!(two, ctx.laptop, 20)

      # As a release that counted more kept them.
      Repo.update_all(from(row in TenantRevision, where: row.node_id == ^ctx.laptop.id),
        inc: [number: 40]
      )

      held = kept(ctx.laptop)
      capture_io(fn -> Release.restored() end)
      stored = changes!(two, ctx.laptop, 30)

      assert held -- kept(ctx.laptop) == []
      assert [{tenant, number, ^stored}] = kept(ctx.laptop) -- held
      assert number == newest(held, tenant) + 1
    end
  end

  # What the tenant is shown of the device.
  defp shown(tenant, laptop),
    do:
      call!(tenant.credential, :get, "/networks/#{tenant.network}/nodes/#{laptop.id}/world", 200)

  defp number(%{"config" => %{"revision" => number}}), do: number

  defp newest(rows, tenant), do: Enum.max(for {^tenant, number, _stored} <- rows, do: number)

  # `count` more configs, each the device's newest again, numbered for nobody
  # because they change no tenant's cut.
  defp stored_again!(laptop, count) do
    Repo.query!(
      """
      INSERT INTO node_config_revisions (node_id, revision, renderer_version, rendered)
      SELECT newest.node_id, newest.revision + n, newest.renderer_version,
             jsonb_set(newest.rendered, '{revision}', to_jsonb(newest.revision + n))
      FROM (SELECT * FROM node_config_revisions WHERE node_id = $1
            ORDER BY revision DESC LIMIT 1) AS newest,
           generate_series(1, $2::int) AS n
      """,
      [Ecto.UUID.dump!(laptop.id), count]
    )

    {1, _marks} =
      Repo.update_all(
        from(mark in TenantRevisionMark,
          where: mark.node_id == ^laptop.id and mark.document == :config
        ),
        set: [through: Store.latest_config(laptop.id).revision]
      )
  end

  # The rows of each tenant's numbers for the device's config, and the stored
  # number they go through.
  defp kept(laptop) do
    Repo.all(
      from(row in TenantRevision,
        where: row.node_id == ^laptop.id and row.document == :config,
        order_by: [row.tenant_id, row.number],
        select: {row.tenant_id, row.number, row.stored_revision}
      )
    )
  end

  defp through(laptop) do
    Repo.one(
      from(mark in TenantRevisionMark,
        where: mark.node_id == ^laptop.id and mark.document == :config,
        select: mark.through
      )
    )
  end

  describe "the command" do
    test "only ever raises the number, and fails where the clock is behind it" do
      at = in_seconds(600)
      assert {:ok, {:raised, number}} = raised_at(at)
      assert {:ok, {:kept, ^number}} = raised_at(at)

      assert_raise RuntimeError, ~r/numbered past #{number}, and .* is less/, fn ->
        Release.restored()
      end

      assert {:error, {:behind, ^number, clock}} = raised_at(~U[2020-01-01 00:00:00Z])
      assert clock < 0
      assert ConfigFloor.number(Repo) == number

      assert {:ok, {:raised, more}} = raised_at(in_seconds(1200))
      assert more > number
      assert ConfigFloor.number(Repo) == more
    end

    test "stores nothing where the number would not fit, or is none" do
      for at <- [~U[2094-01-19 03:14:07Z], ~U[2300-01-01 00:00:00Z], ~U[2025-12-31 00:00:00Z]] do
        assert {:error, {:out_of_range, _clock}} = raised_at(at)
        assert ConfigFloor.number(Repo) == 0
      end
    end

    test "stores nothing where the database's clock and this host's are apart" do
      host = in_seconds(0)

      for apart <- [-301, 301, 100_000_000] do
        database = DateTime.add(host, apart, :second)

        assert {:error, {:clocks_apart, ^database, ^host}} =
                 ConfigFloor.raise_to_clock(Repo, database: database, host: host)

        assert ConfigFloor.number(Repo) == 0
      end

      database = DateTime.add(host, 300, :second)

      assert {:ok, {:raised, _number}} =
               ConfigFloor.raise_to_clock(Repo, database: database, host: host)
    end

    test "at the last number that fits, a config is still stored after it", ctx do
      at = DateTime.add(~U[2026-01-01 00:00:00.000000Z], 2_147_483_646, :second)
      assert {:ok, {:raised, 2_147_483_646}} = raised_at(at)
      assert changes!(ctx.one, ctx.laptop, 30) == 2_147_483_647
    end
  end

  test "a config stored by the store alone is numbered past it too", ctx do
    {:ok, {:raised, floor}} = ConfigFloor.raise_to_clock(Repo)

    {:ok, {asked, stored}} =
      Repo.transact(fn ->
        Store.lock!(Repo)
        asked = Store.next_config(Repo, ctx.laptop.id)
        {:ok, stored} = Store.put_config(Repo, ctx.laptop.id, 1, %{"revision" => asked})
        {:ok, {asked, stored}}
      end)

    assert %NodeConfigRevision{revision: ^asked} = stored
    assert asked == floor + 1
  end
end
