defmodule Sixnet.Overlay.NodeClaimsMigrationTest do
  @moduledoc """
  The migration that made `node_claims`, run down and up over nodes that exist.
  """

  # Not async: it locks and drops tables until its transaction ends.
  use Sixnet.DataCase, async: false

  import SixnetWeb.ApiHelpers

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Overlay.PlaceDecision
  alias Sixnet.Overlay.PlaceStanding
  alias Sixnet.Overlay.UserGrants

  @file_name "20261220000100_create_node_claims.exs"
  @version 20_261_220_000_100

  # What has changed `node_claims` or come to depend on it since, which goes
  # down before it and up after it, as a rollback and a migration run them.
  @later [
    {"20261228000100_add_claim_expiry.exs", 20_261_228_000_100},
    {"20261229000210_add_claim_stored_revisions.exs", 20_261_229_000_210},
    {"20261230000200_create_place_absences.exs", 20_261_230_000_200},
    {"20261230000300_create_place_standings.exs", 20_261_230_000_300},
    {"20261230000400_create_place_decisions.exs", 20_261_230_000_400}
  ]

  setup_all do
    [migration | later] =
      for {file_name, version} <- [{@file_name, @version} | @later] do
        path = Application.app_dir(:sixnet, "priv/repo/migrations/#{file_name}")
        [{migration, _beam}] = Code.require_file(path) || Code.compile_file(path)
        {version, migration}
      end

    %{migration: [migration | later]}
  end

  setup do
    %{node: gateway} = platform!()
    [one, two] = [tenant!(), tenant!()]
    laptop = join!(one)
    %{one: one, two: two, laptop: laptop, gateway: gateway.id}
  end

  defp tenant! do
    credential = credential!()
    network = network!(credential)
    %{credential: credential, network: network, person: member!(credential, network)}
  end

  defp mint!(tenant) do
    path = "/networks/#{tenant.network}/members/#{tenant.person}/enrollments"
    %{"enrollment" => material} = call!(tenant.credential, :post, path, 201, %{label: "laptop"})
    material
  end

  defp join!(tenant) do
    %{id: id} = tenant |> mint!() |> register!()
    Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)
    id
  end

  defp attach!(tenant, node) do
    material = mint!(tenant)
    request = %{enrollment_id: material["enrollment_id"], nonce: material["nonce"]}
    {:ok, _attached} = Overlay.attach_node(Repo.get!(Node, node), request)
    Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)
    material["enrollment_id"]
  end

  defp revoke!(tenant, node),
    do: call!(tenant.credential, :delete, "/networks/#{tenant.network}/nodes/#{node}", 200)

  # As `mix ecto.migrate` does it, in a transaction of its own. The test's
  # writes are checked first, as a commit would have.
  defp migrate(migrations, direction) do
    Repo.query!("SET CONSTRAINTS ALL IMMEDIATE")
    Repo.query!("SET CONSTRAINTS ALL DEFERRED")
    migrations = if direction == :down, do: Enum.reverse(migrations), else: migrations

    Repo.transaction(fn ->
      for {version, migration} <- migrations do
        # One that is written as a `change` is run backwards to go down.
        {flow, operation} =
          cond do
            function_exported?(migration, direction, 0) -> {:forward, direction}
            direction == :up -> {:forward, :change}
            true -> {:backward, :change}
          end

        Ecto.Migration.Runner.run(
          Repo,
          Repo.config(),
          version,
          migration,
          flow,
          operation,
          direction,
          log: false
        )
      end
    end)
  end

  # Every claim, without what the backfill makes afresh.
  defp claims do
    NodeClaim
    |> Repo.all()
    |> Enum.map(
      &Map.take(&1, ~w(node_id tenant_id name machine_id user_id case_runtime_id enrollment_id
                       claimed_at ended_at)a)
    )
    |> Enum.sort_by(&{&1.node_id, &1.claimed_at})
  end

  defp index? do
    %{rows: rows} =
      Repo.query!("SELECT 1 FROM pg_indexes WHERE indexname = 'enrollments_one_per_node'")

    rows != []
  end

  defp kinds(node) do
    Repo.all(from(e in NodeEvent, where: e.node_id == ^node, order_by: e.seq, select: e.kind))
  end

  test "down and up again gives every node the claim it had", ctx do
    revoked = join!(ctx.one)
    revoke!(ctx.one, revoked)
    server = machine_node!(ctx.two.credential, ctx.two.network)
    before = claims()

    assert Enum.map(before, & &1.node_id) |> Enum.sort() ==
             Enum.sort([ctx.laptop, revoked, server, ctx.gateway])

    refute index?()
    assert {:ok, _} = migrate(ctx.migration, :down)
    assert index?()
    assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('node_claims')")
    refute "claimed" in kinds(ctx.laptop)

    assert {:ok, _} = migrate(ctx.migration, :up)
    refute index?()
    assert claims() == before

    # A claim the backfill made is as old as the node's enrolment, which is
    # what its tenant is told: never later than when the device first appeared.
    enrolled =
      Repo.one!(
        from(e in NodeEvent,
          where: e.node_id == ^ctx.laptop and e.kind == "enrolled",
          select: min(e.occurred_at)
        )
      )

    assert %{"registered_at" => registered} =
             call!(
               ctx.one.credential,
               :get,
               "/networks/#{ctx.one.network}/nodes/#{ctx.laptop}",
               200
             )

    assert {:ok, ^enrolled, 0} = DateTime.from_iso8601(registered)

    # The rows are what their streams say, so a rebuild keeps them.
    rows = NodeClaim |> Repo.all() |> Map.new(&{&1.id, {&1.node_id, &1.ended_at}})

    for node <- [ctx.laptop, revoked, server, ctx.gateway],
        do: assert({:ok, _} = Ledger.rebuild(NodeEvent.ledger_spec(), node))

    assert NodeClaim |> Repo.all() |> Map.new(&{&1.id, {&1.node_id, &1.ended_at}}) == rows

    # And the old tenant and a new one can do what they could.
    attach!(ctx.two, ctx.laptop)
    assert %{"status" => "revoked"} = revoke!(ctx.one, ctx.laptop)
    assert Repo.get!(Node, ctx.laptop).status == :active
  end

  test "going down is refused while a person keeps a device out", ctx do
    %{credential: credential, network: network, person: person} = ctx.one
    place_gateway!(credential, network)

    place = fn ->
      assert {:ok, _} = UserGrants.reconcile(person)
      Repo.get_by!(NodeGrant, node_id: ctx.laptop, organization_id: network).status
    end

    assert place.() == :active
    before = claims()
    claim = Repo.one!(from(c in NodeClaim, where: c.node_id == ^ctx.laptop))
    path = "/networks/#{network}/nodes/#{ctx.laptop}/absence"
    call!(credential, :put, path, 200, %{enrollment_id: claim.enrollment_id}, acting(person))
    assert [%{claim_id: claim_id}] = absences = Repo.all(PlaceAbsence)
    assert [%{claim_id: ^claim_id, standing: :in}] = standings = Repo.all(PlaceStanding)
    assert claim_id == claim.id
    [absence, standing, _decision] = Enum.take(ctx.migration, -3)

    refused = fn migrations, table ->
      assert_raise Postgrex.Error, ~r/cannot roll back #{table}: 1 row/, fn ->
        migrate(migrations, :down)
      end

      assert claims() == before
      refute place.() == :active
    end

    # What the network has for it goes first, by its own migration and by every one
    # down to the claims'. Then what the person chose.
    for migrations <- [[standing], ctx.migration] do
      refused.(migrations, "place_standings")
      assert {Repo.all(PlaceAbsence), Repo.all(PlaceStanding)} == {absences, standings}
    end

    Repo.delete_all(PlaceStanding)

    for migrations <- [[absence], Enum.drop(ctx.migration, -2)] do
      refused.(migrations, "place_absences")
      assert Repo.all(PlaceAbsence) == absences
      # Written down again by the run that asked for a place.
      Repo.delete_all(PlaceStanding)
    end

    # With the rows deleted, as the messages say, they go down.
    Repo.delete_all(PlaceAbsence)

    for migrations <- [[standing], [absence, standing], ctx.migration] do
      assert {:ok, _} = migrate(migrations, :down)
      assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('place_standings')")
      assert {:ok, _} = migrate(migrations, :up)
      assert claims() == before
      refute Repo.exists?(PlaceAbsence) or Repo.exists?(PlaceStanding)
    end

    assert place.() == :active
  end

  test "going down is refused while there is a decision of a network's", ctx do
    %{credential: credential, network: network} = ctx.one
    before = claims()
    call!(credential, :put, "/networks/#{network}/device-approval", 200)
    assert [%{kind: "approval_on"}] = decisions = Repo.all(PlaceDecision)
    decision = List.last(ctx.migration)

    for migrations <- [[decision], ctx.migration] do
      assert_raise Postgrex.Error, ~r/cannot roll back place_decisions: 1 row/, fn ->
        migrate(migrations, :down)
      end

      assert {claims(), Repo.all(PlaceDecision)} == {before, decisions}
    end

    # With none it goes, and comes back as it was: a row, and no change to it.
    Repo.query!("TRUNCATE place_decisions")
    assert {:ok, _} = migrate([decision], :down)
    assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('place_decisions')")
    assert {:ok, _} = migrate([decision], :up)
    call!(credential, :delete, "/networks/#{network}/device-approval", 200)
    assert [%{kind: "approval_off"} = row] = Repo.all(PlaceDecision)

    assert_raise Postgrex.Error, ~r/place_decisions is append-only/, fn ->
      Repo.transaction(fn -> Repo.delete!(row) end)
    end
  end

  describe "a device two tenants have had" do
    defp refused_down(ctx) do
      assert_raise Postgrex.Error, ~r/cannot roll back node_claims: 1 active node/, fn ->
        migrate(ctx.migration, :down)
      end
    end

    test "is not handed to one of them by going down", ctx do
      attach!(ctx.two, ctx.laptop)
      before = claims()
      refused_down(ctx)
      assert claims() == before

      # Nor to the first when only the second has it now.
      revoke!(ctx.one, ctx.laptop)
      refused_down(ctx)
    end

    test "goes back to the first once the second has let go", ctx do
      spent = attach!(ctx.two, ctx.laptop)
      revoke!(ctx.two, ctx.laptop)

      assert {:ok, _} = migrate(ctx.migration, :down)
      # Read by the column: what came later is down as well, the enrolment's too.
      assert Repo.one!(from(e in Enrollment, where: e.id == ^spent, select: e.node_id)) == nil
      assert kinds(ctx.laptop) -- ~w(claimed claim_ended) == kinds(ctx.laptop)

      assert {:ok, _} = migrate(ctx.migration, :up)
      assert [claim] = Repo.all(from(c in NodeClaim, where: c.node_id == ^ctx.laptop))
      assert {claim.user_id, claim.ended_at} == {ctx.one.person, nil}
    end

    test "can be rolled back over when neither has it", ctx do
      attach!(ctx.two, ctx.laptop)
      for tenant <- [ctx.one, ctx.two], do: revoke!(tenant, ctx.laptop)
      assert {:ok, _} = migrate(ctx.migration, :down)
      assert {:ok, _} = migrate(ctx.migration, :up)
      assert [claim] = Repo.all(from(c in NodeClaim, where: c.node_id == ^ctx.laptop))
      assert claim.ended_at
    end
  end
end
