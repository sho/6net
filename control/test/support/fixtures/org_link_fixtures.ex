defmodule Sixnet.OrgLinkFixtures do
  @moduledoc """
  Two organizations joined by a link, and the ways a test breaks one.

  `linked!/1` is a provider that exports its tagged nodes to a consumer on
  tcp 5432, a link the consumer has accepted, and a consumer policy that lets
  one member reach what the link brings. Everything goes through the API, as
  a tenant's would.

  `stopped_at/2` runs a writer and kills it at a statement, which is how a
  test leaves the second of a writer's two steps undone. `spoil!/1` makes one
  guest's end a write the application refuses, and `mend!/1` undoes that.

  `refuse_in_the_database!/1`, `refuse_guest_for!/1`, `constrain!/1` and
  `turn_away!/1` make the database refuse one guest's write, each in a way
  that arrives as a different error. They change a table's definition inside
  the test's transaction, which locks that table against every other
  connection until the test ends: only for a module that is not `async`.
  """

  import Ecto.Query
  import ExUnit.Assertions
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.Renders
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  @export_tag "tag:shared-db"

  @doc """
  A provider (`partner`) linked to a consumer (`acme`), rendered.

  `hosts:` is how many of the provider's nodes are exported, one by default.
  `ctx.hosts` are their ids, `ctx.guests` their guest grants in the consumer,
  in the same order.
  """
  def linked!(opts \\ []) do
    platform!()
    cred = credential!()
    acme = network!(cred)
    partner = network!(cred)
    acme_org = Repo.get!(Network, acme)
    partner_org = Repo.get!(Network, partner)

    ada_id = UUIDv7.generate()
    ops_id = UUIDv7.generate()
    call!(cred, :put, "/people/#{ada_id}", 200, %{label: "ada", handle: "ada@acme.test"})
    call!(cred, :put, "/people/#{ops_id}", 200, %{label: "ops", handle: "ops@partner.test"})
    call!(cred, :put, "/networks/#{acme}/members/#{ada_id}", 200)
    call!(cred, :put, "/networks/#{partner}/members/#{ops_id}", 200)

    gateway_fixture(Actor.new(:user, id: ada_id, network_id: acme, role: :manage))
    gateway_fixture(Actor.new(:user, id: ops_id, network_id: partner, role: :manage))

    ada_laptop = node!(acme, %{user_id: ada_id})

    ctx = %{
      cred: cred,
      acme: acme,
      acme_org: acme_org,
      partner: partner,
      partner_org: partner_org,
      ada_id: ada_id,
      ops_id: ops_id,
      ada_laptop: ada_laptop
    }

    export!(ctx)
    hosts = for _ <- 1..Keyword.get(opts, :hosts, 1), do: host!(ctx)

    %{"link" => %{"id" => link_id}, "token" => token} =
      call!(cred, :post, "/networks/#{partner}/links", 201, %{consumer_slug: acme_org.slug})

    call!(cred, :post, "/networks/#{acme}/links/accept", 200, %{token: token})

    call!(cred, :put, "/networks/#{acme}/policy", 200, %{
      policy: """
      {
        "grants": [
          { "src": ["ada@acme.test"], "dst": ["link:#{partner_org.slug}/*"], "ip": ["tcp:5432"] }
        ]
      }
      """
    })

    settle()

    Map.merge(ctx, %{
      link_id: link_id,
      link: Repo.get!(OrgLink, link_id),
      hosts: hosts,
      guests: Enum.map(hosts, &guest!(&1, acme))
    })
  end

  @doc "The provider's policy that exports its tagged nodes to the consumer."
  def export!(ctx) do
    call!(ctx.cred, :put, "/networks/#{ctx.partner}/policy", 200, %{
      policy: """
      {
        "tagOwners": { "#{@export_tag}": ["*"] },
        "exports": [ { "to": "#{ctx.acme_org.slug}", "dst": ["#{@export_tag}"], "ip": ["tcp:5432"] } ]
      }
      """
    })
  end

  @doc "The provider's policy with the export taken out."
  def export_nothing, do: ~s({ "tagOwners": { "#{@export_tag}": ["*"] } })

  @doc "One more of the provider's nodes, tagged so that the export names it."
  def host!(ctx) do
    host = node!(ctx.partner, %{machine_id: machine!(ctx.cred, ctx.partner)})
    tag!(ctx, host)
    host
  end

  def tag!(ctx, host) do
    call!(
      ctx.cred,
      :put,
      "/networks/#{ctx.partner}/nodes/#{host}/tags",
      200,
      %{tags: [@export_tag]},
      acting(ctx.ops_id)
    )
  end

  @doc "A node's guest grant in an organization, with its organization loaded."
  def guest!(node_id, organization_id) do
    NodeGrant
    |> Repo.get_by!(node_id: node_id, organization_id: organization_id)
    |> Repo.preload(:organization)
  end

  @doc "A node's grant in an organization, or `nil`."
  def grant(node_id, organization_id),
    do: Repo.get_by(NodeGrant, node_id: node_id, organization_id: organization_id)

  @doc "The address a guest holds in the consumer."
  def guest_address(%NodeGrant{} = guest), do: Render.address(guest)

  @doc "The filters in a node's World that admit to `address`."
  def admits(node_id, address) do
    world = Store.latest_world(node_id)
    Enum.filter(world.rendered["filters"], &(&1["dst"] == "#{address}/128"))
  end

  @doc "Renders every node the reconciler's raw comparison says is owed."
  def settle(rounds \\ 4) do
    case Renders.stale_node_ids(slack_seconds: 0) do
      owed when owed != [] and rounds > 0 ->
        for id <- owed, do: render(id)
        settle(rounds - 1)

      _settled ->
        :ok
    end
  end

  @doc "Renders one node, as a queue would."
  def render(node_id),
    do: Oban.Testing.perform_job(RenderWorker, %{node_id: node_id}, repo: Repo)

  @doc "The node of every render job queued, in the order queued."
  def queued do
    Repo.all(
      from(job in Oban.Job,
        where: job.worker == ^inspect(RenderWorker),
        order_by: job.id,
        select: {job.id, fragment("?->>'node_id'", job.args)}
      )
    )
  end

  @doc "The nodes of the render jobs queued since `before`, an earlier `queued/0`."
  def queued_since(before), do: (queued() -- before) |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

  @doc """
  Empties the queue, as if every job in it had run.

  A sandboxed test's transactions all carry one transaction id, so a render
  asked for joins one that is still waiting and no new job appears. A test
  that asks what a second write queued empties the queue between the two.
  """
  def emptied_queue do
    Repo.delete_all(Oban.Job)
    queued()
  end

  @doc "How many grant events there are, in every organization."
  def grant_events, do: Repo.aggregate(NodeGrantEvent, :count)

  @doc """
  Makes the end of `guest` a write the application refuses.

  Appends a `granted` whose label the grant's changeset does not accept, so
  the stream no longer folds to a valid row and the projection of the next
  event answers `{:error, changeset}`. No writer appends such an event; it
  stands for whatever makes a stream unprojectable.
  """
  def spoil!(%NodeGrant{} = guest), do: relabel!(guest, "Not A Label")

  @doc "Undoes `spoil!/1`: the stream folds to a valid row again."
  def mend!(%NodeGrant{} = guest), do: relabel!(guest, guest.dns_label)

  defp relabel!(%NodeGrant{id: id, organization_id: org_id}, label) do
    seq = Repo.one(from(e in NodeGrantEvent, where: e.node_grant_id == ^id, select: max(e.seq)))

    org_seq =
      Repo.one(
        from(e in NodeGrantEvent, where: e.organization_id == ^org_id, select: max(e.org_seq))
      )

    Repo.insert!(%NodeGrantEvent{
      node_grant_id: id,
      organization_id: org_id,
      kind: "granted",
      seq: seq + 1,
      org_seq: org_seq + 1,
      occurred_at: DateTime.utc_now(),
      payload: %{"dns_label" => label}
    })

    :ok
  end

  @doc """
  The database refuses the `deactivated` of one guest, as a guard added later
  might: a trigger that raises, which arrives as a `Postgrex.Error`.
  """
  def refuse_in_the_database!(%NodeGrant{id: id}) do
    Repo.query!("""
    CREATE FUNCTION refuse_one_guests_end() RETURNS trigger AS $$
    BEGIN
      IF NEW.node_grant_id = '#{id}' AND NEW.kind = 'deactivated' THEN
        RAISE EXCEPTION 'this guest''s end is refused';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_one_guests_end BEFORE INSERT ON node_grant_events
    FOR EACH ROW EXECUTE FUNCTION refuse_one_guests_end()
    """)

    :ok
  end

  @doc "Undoes `refuse_in_the_database!/1`."
  def allow_in_the_database! do
    Repo.query!("DROP TRIGGER refuse_one_guests_end ON node_grant_events")
    Repo.query!("DROP FUNCTION refuse_one_guests_end()")
    :ok
  end

  @doc """
  The database refuses to make a guest for `node_id`, anywhere: the same kind
  of trigger, on the `granted` that would make it.
  """
  def refuse_guest_for!(node_id) do
    Repo.query!("""
    CREATE FUNCTION refuse_one_nodes_guest() RETURNS trigger AS $$
    BEGIN
      IF NEW.kind = 'granted' AND NEW.payload->>'node_id' = '#{node_id}'
         AND NEW.payload->>'link_id' IS NOT NULL THEN
        RAISE EXCEPTION 'this node''s guest is refused';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_one_nodes_guest BEFORE INSERT ON node_grant_events
    FOR EACH ROW EXECUTE FUNCTION refuse_one_nodes_guest()
    """)

    :ok
  end

  @doc """
  A check constraint no changeset knows about, which one guest's end breaks.
  It arrives as an `Ecto.ConstraintError`, from the write of the grant's row.
  """
  def constrain!(%NodeGrant{id: id}) do
    Repo.query!("""
    ALTER TABLE node_grants ADD CONSTRAINT one_guest_stays
    CHECK (NOT (id = '#{id}' AND status = 'inactive'))
    """)

    :ok
  end

  @doc """
  A trigger that turns away every update of one guest's row and raises
  nothing, so the write updates no row: an `Ecto.StaleEntryError`.
  """
  def turn_away!(%NodeGrant{id: id}) do
    Repo.query!("""
    CREATE FUNCTION turn_away_one_guests_update() RETURNS trigger AS $$
    BEGIN
      IF OLD.id = '#{id}' THEN
        RETURN NULL;
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER turn_away_one_guests_update BEFORE UPDATE ON node_grants
    FOR EACH ROW EXECUTE FUNCTION turn_away_one_guests_update()
    """)

    :ok
  end

  @doc """
  Runs `fun` and answers `{its answer, every refusal reported meanwhile}`,
  each refusal as `{measurements, metadata}`.
  """
  def refusals(fun) do
    test = self()
    name = {__MODULE__, make_ref()}

    :telemetry.attach(
      name,
      [:sixnet, :overlay, :link_guest, :refused],
      fn _event, measurements, metadata, _config ->
        send(test, {name, measurements, metadata})
      end,
      nil
    )

    result = fun.()
    :telemetry.detach(name)
    {result, collect(name)}
  end

  defp collect(name) do
    receive do
      {^name, measurements, metadata} -> [{measurements, metadata} | collect(name)]
    after
      0 -> []
    end
  end

  @doc """
  One more provider linked into `ctx`'s consumer, exporting every node it
  has, with one node. Answers its link, its organization and that node.
  """
  def another_provider!(ctx) do
    provider = network!(ctx.cred)

    call!(ctx.cred, :put, "/networks/#{provider}/policy", 200, %{
      policy:
        ~s({ "exports": [ { "to": "#{ctx.acme_org.slug}", "dst": ["*"], "ip": ["tcp:5432"] } ] })
    })

    host = node!(provider, %{machine_id: machine!(ctx.cred, provider)})

    %{"link" => %{"id" => link_id}, "token" => token} =
      call!(ctx.cred, :post, "/networks/#{provider}/links", 201, %{
        consumer_slug: ctx.acme_org.slug
      })

    call!(ctx.cred, :post, "/networks/#{ctx.acme}/links/accept", 200, %{token: token})
    %{link_id: link_id, host: host, provider: provider}
  end

  @doc """
  Runs `fun` in a process of its own and kills that process at the first
  statement `stop?` accepts, before the statement is answered to the writer.

  For the second of a writer's two steps: the writer's own transaction has
  committed, and the step after it never runs. `stop?` is given the query's
  telemetry metadata. Fails if the writer finished without reaching it.
  """
  def stopped_at(stop?, fun) do
    test = self()
    name = {__MODULE__, make_ref()}

    :telemetry.attach(
      name,
      [:sixnet, :repo, :query],
      fn _event, _measure, meta, _config ->
        # A raise here is swallowed by telemetry, so the process is killed.
        if Process.get(name) && stop?.(meta), do: Process.exit(self(), :kill)
      end,
      nil
    )

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", [test])
        Process.put(name, true)
        fun.()
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 20_000
    :telemetry.detach(name)
    assert reason == :killed, "the writer finished without reaching the statement"
    :ok
  end
end
