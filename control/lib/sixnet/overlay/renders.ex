defmodule Sixnet.Overlay.Renders do
  @moduledoc """
  Which nodes are owed a render, asked of the ledgers rather than of a queue.

  `Sixnet.Overlay.RenderWorker.enqueue/1` is the outbox: every fact that
  moves a document queues its render inside the transaction that wrote the
  fact, so a render owed cannot be lost to a process that died. This is the
  second net, and it is not a copy of the first — it derives the answer from
  the facts themselves, which is the only thing that survives a queue that lost
  a row, a job discarded past `max_attempts`, a deploy that shipped a renderer
  bug and a fix behind it, or a `mix ledger.rebuild` that moved a projection
  underneath documents nobody re-rendered.

  `Sixnet.Overlay.ReconcileWorker` runs it every minute.

  ## The comparison

  For each active node: the newest signal that can move its documents, against
  `overlay_render_marks.rendered_at`. Newer means owed.

  Five of the seven signals are ledgers, and each one reaches the node
  differently:

    * `node_events` — the node's own stream, by `node_id`;
    * `node_grant_events` — through `node_grants`, its place in each tenant;
    * `node_service_events` — through `node_services`, what it publishes;
    * `reach_grant_events` — through `reach_grants` at **either** end: the
      paths it holds as grantee, and the paths pointing at a service it hosts.
      A World carries both directions, so both move it. The two ends are two
      arms of the union rather than one arm with an `OR`, because they are
      reached by two different indexes and a disjunction across them leaves the
      planner no index it can drive the arm from;
    * `org_egress_events` — through its live grants, for every organization it
      is placed in.

  A policy adds three, because a policy's rule is compiled into the World of
  every node it joins and no path says which those are. Each reaches every
  node placed in the organization that holds the policy:

    * `network_policy_events` — the policy itself;
    * `node_grant_events` — a place made, ended or tagged moves what a rule
      names;
    * `node_service_events`, the `declared` and `removed` of a service that is
      not for others, where a rule of the policy names its port — the port is
      taken out of every rule whose source is not the gateway while the
      service stands (`Sixnet.Overlay.Policy.Compiler.shut_port/1`), so its
      arrival and its end move the rule in every node's copy. A port no rule
      names is in nobody's copy: `names_port?/2` there, and here the same
      question asked of the stored policy (`named_ports/1`), true of a port
      any `port_ranges` in it holds. By the
      service's kind and the policy as they are now. It reaches the nodes of
      every organization this one exports to over an active link as well,
      whose ceiling is compiled from the same ports.
      `Sixnet.Overlay.Services` leaves one job owed in the transaction that
      writes the event, and that job queues the same nodes
      (`Sixnet.Overlay.FarEndsWorker`).

  The other two are not events at all, and that is the point of them: they are
  the two ways a node's World can stop being true while every ledger stays
  silent.

    * **A path that lapsed by the clock.** A `reach_grant` with an
      `expires_at` renders a filter until that instant and none afterwards, and
      the instant arriving writes no event — nothing happened, something merely
      stopped being true. So an active grant whose expiry falls between the
      node's watermark and now is a render owed at either end.
      `reach_grants_expires_at_index` is what makes that arm a range scan of
      the handful of paths that lapsed in the last few minutes rather than a
      scan of the table.
    * **An organization renamed.** A World carries each tenant's **slug** — in
      the node's own names, in its peers' names, in every DNS answer — so
      renaming an organization moves the document of every node placed in it,
      and the rename is an `UPDATE` on `organizations`, not an overlay fact.
      `updated_at` is the only signal there is, and it is a wide one: any
      column of that row moving re-renders the tenant's nodes. That is
      accepted. The cheap direction is a render that reports `:unchanged`.

  And one more that no ledger records: **the certificate authority's roots.**
  Every node's config document carries them, so a root being staged beside
  another (`overlay_ca_keys.inserted_at`) or retired (`retired_at`) moves
  every node's document at once. `Sixnet.Overlay.CARotation` queues the fleet
  in the transaction that changes them, and this is what finds a render that
  was queued there and came to nothing. An installation's first root is not a
  signal: a render mints it, and no document is older than it. The table
  holds a handful of rows.

  A node with **no mark at all** is owed one unconditionally. That is the
  ordinary state of a node whose first render has not run yet, and it is also
  what makes the reconciler self-starting on an installation that had no marks
  before this landed.

  ## Why the comparison carries slack

  The mark is compared against `rendered_at` minus
  `:reconcile_slack_seconds` (five minutes by default), which makes every
  render look that much older than it was. Two skews it absorbs, and both are
  real:

    * **Transaction start.** A ledger event's `inserted_at` is stamped by Ecto
      when the INSERT is issued, not when it commits. An event inserted at T
      inside a transaction that commits at T+20s was invisible to a render
      whose watermark reads T+5s, and comparing raw timestamps would call that
      render current. The slack is the longest write transaction we are willing
      to be wrong about.
    * **Two clocks.** The mark is the database's `clock_timestamp()`; the
      events carry the writer's. In production those are different hosts, and a
      few hundred milliseconds of NTP disagreement between them would otherwise
      decide whether a node gets re-rendered.

  It errs towards re-rendering, which is the cheap direction: a render of
  unmoved facts writes nothing, spends no change seq and wakes no head — it
  costs a handful of reads and reports `:unchanged`. The expensive direction is
  a node left holding a World that no longer describes the network.

  The visible consequence is that a node whose facts moved inside the slack is
  re-enqueued on every pass. A pass runs outside any transaction, so
  `Sixnet.Overlay.RenderWorker.enqueue/1` joins a render already waiting for
  the node, and the cost is bounded at one render per node per minute for five
  minutes after its last event. Those renders are queued behind every render
  a fact queues (`stale_nodes/1`, `suspected`), so that a signal which moved a
  whole network does not put that network in front of another's render once a
  minute for five minutes after it.

  ## A render that is certainly owed comes before one the slack suspects

  A batch is bounded, and the slack makes a node look owed for five minutes
  after every render that followed a signal. When one signal moves more nodes
  than a batch holds — a root staged or retired moves every one — the nodes
  that were rendered in answer to it would fill each batch for those five
  minutes, and a node whose render was lost would wait behind them.

  So a pass asks twice. First for the nodes owed a render on the raw
  comparison, with no slack: no mark, or a signal later than the mark. Those
  are owed whatever the skews are. Then, with whatever room the batch has
  left, for the nodes only the slack suspects. Each list is in `n.id` order.
  `stale_nodes/1` answers the two apart, because the pass queues them apart:
  the first where every render goes, the second behind.

  ## The shape, and the shape it would take next

  This is two queries per pass, the same one at two slacks — a scan of the
  active nodes with a correlated `EXISTS` per node — each bounded by
  `:reconcile_batch` and ordered by `n.id`, so a pass does a bounded amount of
  work whatever the fleet has been doing. The
  ledgers' `inserted_at` indexes
  (`20260829032157_index_overlay_reconcile_scan.exs`) are what keep each arm to
  the tail of its stream.

  If that cost ever bites, the next step is the **inversion**: instead of
  asking every node whether anything has happened, ask each ledger for the
  events of the last few minutes and map those to nodes — a recent slice, once,
  driven by the same `inserted_at` indexes, with the node scan gone entirely.
  It is strictly narrower and it is deliberately not what is written here: the
  recent slice can only find nodes whose facts moved inside the window it
  looks at, so it needs a second, slower sweep beside it for the node whose
  render was lost rather than merely owed — which is the whole reason this
  module exists. Invert when the scan is the cost; keep a full pass on a
  longer period when you do.
  """

  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Repo

  # The kinds in the table, and those of them whose service is for others, as
  # SQL lists. A service that is not for others is one of the rest, or one of
  # a kind with no row that carries no `reach` other nodes are in
  # (`Sixnet.Overlay.Kinds.for_others?/1`).
  @kinds Enum.map_join(Kinds.names(), ", ", &"'#{&1}'")
  @for_others Enum.map_join(Kinds.for_others(), ", ", &"'#{&1}'")

  # The four sets at the head are the last signal of a policy, worked out
  # once for the statement and not once for each node, which is what the
  # other arms do and what this one cannot afford: asked of each node it read
  # every service of the node's organizations and walked the policy for each,
  # and a pass over four hundred nodes ran past the statement's timeout, so
  # that no render owed for any reason was found.
  #
  #   * `doors`: each port a service that is not for others holds or has held
  #     in an organization that has a policy, with the latest moment an event
  #     took it out of the rules or put it back. It starts from the policies,
  #     of which there are few, takes their services of those kinds, and reads
  #     each one's own events by `(node_service_id, seq)`: a service has a
  #     handful, since a declaration that finds it standing appends nothing.
  #     The events of every other service, which are most of the ledger, are
  #     not read, so it grows with the doors and not with the ledger. No time
  #     bounds it, because the time that matters is each node's own mark; the
  #     comparison against the mark is made per node below, as for every arm.
  #   * `named`: the ports the rules of each of those organizations' policies
  #     name, as one set of ranges for each (`named_ports/1`). A policy is
  #     walked once, whatever the number of ports its organization's doors
  #     have held. Asked of each port instead, the policy was walked once for
  #     each pair of organization and port, and a removed service never leaves
  #     `doors`: forty thousand such pairs under a policy of five hundred
  #     rules ran past the statement's timeout.
  #   * `shut`: of the doors, those whose port is in its organization's set,
  #     to one moment for each organization. The set holds a port that any
  #     `port_ranges` anywhere in the stored document holds, and
  #     `Compiler.names_port?/2` answers the same of every document, one the
  #     parser would not write among them: a test asks both of documents made
  #     at random and holds them equal.
  #   * `far_ends`: the organization itself, and every organization it exports
  #     to over an active link. A link to a closed organization is not left
  #     out, as it is where the event is queued: that only names more.
  #   * `per_node`: the latest of those moments for each node that has an
  #     active place in one of those organizations. This is the set the
  #     per-node question reads, joined to the node once. Asked of `far_ends`
  #     for each node instead, the whole of `far_ends` was read for every
  #     node, which a set that is only held in memory has no index against:
  #     the nodes times the organizations with a shut port and their links.
  #
  # `MATERIALIZED`, so that the planner cannot fold a set back into the
  # per-node question.
  #
  # `EXISTS` rather than `max(...)`: the question is whether ANY signal
  # outruns the mark, so the predicate goes inside and Postgres stops at the
  # first row that answers it. The arms are `UNION ALL` and not `UNION` for the
  # same reason — nothing here needs the signals de-duplicated, only counted to
  # one.
  #
  # `clock_timestamp()` and not `now()`, for the same reason
  # `Sixnet.Overlay.Render.Store.clock/1` uses it: inside a transaction
  # `now()` is the instant the transaction STARTED, and a pass that opened its
  # transaction a minute ago would ask whether a path had lapsed as of a minute
  # ago. `AT TIME ZONE 'UTC'` because every timestamp column here is
  # `timestamp without time zone` holding UTC, and comparing one against a
  # `timestamptz` casts it through the SESSION's TimeZone — whatever the
  # connecting host happens to be set to.
  #
  # It is a filter and not the arm's scan boundary, which is what keeps it off
  # the index: the LOWER bound is `expires_at > m.rendered_at - slack`, a value
  # fixed for each outer row, so `reach_grants_expires_at_index` is driven from
  # there and the volatile upper bound only rejects the tail.
  #
  # `named_ports/1` reads a document as the path
  # `$.**.port_ranges ? (@[0] <= $port && @[1] >= $port)` does, which is what
  # the statement asked of each port before, and gives every port that path
  # is true of at once:
  #
  #   * every value under a key `port_ranges`, at any depth (`strict`, so that
  #     a value reached through a list is given once and not twice; it is
  #     silent about what has no such key);
  #   * of such a value that is a list, each member; any other value has
  #     none;
  #   * of a member that is a list of two or more, the span from its first to
  #     its second. A first or a second that is itself a list stands for any
  #     of its own members, so the span runs from the least number in the
  #     first to the greatest in the second. What is no number is in no span,
  #     and a span whose first is past its second holds no port.
  #
  # `-> 0` and `-> 1` of what is no list, or of a list too short, are null, and
  # a span with a null end holds no port.
  #
  # Each policy is walked for each statement, so what it costs for one rule
  # counts: over two thousand policies of a hundred rules each, the two
  # subqueries asked of every rule, plain pair of numbers or not, took the
  # comparison from six tenths of a second to two and a half. They are asked
  # only of an end that is a list, which the parser writes nowhere, and
  # `OFFSET 0` keeps the planner from working out both ends twice, once to
  # compare them and once to give them.
  @named_ports """
  (SELECT range_agg(numrange(span.first, span.last, '[]'))
     FROM (SELECT CASE jsonb_typeof(member.value -> 0)
                    WHEN 'number' THEN (member.value ->> 0)::numeric
                    WHEN 'array' THEN
                      (SELECT min((n.value #>> '{}')::numeric)
                         FROM jsonb_array_elements(member.value -> 0) n
                        WHERE jsonb_typeof(n.value) = 'number') END AS first,
                  CASE jsonb_typeof(member.value -> 1)
                    WHEN 'number' THEN (member.value ->> 1)::numeric
                    WHEN 'array' THEN
                      (SELECT max((n.value #>> '{}')::numeric)
                         FROM jsonb_array_elements(member.value -> 1) n
                        WHERE jsonb_typeof(n.value) = 'number') END AS last
             FROM jsonb_path_query(DOCUMENT, 'strict $.**."port_ranges"', '{}', true)
                    AS ranges(value)
            CROSS JOIN LATERAL jsonb_array_elements(
                    CASE WHEN jsonb_typeof(ranges.value) = 'array'
                         THEN ranges.value
                         ELSE '[]'::jsonb END) member
           OFFSET 0) span
    WHERE span.first <= span.last)
  """

  @stale_sql """
  WITH doors AS MATERIALIZED (
    SELECT s.organization_id, s.port, max(e.inserted_at) AS at
      FROM network_policies np
      JOIN node_services s ON s.organization_id = np.organization_id
      JOIN node_service_events e ON e.node_service_id = s.id
     WHERE np.parsed_policy IS NOT NULL
       AND s.kind NOT IN (#{@for_others})
       AND (s.kind IN (#{@kinds}) OR s.reach IS NULL OR s.reach NOT IN ('open', 'owner'))
       AND e.kind IN ('declared', 'removed')
     GROUP BY s.organization_id, s.port
  ),
  named AS MATERIALIZED (
    SELECT np.organization_id,
           #{String.replace(@named_ports, "DOCUMENT", "np.parsed_policy")} AS ports
      FROM network_policies np
     WHERE np.organization_id IN (SELECT d.organization_id FROM doors d)
  ),
  shut AS MATERIALIZED (
    SELECT d.organization_id, max(d.at) AS at
      FROM doors d
      JOIN named nm ON nm.organization_id = d.organization_id
     WHERE d.port::numeric <@ nm.ports
     GROUP BY d.organization_id
  ),
  far_ends AS MATERIALIZED (
    SELECT sh.organization_id, sh.at
      FROM shut sh
    UNION ALL
    SELECT l.consumer_org_id, sh.at
      FROM shut sh
      JOIN org_links l ON l.provider_org_id = sh.organization_id
     WHERE l.status = 'active'
  ),
  per_node AS MATERIALIZED (
    SELECT g.node_id, max(f.at) AS at
      FROM far_ends f
      JOIN node_grants g ON g.organization_id = f.organization_id
     WHERE g.status = 'active'
     GROUP BY g.node_id
  )
  SELECT n.id
  FROM nodes n
  LEFT JOIN overlay_render_marks m ON m.node_id = n.id
  LEFT JOIN per_node pn ON pn.node_id = n.id
  WHERE n.status = 'active'
    AND (
      m.node_id IS NULL
      OR EXISTS (
        SELECT 1
        FROM (
          SELECT e.inserted_at AS at
            FROM node_events e
           WHERE e.node_id = n.id
          UNION ALL
          SELECT e.inserted_at
            FROM node_grant_events e
            JOIN node_grants g ON g.id = e.node_grant_id
           WHERE g.node_id = n.id
          UNION ALL
          SELECT e.inserted_at
            FROM node_service_events e
            JOIN node_services s ON s.id = e.node_service_id
           WHERE s.node_id = n.id
          UNION ALL
          SELECT e.inserted_at
            FROM reach_grant_events e
            JOIN reach_grants r ON r.id = e.reach_grant_id
           WHERE r.grantee_node_id = n.id
          UNION ALL
          SELECT e.inserted_at
            FROM reach_grant_events e
            JOIN reach_grants r ON r.id = e.reach_grant_id
            JOIN node_services s ON s.id = r.service_id
           WHERE s.node_id = n.id
          UNION ALL
          SELECT e.inserted_at
            FROM org_egress_events e
            JOIN node_grants g ON g.organization_id = e.organization_id
           WHERE g.node_id = n.id AND g.status = 'active'
          UNION ALL
          SELECT e.inserted_at
            FROM network_policy_events e
            JOIN node_grants g ON g.organization_id = e.organization_id
           WHERE g.node_id = n.id AND g.status = 'active'
          UNION ALL
          SELECT e.inserted_at
            FROM node_grant_events e
            JOIN network_policies np ON np.organization_id = e.organization_id
            JOIN node_grants g ON g.organization_id = e.organization_id
           WHERE np.parsed_policy IS NOT NULL
             AND g.node_id = n.id
             AND g.status = 'active'
          UNION ALL
          SELECT pn.at
          UNION ALL
          SELECT k.inserted_at
            FROM overlay_ca_keys k
           WHERE EXISTS (
                   SELECT 1 FROM overlay_ca_keys older WHERE older.inserted_at < k.inserted_at
                 )
          UNION ALL
          SELECT k.retired_at
            FROM overlay_ca_keys k
           WHERE k.retired_at IS NOT NULL
          UNION ALL
          SELECT r.expires_at
            FROM reach_grants r
            LEFT JOIN node_services s ON s.id = r.service_id
           WHERE r.status = 'active'
             AND r.expires_at IS NOT NULL
             AND r.expires_at <= (clock_timestamp() AT TIME ZONE 'UTC')
             AND (r.grantee_node_id = n.id OR s.node_id = n.id)
          UNION ALL
          SELECT o.updated_at
            FROM networks o
            JOIN node_grants g ON g.organization_id = o.id
           WHERE g.node_id = n.id AND g.status = 'active'
        ) t
        WHERE t.at > m.rendered_at - make_interval(secs => $1::int)
      )
    )
  ORDER BY n.id
  LIMIT $2
  """

  @doc """
  The active nodes whose newest signal outruns their render watermark, at most
  `:limit` of them: first the ones owed a render with no slack at all, oldest
  node id first, and then, in the room that leaves, the ones owed one only
  within the slack, oldest node id first.

  `:slack_seconds` overrides the configured cushion described in the
  moduledoc, and exists so a test can ask the comparison itself rather than the
  comparison plus a cushion wide enough to swallow the test. `:limit` overrides
  `:reconcile_batch`.

  Within each of the two the order is `n.id` and not "most stale first",
  deliberately. A UUIDv7 id sorts by the instant the node was enrolled, so a
  batch is a stable prefix of the fleet rather than a sample that reshuffles
  every minute: the same nodes are queued until they are rendered, and only
  then does the pass reach the next ones. See "A render that is certainly owed
  comes before one the slack suspects" for why there are two.

  Active nodes only. A revoked node has no document in any tenant and never
  will — its removal reaches the head as a `DELETE`, not as a render — so it is
  not owed one however many events its stream carries.
  """
  @spec stale_node_ids(keyword()) :: [Ecto.UUID.t()]
  def stale_node_ids(opts \\ []) do
    %{owed: owed, suspected: suspected} = stale_nodes(opts)
    owed ++ suspected
  end

  @doc """
  `stale_node_ids/1` with the two kept apart: `owed`, the nodes owed a render
  with no slack at all, and `suspected`, the nodes in the room that leaves
  that are owed one only within the slack. No node is in both.

  The reconciler queues the second behind every render a fact queues
  (`Sixnet.Overlay.RenderWorker.behind/0`). A node only the slack names has
  been rendered since its last signal, as far as the two clocks say, and its
  render is a second look that almost always changes nothing; a whole network
  is named that way for five minutes after one event moved it.
  """
  @spec stale_nodes(keyword()) :: %{owed: [Ecto.UUID.t()], suspected: [Ecto.UUID.t()]}
  def stale_nodes(opts \\ []) do
    slack = Keyword.get(opts, :slack_seconds, slack_seconds())
    limit = Keyword.get(opts, :limit, batch())

    owed = stale(0, limit)

    if slack == 0 or length(owed) >= limit do
      %{owed: owed, suspected: []}
    else
      # The suspected list holds the owed ones too, so asking it for `limit`
      # leaves enough to fill the room once they are taken out.
      %{owed: owed, suspected: Enum.take(stale(slack, limit) -- owed, limit - length(owed))}
    end
  end

  @doc """
  The ports a stored policy names, as SQL: an expression that is the set of
  ranges (`nummultirange`) every `port_ranges` in `document` holds, wherever
  it is, and is null where they hold none. `document` is SQL for a `jsonb`
  value. A port is named when `port::numeric <@` that set is true.

  `Sixnet.Overlay.Policy.Compiler.names_port?/2` is the same question asked of
  the document in memory, and a test holds the two to one answer.
  """
  @spec named_ports(String.t()) :: String.t()
  def named_ports(document) when is_binary(document),
    do: String.replace(@named_ports, "DOCUMENT", document)

  # Without compiling the statement (`jit`). PostgreSQL decides that by its
  # estimate, and it takes each function that opens a `jsonb` value for a
  # hundred or a thousand rows whatever the value holds: the ports of one
  # policy are estimated at hundreds of thousands, where the statement for a
  # small deployment takes a few milliseconds. It would be compiled at every
  # pass, which takes longer than running it does. The setting is for the
  # transaction, and in a caller's own transaction it lasts to that one's end.
  defp stale(slack, limit) do
    {:ok, %Postgrex.Result{rows: rows}} =
      Repo.transact(fn ->
        Ecto.Adapters.SQL.query!(Repo, "SET LOCAL jit = off", [])
        {:ok, Ecto.Adapters.SQL.query!(Repo, @stale_sql, [slack, limit])}
      end)

    Enum.map(rows, fn [node_id] -> Ecto.UUID.load!(node_id) end)
  end

  @doc """
  The World the head serves for `head_node_id`, or why there is none.

  The head addresses a node by its own id and nothing else, so this is the
  only place `nodes.head_node_id` is a lookup key rather than a column
  somebody stored.

  Four answers, and only the first carries a document:

    * `{:ok, %WorldRevision{}}` — the newest revision rendered for that node;
    * `{:error, :unknown_node}` — no node carries that head node id. This is
      not evidence of removal: registration or routing may be incomplete;
    * `{:error, :removed}` — the recorded node is revoked. This is explicit
      authority for the head to forget its registration and cached World;
    * `{:error, :not_rendered}` — the node exists and no render has written a
      World for it yet. The ordinary state of a node between its registration
      and the render queued in that same transaction, and of every node in an
      organization that has no gateway listener. There is nothing to serve and
      nothing to synthesise: the change stream delivers the real document when
      the render lands.
  """
  @spec world_for_head(String.t()) ::
          {:ok, WorldRevision.t()} | {:error, :unknown_node | :removed | :not_rendered}
  def world_for_head(head_node_id) when is_binary(head_node_id) do
    case Repo.get_by(Node, head_node_id: head_node_id) do
      nil -> {:error, :unknown_node}
      %Node{status: :revoked} -> {:error, :removed}
      %Node{id: id} -> rendered(Store.latest_world(id))
    end
  end

  defp rendered(nil), do: {:error, :not_rendered}
  defp rendered(%WorldRevision{} = world), do: {:ok, world}

  @doc "The cushion `stale_node_ids/1` applies by default, in seconds."
  @spec slack_seconds() :: non_neg_integer()
  def slack_seconds, do: setting(:reconcile_slack_seconds)

  @doc "The most nodes one `stale_node_ids/1` call will name."
  @spec batch() :: pos_integer()
  def batch, do: setting(:reconcile_batch)

  # Read on every call rather than into a module attribute: an operator
  # widening the slack or the batch on a running installation should not need a
  # deploy to be believed.
  defp setting(key) do
    :sixnet
    |> Application.fetch_env!(Sixnet.Overlay)
    |> Keyword.fetch!(key)
  end
end
