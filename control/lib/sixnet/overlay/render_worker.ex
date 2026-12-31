defmodule Sixnet.Overlay.RenderWorker do
  require Logger

  @moduledoc """
  Renders one node's World and config documents, and stores whatever moved.

  `Sixnet.Overlay.Render` decides what the documents say,
  `Sixnet.Overlay.Render.Store` decides how they are numbered, and this is
  the job that puts the two together: it loads the facts, renders both
  documents, compares each against the one already stored, and writes only the
  ones that changed. It is the only caller of `Store`'s writes that renders
  anything — `Sixnet.Overlay.LiveFire.republish_world/0` re-serves one
  node's current document, unchanged, to give a head that was away something to
  catch up on, and says there why it is allowed to.

  ## Durable, never `AfterCommit`

  Every ledger append that affects reachability inserts one of these **in the
  same transaction** (`enqueue/1`), so a fact that committed leaves a render
  owed even if the process that owed it died a microsecond later. A hint queued
  on the process dictionary — `Sixnet.AfterCommit` — is exactly the
  wrong tool: it announces to whoever is listening and is gone if nobody is,
  which is fine for a browser that can pull the truth back and useless for a
  head that would never learn the World had moved.

  `Sixnet.Overlay.ReconcileWorker` is the second net, for the render whose
  job was lost rather than merely delayed.

  ## A transaction's own job, and no other

  A fact has to be rendered by a job that starts after the fact has
  committed. A transaction can count on that only for a job it inserted
  itself: until the transaction commits nothing else can see the row, so no
  queue can start it.

  A job that is already waiting is different. The transaction that queued it
  has committed, so a queue may start it at any moment. If it starts while
  this transaction is still open it reads rows without this fact, and nothing
  renders the node again until the reconciler's next minute. For a withdrawn
  path that is a minute in which the path stays open at its host.

  So `enqueue/1` called inside a transaction joins only a waiting job that the
  same transaction queued, and otherwise inserts one. Each job carries the
  database's id for the transaction that queued it, `queued_in` in its `meta`,
  which is how a second call in one transaction finds the first's. A job that
  is `:executing` is joined by nobody: it has loaded its rows.

  Called outside a transaction it has nothing uncommitted, so a waiting job
  that starts will start after everything the caller knows of, and it joins
  one. But not every job that reads as waiting will start. A render that is
  running has cancelled the jobs behind it and may not have committed yet:
  to everyone else they still read as waiting, and that render may have read
  its rows before the caller's fact committed. Such a job is locked by the
  render that cancelled it, so the lookup takes `FOR UPDATE SKIP LOCKED`: it
  passes over a job a render holds and a new one is inserted. And it writes
  the job it joins, unchanged, for the render that has fixed its moment and not
  yet cancelled: its cancel is refused, and it starts over at a later moment
  ("One moment" below). The lookup also passes over a job a queue is fetching
  or the stager is moving at that moment, which costs a render with nothing
  to write.

  The sandbox hides this rule from an ordinary test. There every
  `Repo.transaction` of a test runs inside the one transaction the sandbox
  opened, so two of them report one transaction id and the second joins the
  first's job, as if they were one. Only the tests that commit on connections
  of their own, `Sixnet.Overlay.RenderOutboxConcurrencyTest`, exercise "a job
  another transaction left waiting is not joined".

  The job is not unique in Oban's sense. Oban's unique insert answers with a
  job it did not insert in two cases, a waiting job it found and an insert it
  lost to another open transaction, and in both the job it answers with can
  start before the caller commits.

  One limit of the marker: transaction ids start again on a new database
  cluster. A job restored into one, still waiting when a transaction there is
  handed the id that job carries and queues the same node, would be joined by
  it, and that one fact would wait for the reconciler.

  ## What a render absorbs

  One job per transaction is more jobs than there are renders to do. So a
  render, once it holds the lock and before it reads a row, cancels every
  other job that is waiting for its node. Each of those had committed by the
  moment the render reads ("One moment" below), so the rows carry its fact.

  What that saves depends on the queue. A hundred facts queued while every
  slot is busy cost one render. A burst that finds slots free costs about one
  render a fact, because each job is started as it commits and a started job
  is not cancelled. Twenty facts about one node, with five slots, came to 18
  renders when they were written one after another, 15 when five were
  written at once and 14 when all twenty were. The unique key cost as much:
  19, 16 and 18.

  The cancellation is part of the render's transaction. A render that fails
  cancels nothing, and the jobs behind it run. A job that is `:executing` is
  never cancelled, so the renders a queue has already started all run, each
  after the other behind the `overlay:render` lock, and the ones with nothing
  new to say report `:unchanged`. On each instance that is at most the
  queue's limit less one.

  The jobs are selected `FOR UPDATE SKIP LOCKED`, so a render never waits for
  one. A job that a queue on this or another instance is fetching at that
  moment is left alone, and renders.

  A node whose render raises is the costly case: every transaction's job has
  its own attempts, where one waiting job used to share them. The first
  render that succeeds cancels the rest, the ones waiting to retry included.

  Oban's stager can put a cancelled job back. It moves jobs that are due from
  `scheduled` and `retryable` to `available` with an update that waits for a
  locked row and does not look at the row again once it has it
  (`Oban.Engines.Basic.stage_jobs/3`). If it meets a job a render has
  cancelled and not yet committed, it waits for that render and then makes
  the job `available`, with `cancelled_at` and `absorbed_by` still on it. The
  job runs, finds nothing to write, and ends `completed` with a cancel stamp.
  No fact is lost by it. The cost is one render, a row that reads oddly, and
  a stager that stages nothing for any queue until that render commits.

  ## One global lock, taken before the first row is read

  `perform/1` takes the `overlay:render` lock through
  `Store.locked_snapshot/1` — the lock has one home and this is not a second —
  and only then opens its one transaction and loads anything. The lock precedes
  the LOAD and not just the write, because "did this World move?" is decided
  against rows read under it: a render that loaded its facts, waited on the
  lock while another render committed, and then compared against a document
  written since would decide about a state that no longer exists. Everything
  from the first read to the last write is inside it.

  That lock is also what makes `overlay_changes.seq` commit-ordered and
  gap-free, which is the property the head's cursor rests on. See `Store`.

  ## One moment

  **A render reads one snapshot of the database, taken once it holds the
  lock.** The lock holds off other renders and not the facts: a grant, a
  service or a policy commits whenever it likes. A load is some twenty
  statements. Were each to see what had committed when it began, a fact
  between two of them would be in one part of the inputs and not in another: a
  path in a network whose gateway was not loaded, which the renderer raises
  on, or an old policy beside new tags, which it would draw. So the
  transaction is a `Sixnet.Snapshot`, and both documents say what was so at
  one moment.

  A fact that commits after that moment is in no part of the render. The job
  the fact queued is not seen either, so it is not cancelled, and it renders
  the fact. The render does not start over to take the fact in: while one
  gateway is given many networks in a row, it might never finish.

  ## What it renders nothing for

  Five states, and none of them is a failure:

    * `:revoked` — a revoked node has no place anywhere (design §3). Its
      removal is written by `Nodes.revoke/3` in the revocation transaction,
      as a durable `removed` change. The head DELETE is the fast path.
    * `:ungranted` — a node with no place in any organization has no
      address, no name and no path. One that has been enrolled and granted
      nothing has no document to write, and the grant that gives it one
      enqueues the render that writes it. One that had a World, and whose last
      grant has been ended, is written that World again with nothing of any
      organization in it, once: no address, no name, no rule, and of its
      records the public ones. That is a `world` change and not a `removed`
      one: the node is still the head's, and a grant gives it a whole World
      again. A node left with only the places it holds through a link is
      `:ungranted` too, and its World is cut down to what those places give
      it.
    * `:awaiting_gateway` — an organization the node holds a live grant in has
      no gateway listener yet, which is the ordinary state of a dev worktree
      before S4. Both documents name the gateway — the World resolves the
      platform hostname to it, the config pins its CA — so there is nothing
      honest to render until one exists.

      It is **all or nothing across the node's organizations**: a laptop live
      in two tenants renders no document at all while EITHER of them is
      without a gateway, including for the tenant that has one. A node has one
      World and one config carrying every organization it is in, so there is
      no half-document to write — and a document naming one tenant's addresses
      and silently omitting another's would be read as the truth about both.
      The gateway's approval is what ends it, and it re-renders every node in
      its organization (`Sixnet.Overlay.Services.approve/3`).

      **During a gateway swap it goes on serving the World it holds, less what
      has ended, and that is the decision.** Removing an organization's gateway
      before its replacement is approved puts every node in that tenant back
      into this state, and this state writes no whole document: each node goes
      on serving the one it holds, which names a gateway that has gone, cut
      down as below. The gateway's own way to the organization's services is
      part of what has ended: it is drawn for an approved gateway and for
      nobody else (`Sixnet.Overlay.Render`, "A default path to a service is the
      gateway's"), so it goes at the node that was the gateway and at each
      service's host, and the lease directory of that node's config keeps the
      service until the node is rendered whole. The alternative was
      to render the absence: a World with no path to the mothership and no
      platform hostname, which takes every node in the tenant off the network
      for the length of the swap and takes with it the connection the operator
      is doing the swap over. Between a document that is stale and a document
      that is empty, the stale one is the one a node can still be reached on,
      and it is the one an operator can still fix. There is nothing honest to
      put in, so nothing is put in.

      What that costs is silence, and the silence is what the later slices owe:
      S4's gateway backfill must not treat "every node already has a World" as
      "every node is current", and S9's `net_health` has to surface a tenant
      sitting in `:awaiting_gateway` as a fault rather than as quiet. The mark
      is where they read it — `overlay_render_marks.outcome` says
      `awaiting_gateway` for exactly these nodes, on every pass, for as long as
      it lasts.

      **What has ended is taken away.** A node that waits holds the World it
      was last given, and that World must not carry what has ended since. So a
      render of a waiting node works out the World it
      would be given now, as far as that can be done without the gateway, and
      writes the held World again cut down to it
      (`Sixnet.Overlay.Render.within/3`): an address and its name where the
      node has no live place for it any more, a port of a rule where the path
      it was for has ended, the whole rule when it is left with none, and a
      record of what is gone. It does not matter how the path ended: a reach
      grant revoked or run out, a listener removed, a policy edited, a tag
      taken off, a link revoked, a claim lapsed or released, an organization
      closed, a grant ended. Each of those queues a render of both ends of
      the path in its own transaction, as it does for nodes rendered whole,
      and that render takes the path out at whichever end waits. A stored
      World may be narrower than a whole render would write now and is never
      wider: nothing is added to it, and it is written only when the cut
      changes it. The outcome is still `awaiting_gateway`. The config is not
      written: it names a gateway, and it is rendered whole when there is
      one.

      One part cannot be worked out without the gateway: the platform's name
      in the organization that waits, and the rule to that gateway's
      listener. There is no approved listener, so a render now has neither,
      and to cut them would be to write the empty document the swap above
      decided against. They stay as they are held, the rule on the
      listener's port and no other, for as long as the address they name is
      some node's live place, and go when it is not. The listener is the
      organization's gateway listener in any status, the one not yet
      approved and the one removed for another (`listeners/1`,
      `Sixnet.Overlay.Render.within/3`). So a path to that port which ends
      while the organization waits, the platform's own among them, is in
      the World until the gateway is back, at the node and at the gateway.

      **A peer is taken away the same way.** The head tells a node of a peer
      by the rules of its World, so the rule is what has to go, at the node
      that waits as much as at the one that does not. A path is closed at
      both its ends, or a node that waits would go on admitting whatever came
      from an address its tenant had been told was out.

      Leaving the rule would be safe only if three things held of the head,
      and the third does not. They are as its source reads
      (`6net-dev/headscale`, branch `registry-v2`), not as anything here has
      run it:

        1. A node is told of a peer only while the peer's own World holds an
           address that this node's rules name (`rewriteWorldPeers`). Holds.
        2. A node may send only from the addresses of its own World, each as
           a `/128` (`applyWorldAddresses`). Holds.
        3. A node is told again when a peer's World changes. Does not hold. A
           change names one node, and the head drops that node's cached World
           and sends an update to that node alone. A peer whose own World did
           not change is not woken by it.

      So a lapse that rewrote only the device's World would leave a waiting
      peer with the device as a peer, by the map it was last sent, until
      something else moved the peer's own World. Writing the peer's World
      without the rule is what tells it: `Store.put_world/4` appends a change
      that names the peer, in the same transaction, and the head sends the
      peer its update for that.

      What that costs is the way back. Nothing can be put into a World that
      cannot be rendered, so a peer that returns, by a renewed claim or a
      reopened organization, is not given its rule again in the World of a
      node that still waits. That node lacks the rule until the gateway it
      waits for is there and it is rendered whole, however much sooner the
      peer came back.

      The gateway it waits for need not be of the organization the peer is
      in. A node two tenants have waits while either's organization has no
      gateway, so one tenant's missing gateway holds back the other tenant's
      path: the first tenant's peer lapses and is renewed, and the node has
      no rule for it until the second tenant's gateway is back. The path
      check answers that the path is allowed all the while
      (`Sixnet.Api.Inspection.check/3` goes by what is allowed, and not by
      the World the node was last given), and the peer's own World has the
      rule. It is an availability coupling between tenants, and it is not
      removed here.
    * `:closed` — every live grant the node holds is in a closed
      organization, or in one whose tenant's claim on the node has lapsed.
      This one may write: an empty World over the one the node held, once.
      See "A closed organization" and "A lapsed claim" below.
    * `:unchanged` — the facts moved but the documents did not. No revision is
      written and no change seq is spent, so a head walking the cursor is not
      woken for a document identical to the one it holds.

  All six leave a watermark. `Store.mark_rendered/4` writes
  `overlay_render_marks` on every outcome, which is what lets
  `Sixnet.Overlay.ReconcileWorker` tell a node nobody has rendered from one
  whose render came to nothing — see `Sixnet.Overlay.RenderMark`.

  ## A closed organization

  Its rows stay `active` in the database, so a reopen needs nothing restored,
  but the network stops carrying them. Every query this load reads grants,
  services and paths from — `live_places/1`, `services/4`, `grants/3` and
  `Sixnet.Overlay.ReachGrants.active_for_node/2` — joins the organization
  and leaves a closed one out, so its addresses, names, filters, gateway and
  egress drop out of every document together, and the renderer is never
  handed a path whose far end was left behind.

  A node whose every live grant is in a closed organization renders
  `:closed`, and is given an **empty World**: no address, no name, no path,
  no platform record. Writing nothing would leave the head serving the World
  from before the close, and two of that organization's machines would keep
  their paths to each other and to its gateway. It is a `world` change like
  any other, so the head refetches it; it is not a `removed` one, which would
  deregister the node on the head for good. Overlay ingress refuses the node's
  polls meanwhile (`organization_closed`), and its config document is left as
  it was. Clearing `closed_at` and rendering again writes the full World back
  over the empty one, so the head is told by the same change stream.

  ## A lapsed claim

  A tenant's claim on a person's device may have an expiry
  (`Sixnet.Overlay.ClaimExpiry`), and past it the device is out of that
  tenant's networks in the way a closed organization's nodes are out of
  theirs, with nothing ended. `live_places/2` leaves the device's places in
  that tenant out, so the next of its places is its home, and `grants/5` reads
  those places as inactive, which is what every edge, name, service and lease
  is already left out for: in the device's own documents and in those of every
  node that had a path to it or from it, whether a reach grant drew the path
  or a network's policy did. A device with no other place renders `:closed`
  and is given the empty World above. Its places in another tenant's networks
  are untouched.

  The device's config says what it holds: each of its `grants` in a network
  whose claim has an expiry carries `expires_at`, and `lapsed` lists the
  places a lapse has taken out. Neither key is written for a device no
  claim on has an expiry.

  ## The home organization

  A node holds one config document however many organizations it is in, and
  master §2.5 has room for one `gateway` and one `egress` in it. Those come
  from the node's **home**: the first of its live grants in organization prefix
  order, which is the same order the document lists its `grants` in, so the
  gateway a node is told to trust is the one belonging to the organization at
  the top of its own list. Enrolment uses the same order, through
  `Sixnet.Overlay.UserGrants.organizations_for/1`, so a person's machine
  joins through the gateway its config then pins. Its World is unaffected — that carries every
  organization's addresses, names, DNS answers and filters.
  """

  # No `unique:`. See "A transaction's own job, and no other".
  use Oban.Worker, queue: :overlay, max_attempts: 5

  import Ecto.Query

  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.Capver
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.ComputerNodes
  alias Sixnet.Overlay.DerpMap
  alias Sixnet.Overlay.DerpRegions
  alias Sixnet.Overlay.EgressSelection
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeUpdate
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Repo
  alias Sixnet.Snapshot
  alias Sixnet.Tenants

  @telemetry [:sixnet, :overlay, :render]

  # The node a job renders, as a query compares it.
  defmacrop node_id(job) do
    quote do: fragment("?->>'node_id'", unquote(job).args)
  end

  @doc """
  Renders the node named in `args`, and reports what it wrote.

  Always `:ok` on a render that completed, whether or not it wrote anything —
  a node with nothing to render is not a job that failed. What actually
  happened is the `#{inspect(@telemetry)}` telemetry event: `world_revisions`
  and `config_revisions` count the rows written (0 or 1 each) and `outcome`
  names one of the six states the moduledoc lists — `:rendered`,
  `:unchanged`, `:revoked`, `:ungranted`, `:awaiting_gateway` or `:closed`.

  A seventh, `:error`, names the one failure this can report: a write that came
  back `{:error, reason}` and rolled the transaction back, which is also what
  the job returns so Oban retries it. A **raise** emits nothing here at all —
  the process is gone before the event line — and needs nothing: Oban's own
  `[:oban, :job, :exception]` carries the job, the args and the stacktrace,
  which is more than this event could say.
  """
  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id, args: %{"node_id" => node_id}}) do
    started = System.monotonic_time(:millisecond)

    # The lock and the clock, then the jobs waiting behind this one, whose
    # statement fixes the moment all of this reads, and only then the render.
    # The hints that `Store`'s writes leave are sent once it has committed.
    result =
      Store.locked_snapshot(fn rendered_at ->
        absorb(node_id, job_id)
        render(node_id, rendered_at)
      end)

    {written, outcome} = report(result)

    :telemetry.execute(
      @telemetry,
      Map.put(written, :duration_ms, System.monotonic_time(:millisecond) - started),
      %{node_id: node_id, outcome: outcome}
    )

    case result do
      {:ok, _written} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Queues one render per node, inside the caller's transaction.

  Call it in the SAME transaction as the `Sixnet.Ledger` append that caused
  the change — the append funnels in `Sixnet.Overlay.Nodes`,
  `Sixnet.Overlay.Grants`, `Sixnet.Overlay.Services`,
  `Sixnet.Overlay.ReachGrants` and `Sixnet.Overlay.EgressSelection` all
  do — and never after the commit. A render owed by a fact that committed must
  not be lost because the process that owed it died, and a job inserted here is
  a transactional outbox: it rolls back with the fact or it commits with it.

  `node_ids` is every node whose documents the fact could have moved, and the
  caller is what knows that. A path has two ends; a service has a host and a
  grantee for every path pointing at it; an organization's egress reaches every
  node in it.

  ## Which job it answers with

  One per node, in the order given. Inside a transaction that is a job this
  transaction queued: the one an earlier call inserted, with `conflict?` set,
  or a new one. A job some other transaction left waiting is not joined,
  because a queue can start it before this transaction commits. Outside a
  transaction any waiting job is joined, and a new one inserted for a node
  that has none or whose waiting job a running render holds. The moduledoc
  says why each is safe.

  "Inside a transaction" is what the repository says of the connection the
  insert will use, `in_transaction?/0` of the Oban instance's repo. A caller
  that has only checked a connection out is outside one. Inside a savepoint
  the marker is still the outermost transaction's id.

  ## The cost

  The transaction's id, inside one; the waiting jobs it may join, in one
  statement whatever the number of nodes; and one `Oban.insert_all/2` for
  each thousand of the rest.

  ## Which goes first

  `priority:` is Oban's, 0 to 9, and 0, which is what a call that names none
  asks for, is taken first: a queue takes every waiting job of a smaller
  number before any of a larger one, whichever organization each is for. A
  render a fact owes the nodes it is about is 0. One that may wait asks for
  `behind/0`: the other ends of a port a service shuts or opens
  (`Sixnet.Overlay.FarEndsWorker`), of which there is a whole network for each
  event, so that a burst of them delays no other render; and the nodes the
  reconciler's pass names only within its slack
  (`Sixnet.Overlay.ReconcileWorker`), which after such an event are the same
  whole network, once a minute for as long as the slack is.

  Inside a transaction a node joined to a waiting job is left with the
  smaller number of the two, the job's and the one asked for here: a render
  that may wait never holds back one that may not, whichever of them the
  transaction queued first.

  Outside a transaction a joined job is left as it is. Such a call is a
  sweep and not a fact: the reconciler's pass
  (`Sixnet.Overlay.ReconcileWorker`) names a node within its slack most
  often because the node's render is waiting, and if joining brought that
  job forward a pass would move a batch of far ends in front of every other
  render once a minute. A node the sweep finds with no job waiting, which is
  a render that was lost, is queued with the number asked for.
  """
  @spec enqueue([Ecto.UUID.t()]) :: {:ok, [Oban.Job.t()]}
  @spec enqueue([Ecto.UUID.t()], Oban.name()) :: {:ok, [Oban.Job.t()]}
  @spec enqueue([Ecto.UUID.t()], Oban.name(), priority: 0..9) :: {:ok, [Oban.Job.t()]}
  def enqueue(node_ids, oban \\ Oban, opts \\ []) when is_list(node_ids) and is_list(opts) do
    case Enum.uniq(node_ids) do
      [] ->
        {:ok, []}

      node_ids ->
        repo = Oban.config(oban).repo
        priority = Keyword.get(opts, :priority, 0)
        queued_in = transaction_id(repo)

        joined =
          repo |> joinable(node_ids, queued_in) |> brought_forward(repo, queued_in, priority)

        inserted =
          node_ids
          |> Enum.reject(&is_map_key(joined, &1))
          |> Enum.map(&new(%{node_id: &1}, meta: marker(queued_in), priority: priority))
          |> insert_all(oban)

        {:ok, Enum.map(node_ids, &(joined[&1] || Map.fetch!(inserted, &1)))}
    end
  end

  @doc """
  The options of a render that may wait behind every render a fact queues for
  the nodes it is about. See "Which goes first" in `enqueue/3`.
  """
  @spec behind() :: [priority: 1]
  def behind, do: [priority: 1]

  # The joined jobs, each with the smaller of its priority and the one asked
  # for, inside a transaction; as they are, outside one. A transaction's own
  # jobs are held by nobody, so the update waits for nothing.
  defp brought_forward(joined, _repo, nil, _priority), do: joined

  defp brought_forward(joined, repo, _queued_in, priority) do
    case for {_node_id, job} <- joined, job.priority > priority, do: job.id do
      [] ->
        joined

      ids ->
        repo.update_all(from(job in Oban.Job, where: job.id in ^ids), set: [priority: priority])

        Map.new(joined, fn {node_id, job} ->
          {node_id, %{job | priority: min(job.priority, priority)}}
        end)
    end
  end

  # The database's id for the transaction the insert will be part of, and
  # `nil` outside one. The top-level transaction's, also inside a savepoint.
  defp transaction_id(repo) do
    if repo.in_transaction?() do
      %Postgrex.Result{rows: [[id]]} = repo.query!("SELECT pg_current_xact_id()::text", [])
      id
    end
  end

  defp marker(nil), do: %{}
  defp marker(queued_in), do: %{queued_in: queued_in}

  # The waiting job each node may be joined to, by node id: one this
  # transaction queued, or outside a transaction any that nothing holds. The
  # oldest, which is the first a queue takes.
  #
  # Outside a transaction a job a render holds is one that render has
  # cancelled and not yet committed. It reads as waiting and will never run,
  # so it is passed over and a job is inserted in its place. One that nothing
  # holds is written, with nothing changed: a render whose moment is from
  # before that may not cancel it, since the database refuses it a row that
  # changed, and starts over at a moment that has the caller's facts. A
  # transaction's own jobs are held by nobody: no other transaction can see
  # them.
  defp joinable(repo, node_ids, queued_in) do
    waiting = where(waiting(), [job], node_id(job) in ^node_ids)

    jobs =
      if queued_in do
        waiting
        |> where([job], fragment("?->>'queued_in'", job.meta) == ^queued_in)
        |> order_by(desc: :id)
        |> repo.all()
      else
        repo |> touched(waiting) |> Enum.sort_by(& &1.id, :desc)
      end

    for job <- jobs, into: %{} do
      {job.args["node_id"], %{job | conflict?: true}}
    end
  end

  # These jobs, less any that is held, each written again as it is.
  #
  # Which of them are free is an array and not a join, so that it is read
  # once whatever plan the statement gets. A plan may run a joined subquery
  # again for every job in the table, and one a connection made while the table
  # was nearly empty can do so: with thousands of renders waiting that is past
  # the 15 s a statement has.
  defp touched(repo, waiting) do
    free = waiting |> select([job], job.id) |> lock("FOR UPDATE SKIP LOCKED")

    {_count, jobs} =
      from(job in Oban.Job,
        where: fragment("? = ANY(ARRAY(?))", job.id, subquery(free)),
        update: [set: [priority: job.priority]],
        select: job
      )
      |> repo.update_all([])

    jobs
  end

  # Postgres takes 65,535 parameters in one statement and an insert sends
  # nine for each job, so one statement holds 7,281 jobs and no more. A
  # network or a fleet can be larger than that, and goes in by the thousand.
  @insert_batch 1_000

  defp insert_all(changesets, oban) do
    for batch <- Enum.chunk_every(changesets, @insert_batch),
        job <- Oban.insert_all(oban, batch),
        into: %{} do
      {job.args["node_id"], job}
    end
  end

  # Every render that is waiting to start. The states are spelled out rather
  # than taken from `Oban.Job.unique_states(:incomplete)` — which includes
  # `:executing`, and a render already executing has loaded its rows. The
  # omission is the point, and a state added by a later Oban release must be
  # considered rather than inherited.
  #
  # COUPLING: the worker and the states are literals here and not bound, and
  # they are the predicate of `oban_jobs_overlay_render_waiting_index`
  # (migration 20261229000100), a partial index on `args->>'node_id'`. A
  # partial index is read only when the query provably implies its predicate,
  # so a change to either side that the other does not follow turns every
  # lookup below into a read of every waiting job in the installation.
  defp waiting do
    from(job in Oban.Job,
      where: job.worker == "Sixnet.Overlay.RenderWorker",
      where: job.state in ["available", "scheduled", "retryable"]
    )
  end

  # Cancels every render of this node that is waiting, which the one that
  # calls this is not: it is executing. `perform/1` calls it in the render's
  # snapshot: a job seen here had committed by the moment the rows are read at,
  # so they carry its fact, and a job that commits later is not seen and keeps
  # its own render. It is the snapshot's first statement, because a job that a
  # queue took or a sweep joined since the moment has the render start over
  # (`Sixnet.Snapshot`), and here that costs no load. See "What a render
  # absorbs" in the moduledoc.
  #
  # `SKIP LOCKED`, so this waits for nobody: a job a queue is fetching, or the
  # stager is moving, is left to run. Two statements and not one `UPDATE` over
  # a subquery, because the rows locked by the first cannot change before the
  # second, and an `UPDATE` that had to wait would recheck only its own row.
  #
  # The update is written here and not `Oban.cancel_all_jobs/2`, which has no
  # way to skip a locked row or to stamp `meta`. It sets what
  # `Oban.Engines.Basic.cancel_all_jobs/2` sets, `state` and `cancelled_at`,
  # as checked against Oban 2.24.2. It emits none of Oban's telemetry, and a
  # waiting job has no running process to stop.
  defp absorb(node_id, job_id) do
    waiting =
      waiting()
      |> where([job], node_id(job) == ^node_id)
      |> select([job], job.id)
      |> lock("FOR UPDATE SKIP LOCKED")

    case Repo.all(waiting) do
      [] ->
        :ok

      ids ->
        absorbed_by = %{"absorbed_by" => job_id}

        Repo.update_all(
          from(job in Oban.Job,
            where: job.id in ^ids,
            update: [set: [meta: fragment("? || ?", job.meta, ^absorbed_by)]]
          ),
          set: [state: "cancelled", cancelled_at: DateTime.utc_now()]
        )

        :ok
    end
  end

  @doc """
  Queues a render of every node holding a live grant in the organization, in
  the caller's transaction. For a change to what the network carries that no
  overlay ledger records, so `Sixnet.Overlay.ReconcileWorker` would never
  find it stale: the close of an organization, whose grants, services and
  paths drop out of every document (see "A closed organization" above), and
  its reopen, which brings them back.

  `opts` are `enqueue/3`'s.
  """
  @spec enqueue_organization(Ecto.UUID.t()) :: {:ok, [Oban.Job.t()]}
  @spec enqueue_organization(Ecto.UUID.t(), priority: 0..9) :: {:ok, [Oban.Job.t()]}
  def enqueue_organization(organization_id, opts \\ []) when is_binary(organization_id) do
    from(grant in NodeGrant,
      where: grant.organization_id == ^organization_id and grant.status == :active,
      distinct: true,
      select: grant.node_id
    )
    |> Repo.all()
    |> enqueue(Oban, opts)
  end

  @doc """
  The documents this node would be given now, and nothing written.

  For comparing with documents rendered somewhere else
  (`Sixnet.Import.Gentility.Verify`). `{:closed, world}` is the empty World of
  a node whose every place is in a closed organization, and `{:skip, reason}`
  a node that has no document, for the reason the moduledoc gives. The
  `revision` in each is 1 and means nothing.

  Call it in a transaction. It mints the CA's root where there is none, as any
  render does, so a caller that must not write makes the transaction read-only.
  Its reads are of one moment only if the caller's transaction reads one, or if
  nothing else is writing.
  """
  @spec preview(Ecto.UUID.t()) ::
          {:ok, %{world: map(), config: map()}} | {:closed, map()} | {:skip, atom()}
  def preview(node_id) do
    now = Store.clock(Repo)
    node = Repo.get!(Node, node_id)

    case inputs(node, now) do
      {:ok, inputs} ->
        {:ok, %{world: world(node, inputs, nil), config: config(node, inputs)}}

      {:skip, reason} ->
        {:skip, reason}

      # It would be given no new document. What it has lost is taken out of
      # the one it holds, which is not a document to compare.
      {:narrow, reason, _held} ->
        {:skip, reason}

      {:withdraw, :closed} ->
        {:closed, empty_world(node, now, nil)}

      {:withdraw, reason} ->
        {:skip, reason}
    end
  end

  @doc """
  The `gateway` and `egress` a node's config would name if `tenant_id` were
  the only tenant that had it: those of its home among that tenant's networks
  (see "The home organization"), as they are now. Both are nil where the node
  would be given no config, for any of the reasons in "What it renders nothing
  for".

  For `Sixnet.Overlay.TenantView`, which shows a tenant these in place of the
  stored ones: the stored document names the home's, and which tenant is home
  moves with another tenant's claim.

  It is a read and writes nothing. A render mints the CA's root where there is
  none; this names the root there is, and `ca_pem` is nil where there is none
  yet. Nor does it load what the rest of the document is rendered from: only
  the tenant's places on the node, their gateways, and the rows
  `Sixnet.Overlay.Render.home_for/6` reads.
  """
  @spec home_alone(Ecto.UUID.t(), Ecto.UUID.t()) :: %{String.t() => map() | nil}
  def home_alone(node_id, tenant_id) do
    {:ok, home} =
      Snapshot.transact(fn ->
        {:ok, home(Repo.get!(Node, node_id), Store.clock(Repo), tenant_id)}
      end)

    home
  end

  @no_home %{"gateway" => nil, "egress" => nil}

  # `inputs/3` for those two keys. The same places, home and gateways, since a
  # node with a place whose network has no gateway is given no config, and
  # then the home's selected relay, that relay's host's place and the gateway's.
  defp home(%Node{status: :revoked}, _now, _tenant_id), do: @no_home

  defp home(%Node{} = node, now, tenant_id) do
    with {:ok, places, _lapsed} <- live_places(node.id, now, tenant_id),
         [home | _rest] = direct_places <- Enum.filter(places, &is_nil(&1.link_id)),
         gateways = gateways(direct_places),
         false <- Enum.any?(gateways, fn {_org_id, service} -> is_nil(service) end) do
      gateway = Map.fetch!(gateways, home.organization_id)
      org_egress = EgressSelection.get(home.organization_id)
      relay = selected(org_egress)
      grants = places_of([gateway | relay], now)
      # The node's paths say whether it may use the relay. None is selected
      # where there is no relay to ask it of.
      paths = if relay == [], do: [], else: ReachGrants.active_for_node(node.id, now)

      Render.home_for(node, grants, [gateway | relay], paths, org_egress, %{
        now: now,
        gateway: %{
          address: Render.address(place!(grants, gateway.node_id, home.organization_id)),
          port: gateway.port,
          ca_pem: CA.read_trust_pem()
        }
      })
    else
      _no_document -> @no_home
    end
  end

  # The service an organization has selected as its relay, as `services/5`
  # loads it: whatever its status, and not one of a closed organization.
  defp selected(%{selected_service_id: nil}), do: []

  defp selected(%{selected_service_id: service_id}) do
    NodeService
    |> where([service], service.id == ^service_id)
    |> join(:inner, [service], org in assoc(service, :organization), on: is_nil(org.closed_at))
    |> preload(:organization)
    |> Repo.all()
  end

  # The place each of these services is hosted at, as `grants/5` loads it.
  defp places_of(services, now) do
    node_ids = services |> Enum.map(& &1.node_id) |> Enum.uniq()
    org_ids = services |> Enum.map(& &1.organization_id) |> Enum.uniq()

    NodeGrant
    |> where([grant], grant.node_id in ^node_ids and grant.organization_id in ^org_ids)
    |> join(:inner, [grant], org in assoc(grant, :organization), on: is_nil(org.closed_at))
    |> preload(:organization)
    |> Repo.all()
    |> ClaimExpiry.view(now)
  end

  # The clock is from between the lock and the snapshot
  # (`Store.locked_snapshot/1`), because that is an instant a watermark can
  # honestly claim: everything that had committed by then is visible to every
  # query below. It is the database's, and the same one the render's own
  # liveness gate is judged against, so a path that expires mid-render expires
  # by one clock rather than two.
  defp render(node_id, rendered_at) do
    with {:ok, written} <- documents(Repo.get!(Node, node_id), rendered_at),
         {:ok, _mark} <- Store.mark_rendered(Repo, node_id, rendered_at, outcome(written)) do
      {:ok, written}
    end
  end

  defp documents(%Node{} = node, now) do
    case inputs(node, now) do
      {:ok, inputs} -> write(node, inputs)
      {:withdraw, reason} -> withdraw(node, reason, now)
      {:narrow, reason, inputs} -> narrow(node, inputs, reason)
      {:skip, reason} -> {:ok, reason}
    end
  end

  # ── The load ──────────────────────────────────────────────────────────────
  #
  # One set of inputs for both documents, which is what stops the two
  # renderers being handed facts that disagree. It has to be COMPLETE: the
  # renderer raises on a row it needs and was not given, by design, so
  # everything an edge, a lease or an egress selection points at is loaded
  # here — the far end of every path, the node hosting it, every gateway, and
  # the relay the organization selected whether or not this node may reach it.

  defp inputs(node, now, tenant \\ :every)

  defp inputs(%Node{status: :revoked}, _now, _tenant), do: {:skip, :revoked}

  defp inputs(%Node{} = node, now, tenant) do
    with {:ok, places, lapsed} <- live_places(node.id, now, tenant) do
      direct_places = Enum.filter(places, &is_nil(&1.link_id))
      gateways = gateways(direct_places)
      awaited = for {org_id, nil} <- gateways, do: org_id
      loaded = load(node, now, places, lapsed, Map.drop(gateways, awaited))

      cond do
        direct_places == [] -> {:narrow, :ungranted, loaded}
        awaited != [] -> {:narrow, :awaiting_gateway, Map.put(loaded, :awaited, awaited)}
        true -> {:ok, Map.put(loaded, :gateway, gateway(loaded, hd(direct_places), gateways))}
      end
    end
  end

  # Everything but the config's own gateway. It is loaded for a node that
  # cannot be rendered too, with the gateways there are: what the World it
  # holds is cut down to is what this load would write
  # (`Sixnet.Overlay.Render.within/3`), and a gateway is needed for none of
  # that but the platform's record in its own organization.
  defp load(%Node{} = node, now, places, lapsed, gateways) do
    home = Enum.find(places, &is_nil(&1.link_id))
    org_ids = Enum.map(places, & &1.organization_id)
    policies = Policies.parsed_by_org(org_ids)
    policy_org_ids = Map.keys(policies)
    reach_grants = ReachGrants.active_for_node(node.id, now)
    # A node with only a guest's places has no home, and no relay to load.
    org_egress = home && EgressSelection.get(home.organization_id)
    services = services(node.id, reach_grants, org_egress, gateways, policy_org_ids)
    grants = grants(node.id, reach_grants, services, policy_org_ids, now)
    claims = Map.new(policy_org_ids, &{&1, Policies.claims_with_handles(&1)})
    platform_machines = Policies.platform_machines(policy_org_ids)

    link_ctxs = Map.new(policy_org_ids, &{&1, OrgLinks.consumer_link_context(&1)})
    links_by_org = Map.new(link_ctxs, fn {oid, ctx} -> {oid, ctx.links_by_id} end)
    link_ceilings_by_org = Map.new(link_ctxs, fn {oid, ctx} -> {oid, ctx.link_ceilings} end)

    gateway_addresses =
      Map.new(gateways, fn {org_id, service} ->
        {org_id, Render.address(place!(grants, service.node_id, org_id))}
      end)

    %{
      now: now,
      places: places,
      grants: grants,
      lapsed: lapsed,
      services: services,
      nodes: hosts(services),
      reach_grants: reach_grants,
      org_egress: org_egress,
      policies: policies,
      claims: claims,
      platform_machines: platform_machines,
      links_by_org: links_by_org,
      link_ceilings_by_org: link_ceilings_by_org,
      gateway_addresses: gateway_addresses
    }
  end

  defp gateway(loaded, home, gateways) do
    %{
      address: Map.fetch!(loaded.gateway_addresses, home.organization_id),
      port: Map.fetch!(gateways, home.organization_id).port,
      # The CA's rows rather than a configured PEM: S4 mints the root the
      # gateway's leaf chains to, and `trust_pem/0` mints it on first ask,
      # so the first document ever written already carries the bytes a
      # node will pin. A `gateway_ca_pem` setting alongside it would be a
      # second answer to what a node should trust. It is two certificates
      # while one root is replacing another (`Sixnet.Overlay.CA`).
      ca_pem: CA.trust_pem()
    }
  end

  # This node's live grants, home first. Home is whose gateway and egress the
  # config names. It is in the tenant that has had the node longest, and there
  # the organization with the lowest prefix: a second tenant that attaches the
  # device must not take over where it sends its traffic by having the older
  # network. A closed organization is no place: see "A closed organization" in
  # the moduledoc. Nor is a place in a tenant whose claim on the node has
  # lapsed ("A lapsed claim"): those come back second, for the config to name.
  # Given a tenant, only its places are read (`home_alone/2`).
  #
  # A node whose every live grant is in a closed organization, or lapsed, is
  # not `:ungranted`: it HAD a place, and its World still says so. It answers
  # `:closed`, and `withdraw/2` renders the absence.
  defp live_places(node_id, now, tenant) do
    {open, closed} =
      NodeGrant
      |> where([grant], grant.node_id == ^node_id and grant.status == :active)
      |> preload(:organization)
      |> Repo.all()
      |> Enum.filter(&(tenant == :every or &1.organization.tenant_id == tenant))
      |> Enum.split_with(&is_nil(&1.organization.closed_at))

    {places, lapsed} =
      open |> ClaimExpiry.view(now) |> Enum.split_with(&(&1.status == :active))

    case {places, lapsed ++ closed} do
      {[], []} -> {:withdraw, :ungranted}
      {[], [_ | _]} -> {:withdraw, :closed}
      {places, _out} -> {:ok, home_first(places, node_id, tenant), lapsed}
    end
  end

  # One tenant's places are in one tenant, so there is no order of tenants to
  # read for them.
  defp home_first(places, node_id, tenant) do
    tenants =
      if tenant == :every,
        do: node_id |> NodeClaims.live() |> Enum.map(& &1.tenant_id),
        else: [tenant]

    # The platform's gateway has places in tenants that have no claim on it.
    # They come after its own, in prefix order as ever.
    Enum.sort_by(places, fn place ->
      guest_rank = if is_nil(place.link_id), do: 0, else: 1
      rank = Enum.find_index(tenants, &(&1 == place.organization.tenant_id)) || length(tenants)
      {guest_rank, rank, org_index(place)}
    end)
  end

  # The gateway of each organization the node is live in, and nil for one
  # that has none: then there is nothing to render, and the World the node
  # holds is cut down to what it may still have.
  defp gateways(direct_places),
    do: Map.new(direct_places, &{&1.organization_id, Grants.gateway_service(&1.organization_id)})

  # Everything both documents read a port, a kind or a status off: this node's
  # own listeners, the far end of every path it is an end of, every gateway,
  # and the relay its home organization selected.
  defp services(node_id, reach_grants, org_egress, gateways, policy_org_ids) do
    named =
      Enum.map(reach_grants, & &1.service_id) ++
        Enum.map(gateways, fn {_org_id, service} -> service.id end) ++
        List.wrap(org_egress && org_egress.selected_service_id)

    # What a policy is compiled against is the same at both ends of a rule, or
    # one end is told of a port the other keeps shut.
    for_a_policy =
      dynamic(
        [service],
        service.organization_id in ^policy_org_ids and ^NodeService.read_by_policy()
      )

    NodeService
    |> where(
      [service],
      service.node_id == ^node_id or service.id in ^Enum.uniq(named)
    )
    |> or_where(^for_a_policy)
    |> join(:inner, [service], org in assoc(service, :organization), on: is_nil(org.closed_at))
    |> preload(:organization)
    |> Repo.all()
  end

  # The node behind every service loaded above. The config's `leasable`
  # directory refuses a service whose host is no longer on the network, and the
  # renderer can only decide that about a row it was handed — a service whose
  # node is missing raises rather than quietly failing open. Every status, not
  # only the active ones, for the same reason `grants/3` loads every grant.
  defp hosts(services) do
    node_ids = Enum.uniq(Enum.map(services, & &1.node_id))

    Repo.all(from(node in Node, where: node.id in ^node_ids))
  end

  # Every grant held by every node either document names — this one, the
  # grantee of every path, the host of every service above, and every active
  # grant in any organization that holds a JSON access policy. A place whose
  # claim has lapsed is read as inactive, which is what the renderer and the
  # policy compiler leave an end of a path out for.
  defp grants(node_id, reach_grants, services, policy_org_ids, now) do
    node_ids =
      [node_id | Enum.map(reach_grants, & &1.grantee_node_id) ++ Enum.map(services, & &1.node_id)]

    NodeGrant
    |> where(
      [grant],
      grant.node_id in ^Enum.uniq(node_ids) or
        (grant.organization_id in ^policy_org_ids and grant.status == :active)
    )
    |> join(:inner, [grant], org in assoc(grant, :organization), on: is_nil(org.closed_at))
    |> preload(:organization)
    |> Repo.all()
    |> ClaimExpiry.view(now)
  end

  # ── The withdrawal ────────────────────────────────────────────────────────
  #
  # A node placed only in closed organizations, or in ones whose claim on it
  # has lapsed: the World it holds names
  # peers, addresses and paths the network no longer carries, so it is
  # replaced by one carrying nothing of any organization — the empty inputs a
  # render with no place is handed. It goes through `put_world/4` like any
  # other World, so it is a `world` change on the head's cursor and the head
  # refetches it. It is not a `removed` change (`Store.remove_node/2`): that
  # deregisters the node on the head for good, and a reopen must give the
  # same node its World back, which the next render does by writing the full
  # one over this.
  #
  # A node that never had a World is given none: there is nothing to
  # withdraw, and the reopen's render writes its first.
  #
  # The config document is left as it is. It names the home gateway and its
  # CA, which `config_for/6` cannot render without a place, and the node's
  # polls for it are refused while closed (`Sixnet.Overlay.Ingress`).
  defp withdraw(%Node{} = node, reason, now) do
    case Store.latest_world(node.id) do
      nil ->
        {:ok, reason}

      latest ->
        {version, world} = withdrawn(node, reason, now, latest)

        if moved?(world, latest) do
          with {:ok, {_revision, _change}} <- Store.put_world(Repo, node.id, version, world),
               do: {:ok, {reason, true}}
        else
          {:ok, reason}
        end
    end
  end

  defp withdrawn(%Node{} = node, :closed, now, latest),
    do: {Render.renderer_version(), empty_world(node, now, latest)}

  # A node with no place and none lapsed or closed: its last grant was ended.
  # It may be given a place again, or be revoked, and until then the World it
  # holds is cut down to what one with no place carries: no address, no name,
  # no rule, and of its records the public ones. That is a cut and not a new
  # World, so the rest stays as it was held, the relay map among it: a node
  # nothing renders is still one that has not been given the newest map
  # (`Sixnet.Overlay.DerpConvergence`).
  defp withdrawn(%Node{} = node, :ungranted, now, latest) do
    world =
      latest.rendered
      |> Render.within(empty_world(node, now, latest))
      |> Map.put("revision", next_revision(latest))

    {world["renderer_version"], world}
  end

  # ── What cannot be rendered, less what was lost ───────────────────────────
  #
  # `places` are the node's live ones. The World it holds is written again
  # without any address of its own that is not among them, and without any
  # address of a peer that is no live place any more, and is otherwise left as
  # it is: see `:awaiting_gateway` in the moduledoc. A node whose World names
  # nothing that is gone writes nothing, as before.
  defp narrow(%Node{} = node, inputs, reason) do
    with %{rendered: %{"addresses" => _held} = held} = latest <- Store.latest_world(node.id),
         world = cut(node, held, inputs, latest),
         true <- world != held do
      world = Map.put(world, "revision", next_revision(latest))

      with {:ok, {_revision, _change}} <-
             Store.put_world(Repo, node.id, world["renderer_version"], world),
           do: {:ok, {reason, true}}
    else
      _nothing_lost -> {:ok, reason}
    end
  end

  # The World the node holds, less what a render of it now would not write,
  # and less every rule to an address that is no node's live place.
  defp cut(%Node{} = node, held, inputs, latest) do
    spared = listeners(Map.get(inputs, :awaited, []))
    world = Render.within(held, world(node, inputs, latest), spared)
    kept = world["addresses"]

    Render.without(world, ended(world, kept, inputs.now), kept)
  end

  # Where the gateway of each of these organizations listens, or listened:
  # the address of every node that has a gateway listener there, in any
  # status, with the listener's ports. None of them is approved, or the
  # organization would not be waited for: one is declared and not yet
  # approved, or was removed for the next. Whether the address is still a
  # live place is `ended/3`'s to say, as for any other.
  defp listeners([]), do: %{}

  defp listeners(awaited) do
    from(service in NodeService,
      join: grant in NodeGrant,
      on: grant.node_id == service.node_id and grant.organization_id == service.organization_id,
      join: org in assoc(grant, :organization),
      where: service.kind == :gateway and service.organization_id in ^awaited,
      select: {grant, org, service.port}
    )
    |> Repo.all()
    |> Enum.group_by(
      fn {grant, org, _port} -> Render.address(%{grant | organization: org}) end,
      fn {_grant, _org, port} -> port end
    )
  end

  # The addresses a held World's rules name, other than the node's own, that
  # no node has a live place at now: its claim lapsed or was released, its
  # organization closed, its grant ended. A place is looked up by the pair an
  # address is made of, its organization's prefix and its host index.
  defp ended(held, own, now) do
    named =
      for rule <- Map.get(held, "filters", []),
          text <- List.wrap(rule["src"]) ++ List.wrap(rule["dst"]),
          is_binary(text),
          address = text |> String.split("/") |> hd(),
          address not in own,
          {:ok, prefix, host_index} <- [Prefix.locate(address)],
          uniq: true,
          do: {address, prefix, host_index}

    live =
      if named == [] do
        MapSet.new()
      else
        NodeGrant
        |> join(:inner, [grant], org in assoc(grant, :organization), on: is_nil(org.closed_at))
        |> where([grant, org], grant.status == :active)
        |> where(
          [grant, org],
          org.overlay_prefix in ^Enum.uniq(for {_, prefix, _} <- named, do: prefix)
        )
        |> where(
          [grant, org],
          grant.host_index in ^Enum.uniq(for {_, _, index} <- named, do: index)
        )
        |> preload(:organization)
        |> Repo.all()
        |> ClaimExpiry.view(now)
        |> Enum.filter(&(&1.status == :active))
        |> MapSet.new(&Render.address/1)
      end

    for {address, _prefix, _host_index} <- named, address not in live, do: address
  end

  defp empty_world(%Node{} = node, now, latest) do
    Render.world_for(node, [], [], [], nil, %{
      revision: next_revision(latest),
      platform_hostname: setting(:platform_hostname),
      base_domain: setting(:overlay_base_domain),
      public_records: setting(:public_records),
      gateway_addresses: %{},
      derp_map: DerpMap.build(DerpRegions.advertised()),
      computer: computer?(node),
      now: now
    })
  end

  # ── The write ─────────────────────────────────────────────────────────────

  # The lock is already held, from before the load, and `Store`'s writes take
  # it again, which is free: a session is given a lock it has.
  defp write(%Node{} = node, inputs) do
    with {:ok, world} <- write_world(node, inputs),
         {:ok, config} <- write_config(node, inputs) do
      {:ok, {world, config}}
    end
  end

  defp write_world(%Node{} = node, inputs) do
    latest = Store.latest_world(node.id)
    world = world(node, inputs, latest)

    if moved?(world, latest) do
      with {:ok, {_revision, _change}} <-
             Store.put_world(Repo, node.id, world["renderer_version"], world),
           do: {:ok, true}
    else
      {:ok, false}
    end
  end

  defp world(%Node{} = node, inputs, latest) do
    Render.world_for(
      node,
      inputs.grants,
      inputs.services,
      inputs.reach_grants,
      inputs.org_egress,
      %{
        revision: next_revision(latest),
        platform_hostname: setting(:platform_hostname),
        base_domain: setting(:overlay_base_domain),
        public_records: setting(:public_records),
        gateway_addresses: inputs.gateway_addresses,
        derp_map: DerpMap.build(DerpRegions.advertised()),
        policies: inputs.policies,
        claims: inputs.claims,
        platform_machines: inputs.platform_machines,
        links_by_org: inputs.links_by_org,
        link_ceilings_by_org: inputs.link_ceilings_by_org,
        computer: computer?(node),
        awaited: Map.get(inputs, :awaited, []),
        now: inputs.now
      }
    )
  end

  defp computer?(%Node{} = node), do: ComputerNodes.of(node) != :none

  defp write_config(%Node{} = node, inputs) do
    latest = Store.latest_config(node.id)
    config = config(node, inputs)

    if moved?(config, latest) do
      config = Map.put(config, "revision", Store.next_config(Repo, node.id))

      with {:ok, _revision} <-
             Store.put_config(Repo, node.id, Render.renderer_version(), config),
           do: {:ok, true}
    else
      {:ok, false}
    end
  end

  # Numbered 1, which `write_config/2` replaces in a document that is stored.
  defp config(%Node{} = node, inputs) do
    {origin, origins} = origins(node, inputs.grants)

    Render.config_for(
      node,
      inputs.grants,
      inputs.services,
      inputs.reach_grants,
      inputs.org_egress,
      %{
        revision: 1,
        capver_floor: Capver.floor(),
        origin: origin,
        origins: origins,
        claim_expiries: claim_expiries(node, inputs.now),
        lapsed: inputs.lapsed,
        now: inputs.now,
        nodes: inputs.nodes,
        gateway: inputs.gateway,
        gateway_addresses: inputs.gateway_addresses,
        update: NodeUpdate.release()
      }
    )
  end

  # When each tenant's claim on the node lapses or lapsed, for those that say.
  defp claim_expiries(%Node{id: node_id}, now) do
    for {claim, _lapsed?} <- ClaimExpiry.of_node(node_id, now),
        into: %{},
        do: {claim.tenant_id, claim.expires_at}
  end

  # Where the node's owners sign in: the enrolling tenant's address for the
  # document, while that tenant still has the node, and each organization's own
  # for a node that more than that tenant has had. `Render.config_for/6` says
  # what each is for.
  defp origins(%Node{id: node_id}, grants) do
    live = node_id |> NodeClaims.live() |> Enum.map(& &1.tenant_id)

    case NodeClaims.enroller(node_id) do
      {:ok, tenant_id} when live == [tenant_id] ->
        {login_origin(tenant_id), %{}}

      {:ok, tenant_id} ->
        {tenant_id in live && login_origin(tenant_id), by_place(grants, node_id)}

      :none ->
        {login_origin(nil), %{}}
    end
  end

  defp by_place(grants, node_id) do
    for %NodeGrant{node_id: ^node_id} = grant <- grants,
        origin = login_origin(grant.organization.tenant_id),
        into: %{},
        do: {grant.organization_id, origin}
  end

  defp login_origin(tenant_id) do
    case Tenants.login_origin(tenant_id) do
      {:ok, origin} ->
        origin

      {:error, reason} ->
        Logger.error("Login origin unavailable: #{reason}; rendering without it")

        nil
    end
  end

  # The number `Store` is about to allocate for a World, computed here because the
  # renderer stamps it INTO the document and the comparison below has to
  # ignore it. Both reads happen under the one render lock this transaction
  # holds, so they cannot disagree.
  defp next_revision(nil), do: 1
  defp next_revision(%{revision: revision}), do: revision + 1

  # Everything but the revision: a document whose only difference is the number
  # we were about to stamp on it has not moved, and writing it would spend a
  # change seq telling the head to re-fetch what it already has.
  defp moved?(_rendered, nil), do: true

  defp moved?(rendered, %{rendered: stored}),
    do: Map.delete(rendered, "revision") != Map.delete(stored, "revision")

  defp org_index(%NodeGrant{organization: organization}) do
    {:ok, index} = Prefix.index_of(organization.overlay_prefix)
    index
  end

  # A service cannot exist in an organization its node holds no grant in — the
  # composite foreign key says so — so a missing one here is a broken database
  # rather than a case to handle. It raises naming both ids, because the two
  # things that could have gone wrong are indistinguishable from the `nil` this
  # used to return: a broken key, or a loader in this module that did not load
  # the grant it was about to read. The message says which node and which
  # tenant, so the query to run next is obvious.
  defp place!(grants, node_id, org_id) do
    Enum.find(grants, &(&1.node_id == node_id and &1.organization_id == org_id)) ||
      raise "no node_grants row for node #{node_id} in organization #{org_id}; " <>
              "a service exists only where its node holds a grant, so either the " <>
              "composite foreign key has been broken or this render did not load it"
  end

  defp setting(key) do
    :sixnet
    |> Application.fetch_env!(Sixnet.Overlay)
    |> Keyword.fetch!(key)
  end

  # What the render came to, from what it wrote. The mark records it inside the
  # transaction and the telemetry event reports it outside, and they are the
  # same answer because they are the same function.
  # The outcomes that may write a World and never a config: one taken away
  # whole, or less what the node lost.
  @withdrawals [:closed, :awaiting_gateway, :ungranted]

  defp outcome({reason, _world}) when reason in @withdrawals, do: reason
  defp outcome({world, config}), do: if(world or config, do: :rendered, else: :unchanged)
  defp outcome(reason) when is_atom(reason), do: reason

  defp report({:ok, {reason, world} = written}) when reason in @withdrawals do
    {%{world_revisions: count(world), config_revisions: 0}, outcome(written)}
  end

  defp report({:ok, {world, config} = written}) do
    {%{world_revisions: count(world), config_revisions: count(config)}, outcome(written)}
  end

  defp report({:ok, reason}) when is_atom(reason),
    do: {%{world_revisions: 0, config_revisions: 0}, reason}

  defp report({:error, _reason}), do: {%{world_revisions: 0, config_revisions: 0}, :error}

  defp count(true), do: 1
  defp count(false), do: 0
end
