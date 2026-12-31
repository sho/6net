defmodule Sixnet.Overlay.CARotation do
  @moduledoc """
  Replacing the internal CA's root without re-enrolling the fleet: what an
  operator runs, in the order they run it.

  `Sixnet.Overlay.CA` knows roots — which one signs, which ones nodes are
  told to trust, and the moves between those. This knows the fleet: who is
  owed a render when what nodes are told to trust changes, and which nodes
  verify the gateway against a given root. `Sixnet.Release` is the front
  door (`ca_status/0`, `ca_stage/0`, `ca_activate/2`, `ca_reverse/2`,
  `ca_retire/1`, `ca_accept/3`, `ca_rerender/0`), and `README.md` has the
  procedure.

  ## Why the order is stage, wait, activate, retire

  A node verifies the gateway against the roots its client has in hand, and
  the only way it is given new ones is in a config document, through the
  gateway. So:

    1. `stage/0` adds a second root to every node's document while the gateway
       goes on presenting a certificate under the first. Every node that polls
       picks the second root up over a connection it can still verify.
    2. `activate/2` moves issuance to it, once the nodes hold it. A gateway is
       given a certificate under it the next time it asks: when it starts,
       when its certificate is two thirds through its life, and when it is
       given an address its certificate does not name. A node holding both
       roots accepts either.
    3. `retire/1` takes the first root out of every node's document and erases
       its key, once the gateway has been given a certificate under the second.

  A node that was away from before step 1 until after the gateway changed
  certificate holds only the first root. It cannot verify the gateway, so it
  cannot be given the document that would fix that, and it has to join again.
  That is what `activate/2` refuses to do to a node without being told to.

  ## Holding a root takes the node's word, about a document that carries it

  A document that has been rendered is not a document a node has, and a
  document a node has is not a pool its client is using: a client can take a
  document, write the roots down, and go on verifying with the pool it
  started with. So a node holds a root only when its own poll says so — the
  fingerprints of the certificates in the pool that poll was made with
  (`Sixnet.Overlay.TrustReport`).

  **And what a node says is evidence about one document: the one its roots
  were from when it said it.** A poll is answered after it is made, and a
  client installs the roots in whatever it is answered with. A node that
  started with both roots, said so, and was answered with a document that
  carries one has one. So a node sends, with what it trusts, the revision of
  the document it last installed roots from, and it holds a live root only
  when all three are so:

    * its last poll named the root;
    * that poll spoke for a document this service rendered for it, and that
      document carries the root;
    * every document rendered for it since carries the root, its newest
      among them, so nothing it has been handed since, or has yet to be,
      takes the root away.

  "Every document since" is read from the documents themselves, so they all
  have to be there to read. A node's revisions count up by one, and a
  superseded one is kept thirty days
  (`Sixnet.Overlay.Render.Store.prune_revisions/2`): a node whose word is
  about a document that has gone, or with one gone since, does not hold the
  root until it speaks again. That is a node away for a month whose document
  changed meanwhile.

  A node whose client says nothing does not hold it, and neither does one
  that names the root and no document: a client from before clients said
  either, and any client between starting and its first document, which is
  verifying with roots it was started with. For those, `activate/2` needs
  `force: true`.

  The gateway's own node is not asked. It reaches this service beside the
  overlay and verifies nothing against these roots.

  **This rests on clients telling the truth.** Nothing here can check what a
  client verifies with, so a client that names a root it does not hold is
  believed. And it is the client's word as of its last poll: a node whose
  client is replaced with an older one after issuance has moved has gone back
  on it, and nothing here can stop that.

  ## The question is asked while nothing can change the answer

  `Sixnet.Overlay.CA.activate/3` takes both of the CA's locks before it
  reads anything, finds the root the operator named, and runs the question
  here between finding it and moving to it. A second move, or the root being
  abandoned, cannot fall between. Neither can a node: whatever makes one holds
  the fleet lock shared, so it has either committed and is counted, or waits
  until issuance has moved. Neither can a node's word: a poll that changes
  what a node says holds the fleet lock shared while it writes
  (`Sixnet.Overlay.TrustReport.record/2`), so a node that takes back what it
  said has done so before the question is asked, or does so after issuance
  has moved.

  One thing is outside what a lock can hold. Join material carries the roots
  as they were when it was made, and a node verifies the gateway with it when
  it redeems it, up to `Sixnet.Overlay.EnrollmentFlow.preauth_ttl_seconds/0`
  later. It cannot be made at redemption: it is what redemption is verified
  with. So `activate/2` refuses a root staged less than that long ago, with
  five minutes over, unless forced.

  ## Every render is owed in the transaction that changes the roots

  Nothing in an overlay ledger moves when a root is staged or retired, so
  `Sixnet.Overlay.ReconcileWorker` would never find a node's document behind.
  `stage/0` and `retire/1` queue a render of every active node in the same
  transaction as the change, before the change, so the jobs commit with it or
  not at all, and `overlay:ca` stays a lock under which nothing else is taken
  (`Sixnet.Overlay.CA`, "The locks").

  **And the reconciler finds the ones that were lost.** A job queued here is
  this transaction's own (`Sixnet.Overlay.RenderWorker`, "A transaction's own
  job, and no other"): no queue sees it before the commit, so the render it
  runs reads the roots as they are now. It can still come to nothing, because
  a render is discarded after five failures. So the moment the roots last
  changed is one of the signals `Sixnet.Overlay.Renders.stale_node_ids/1`
  compares against a node's render watermark. A node not rendered since then
  is certainly owed a render, and
  the reconciler's next pass, a minute apart, queues it ahead of every node
  it only suspects: 500 a pass, so within a minute unless more than that
  were lost. Two cases are slower, and `README.md` gives the figures. A node
  rendered in the moments around the change, which only the reconciler's
  five minutes of slack can tell is owed, waits behind the rest of the fleet
  for those five minutes and then its turn. And a render discarded after
  five failures is not queued again until an hour after the discard.

  Until it is, `status/0` shows the node: under a live root as one whose
  newest document does not carry it, which also keeps it from passing the
  question `activate/2` asks, and under a retired root as one still told to
  trust it. `rerender/0` queues the fleet by hand.

  ## A retirement is finished when every node has said so

  After `retire/1`, each node is in one of three places as far as the retired
  root goes, and `status/0` lists the last two:

    * **Done.** It says what it trusts and the root is not in it; it says so
      of a document this service rendered for it, which does not carry the
      root; and no document rendered for it since carries the root, all of
      them still being kept. The last is what makes the word good from then
      on: a node that named one root and was then handed two has not dropped
      the second, whatever it last said, until it says so of a document from
      after.
    * **It still trusts it.** It names the root, or its newest document still
      carries it.
    * **Unknown.** Everything else: a node that says nothing, one that does
      not say which document its roots are from, one whose word is about a
      document from before the root was taken out, and one whose word is
      about a document that is no longer kept. Its render having succeeded
      says the node was offered a document without the root, not that its
      client took it.

  The order is of a node's own documents, by revision, and no clock is
  compared. A node that was never rendered a document carrying the root is
  done on a report about any document it has: there is none it could have
  taken the root from.

  An unknown node is settled by name and in no other way: it is removed, or
  `accept/3` records why it is safe to stop waiting for it
  (`Sixnet.Overlay.CAAcceptance`). If it later says enough to be done, that
  is what counts. If it later names the root, the acceptance is removed and
  does not come back when the node goes quiet
  (`Sixnet.Overlay.TrustReport`, "Naming a root takes back an acceptance").

  ## An acceptance is decided while no node can change what it says

  `accept/3` asks where a node stands and then writes, and a node can say
  that it trusts the root between the two. So it does both holding
  `overlay:ca:fleet` exclusively, which is the lock a poll that changes what
  a node says holds shared while it writes, and removes the acceptance under
  (`Sixnet.Overlay.TrustReport.record/3`). A report that names the root has
  then either committed before `accept/3` asks, and the node is refused as
  one that trusts the root, or it writes after the acceptance is committed,
  and removes it. There is no order in which a node has named the root and
  an acceptance from before that is still kept.

  That lock and no narrower one, because it is the one both sides already
  take: nothing new is ordered against anything. It is held for one read of
  the fleet, as a move of issuance holds it, and no other lock is asked for
  while it is: `accept/3` reads the roots and does not take `overlay:ca`.
  Enrolments and changed reports wait for those milliseconds.

  A node that joined more than fifteen minutes after the root was retired is
  asked only if it names the root. Its join material was made after the
  retirement and so was every document rendered for it, so its silence means
  nothing. But a node is enrolled with whatever certificate file it was
  given, and one kept from before the retirement still carries the root: a
  node that says it trusts the root does, whenever it joined.
  """

  import Ecto.Query

  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.CAAcceptance
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.TrustReport
  alias Sixnet.Repo

  # Clocks, and the moment between material being read and being handed over.
  @join_material_margin_seconds 300

  @typedoc """
  A node that does not hold a root, and why.

    * `:no_document` — nothing has been rendered for it. `render` is how its
      last render ended: `:ungranted`, `:awaiting_gateway`, or `nil` for a node
      no render has reached.
    * `:not_rendered` — its newest document does not carry the root. A render
      is queued, or its renders end without writing (`render` says how:
      `:closed` and `:awaiting_gateway` keep the document a node had).

  Those two are so whatever the node says: `reported` may name the root.
  `lapsed` says a tenant's claim on the node has lapsed, which is one way a
  render ends `:closed` (`Sixnet.Overlay.ClaimExpiry`): the node is refused
  when it polls, and is rendered again when the claim is renewed.
    * `:not_reported` — its last poll did not say what it trusts, or it has
      not polled. `version` is the client it last said it runs.
    * `:not_installed` — it says it trusts `reported`, and the root is not
      among them; `rendered_revision` carries it.
    * `:not_confirmed` — it names the root, but not of a document that
      carries it. `spoken_revision` is the revision it says its roots are
      from: `nil` when it named none this service held for it, or has not
      polled since the database was restored
      (`Sixnet.Overlay.TrustReport.ask_again/1`), and otherwise one that does
      not carry the root, or that has one since that does not.
    * `:not_kept` — it names the root, of `spoken_revision`, and that
      document or one since is no longer kept, so what it was handed cannot
      be read.
  """
  @type behind :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          reason:
            :no_document
            | :not_rendered
            | :not_reported
            | :not_installed
            | :not_confirmed
            | :not_kept,
          render: atom() | nil,
          lapsed: boolean(),
          reported: [String.t()] | nil,
          spoken_revision: non_neg_integer() | nil,
          rendered_revision: non_neg_integer() | nil,
          version: String.t() | nil,
          last_seen_at: DateTime.t() | nil
        }

  @typedoc """
  A node that still trusts a retired root, or is still told to.

  `:reports_it` — its last poll named the root. `:rendered_with_it` — its
  newest document carries it, so a render is owed, or its renders end
  without writing a document: `render` says how its last one ended, and
  `lapsed` whether a tenant's claim on it has lapsed.
  """
  @type trusting :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          reason: :reports_it | :rendered_with_it,
          render: atom() | nil,
          lapsed: boolean(),
          last_seen_at: DateTime.t() | nil
        }

  @typedoc """
  A node of which it is not known whether it dropped a retired root.

    * `:not_reported` — it does not say what it trusts. `version` is the
      client it last said it runs.
    * `:no_document_named` — it says what it trusts, without the root, but
      not of a document this service holds for it, or it has not polled since
      the database was restored.
    * `:handed_since` — it says so of `spoken_revision`, and that document
      or one rendered for it since carries the root.
    * `:not_kept` — it says so of `spoken_revision`, and that document or
      one since is no longer kept, so what it was handed cannot be read.
  """
  @type unknown :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          reason: :not_reported | :no_document_named | :handed_since | :not_kept,
          spoken_revision: non_neg_integer() | nil,
          version: String.t() | nil,
          last_seen_at: DateTime.t() | nil
        }

  @typedoc "An unknown node an operator accepted, and the reason they gave."
  @type accepted :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          reason: String.t(),
          at: DateTime.t(),
          last_seen_at: DateTime.t() | nil
        }

  @doc """
  The roots; for each live one the nodes that do not hold it; and for each
  retired one the nodes that still trust it, the ones that do not say, and the
  ones an operator accepted.

  Writes nothing. `nodes` is how many active nodes verify the gateway, which
  is all of them but the gateway's own. `live` is in the order nodes are given
  the certificates. A retirement is finished when `trusted_by` and `unknown`
  are both empty.

  Under a retired root the numbers add up: `nodes` is `asked` and
  `not_asked`, and `asked` is `done`, `trusted_by`, `unknown` and `accepted`.
  A node is not asked when it joined after `joined_by` and does not name the
  root ("A retirement is finished when every node has said so").

  The count and every list are read in one statement, so they are of the
  same fleet.
  """
  @spec status() :: %{
          roots: [CA.root()],
          nodes: non_neg_integer(),
          live: [%{root: CA.root(), behind: [behind()]}],
          retired: [
            %{
              root: CA.root(),
              nodes: non_neg_integer(),
              asked: non_neg_integer(),
              not_asked: non_neg_integer(),
              done: non_neg_integer(),
              joined_by: DateTime.t() | nil,
              trusted_by: [trusting()],
              unknown: [unknown()],
              accepted: [accepted()]
            }
          ]
        }
  def status do
    roots = CA.roots()
    standing = standings(roots)
    of = fn root -> Map.get(standing, root.fingerprint, []) end

    %{
      roots: roots,
      # The same rows the lists below are made from, where there is a root to
      # make any from.
      nodes:
        case roots do
          [] -> Repo.aggregate(fleet(), :count)
          [any | _rest] -> length(of.(any))
        end,
      live:
        for(
          root <- roots,
          root.state != :retired,
          do: %{root: root, behind: behind(of.(root))}
        ),
      retired: for(root <- roots, root.state == :retired, do: retirement(root, of.(root)))
    }
  end

  @doc """
  Mints a second root and queues a render of every active node, so that each
  is told to trust it beside the one that issues.

  `{:error, :rotation_in_progress}` when two roots are already live.
  """
  @spec stage() ::
          {:ok, %{root: CA.root(), queued: non_neg_integer()}}
          | {:error, :rotation_in_progress | term()}
  def stage do
    Repo.transact(fn ->
      queued = enqueue_fleet()

      with {:ok, root} <- CA.stage(), do: {:ok, %{root: root, queued: queued}}
    end)
  end

  @doc """
  Moves issuance to the staged root whose certificate has `fingerprint`, if
  every node holds it and it was staged long enough ago.

  A node holds it when its last poll named it, of a document that carries
  it, and its newest document carries it. `{:error, {:not_converged, behind}}`
  names the nodes that do not,
  and `{:error, {:staged_recently, until}}` says when join material made
  before it was staged stops being redeemable. `force: true` moves issuance
  past both, and the answer carries them: `stranded` is the nodes, each of
  which has to join again unless its client takes the root on before the
  gateway changes certificate, and `unredeemed_until` is that time, or `nil`.

  `opts` is `[]` or `[force: true]`. Anything else, `force: false` and
  `force: "true"` included, is `{:error, {:invalid_options, opts}}`: an
  option that did not say what was meant must not be read as either answer.

  The other refusals are `Sixnet.Overlay.CA.activate/3`'s. A root that has
  issued before is `{:error, {:root_is, :superseded}}` here: moving back to it
  is `reverse/2`.

  The gateway is not told. See the moduledoc for when it asks.
  """
  @spec activate(String.t(), keyword()) ::
          {:ok,
           %{
             issuing: CA.root(),
             superseded: CA.root(),
             stranded: [behind()],
             unredeemed_until: DateTime.t() | nil
           }}
          | {:error,
             {:not_converged, [behind()]}
             | {:staged_recently, DateTime.t()}
             | {:invalid_options, term()}
             | :unknown_root
             | {:root_is, atom()}
             | :expired}
  def activate(fingerprint, opts \\ []), do: move(fingerprint, :staged, opts)

  @doc """
  Moves issuance back to the superseded root whose certificate has
  `fingerprint`: the way out of a move that has gone wrong, for as long as
  neither root has been retired.

  It asks what `activate/2` asks, of the root it moves back to, and takes the
  same `opts`. A node that joined since issuance moved was handed both roots,
  so the answer is usually yes.
  """
  @spec reverse(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def reverse(fingerprint, opts \\ []), do: move(fingerprint, :superseded, opts)

  defp move(fingerprint, from, opts) do
    with {:ok, force} <- force(opts),
         {:ok, moved} <- CA.activate(fingerprint, from, &gate(&1, force)) do
      {gate, moved} = Map.pop!(moved, :gate)

      {:ok, Map.merge(moved, gate)}
    end
  end

  defp force([]), do: {:ok, false}
  defp force(force: true), do: {:ok, true}
  defp force(other), do: {:error, {:invalid_options, other}}

  # Runs inside `CA.activate/3`, under both locks.
  defp gate(root, force) do
    behind = root |> standing() |> behind()
    until = redeemable_until(root)

    cond do
      force -> {:ok, %{stranded: behind, unredeemed_until: until}}
      behind != [] -> {:error, {:not_converged, behind}}
      until -> {:error, {:staged_recently, until}}
      true -> {:ok, %{stranded: [], unredeemed_until: nil}}
    end
  end

  # When join material made before `root` existed stops being redeemable, if
  # that is still to come.
  defp redeemable_until(%{inserted_at: staged_at}) do
    until =
      DateTime.add(
        staged_at,
        EnrollmentFlow.preauth_ttl_seconds() + @join_material_margin_seconds,
        :second
      )

    if DateTime.before?(DateTime.utc_now(), until), do: until
  end

  @doc """
  Retires the live root whose certificate has `fingerprint`, erases its key,
  and queues a render of every active node so that each stops being told to
  trust it.

  See `Sixnet.Overlay.CA.retire/1` for the refusals. A retirement is not
  finished when this answers: `status/0` lists the nodes that still trust the
  root and the ones that do not say, and it is finished when both lists are
  empty.
  """
  @spec retire(String.t()) ::
          {:ok, %{root: CA.root(), queued: non_neg_integer()}}
          | {:error, :unknown_root | {:root_is, atom()} | :gateway_not_reissued}
  def retire(fingerprint) do
    Repo.transact(fn ->
      queued = enqueue_fleet()

      with {:ok, root} <- CA.retire(fingerprint), do: {:ok, %{root: root, queued: queued}}
    end)
  end

  @doc """
  Records that `node_id` will not say whether it dropped the retired root
  whose certificate has `fingerprint`, and why it is safe to stop waiting.

  Only for a node that is unknown: `{:error, {:node_is, :done}}` for one that
  has said it does not trust the root, `{:error, {:node_is, :trusting}}` for
  one that still does or is still told to, and `{:error, :unknown_node}` for
  one that is not asked — no such node, a removed one, the gateway's own, or
  one that joined after the root was retired and does not name it. `reason`
  is what a person reading `status/0` later is told, and may not be blank.
  Given again for the same node, it replaces the reason.

  It lasts until the node names the root. That removes it, and the node has
  to be accepted again.
  """
  @spec accept(String.t(), Ecto.UUID.t(), String.t()) ::
          {:ok, accepted()}
          | {:error,
             :unknown_root
             | {:root_is, atom()}
             | :unknown_node
             | {:node_is, :done | :trusting}
             | :reason_required}
  def accept(fingerprint, node_id, reason) when is_binary(node_id) and is_binary(reason) do
    reason = String.trim(reason)

    # See "An acceptance is decided while no node can change what it says".
    Repo.transact(fn ->
      :ok = CA.lock_fleet(:exclusive)

      with {:ok, root} <- retired(fingerprint),
           :ok <- if(reason == "", do: {:error, :reason_required}, else: :ok),
           {:ok, node} <- unknown(root, node_id) do
        at = DateTime.utc_now()

        Repo.insert!(
          %CAAcceptance{root: root.fingerprint, node_id: node.node_id, reason: reason, at: at},
          on_conflict: {:replace, [:reason, :at]},
          conflict_target: [:root, :node_id]
        )

        {:ok,
         node
         |> Map.take([:node_id, :name, :last_seen_at])
         |> Map.merge(%{reason: reason, at: at})}
      end
    end)
  end

  defp retired(fingerprint) do
    case Enum.find(CA.roots(), &(&1.fingerprint == fingerprint)) do
      nil -> {:error, :unknown_root}
      %{state: :retired} = root -> {:ok, root}
      %{state: state} -> {:error, {:root_is, state}}
    end
  end

  defp unknown(root, node_id) do
    case Enum.find(standing(root), &(&1.node_id == node_id and asked?(&1, root))) do
      nil ->
        {:error, :unknown_node}

      node ->
        if place(node) in [:unknown, :accepted],
          do: {:ok, node},
          else: {:error, {:node_is, place(node)}}
    end
  end

  @doc """
  Queues a render of every active node. A node whose document would not
  change gets no new revision, so this is safe to run again.
  """
  @spec rerender() :: {:ok, %{queued: non_neg_integer()}}
  def rerender, do: {:ok, %{queued: enqueue_fleet()}}

  defp enqueue_fleet do
    {:ok, jobs} =
      from(node in Node, where: node.status == :active, order_by: node.id, select: node.id)
      |> Repo.all()
      |> RenderWorker.enqueue()

    length(jobs)
  end

  # The nodes that verify the gateway: every active node but the gateway's
  # own. A gateway is a node whose `gateway` listener the platform approved,
  # which is not something a tenant can say of its own node.
  defp fleet do
    from(node in Node, as: :node, where: node.status == :active and not exists(gateway()))
  end

  defp gateway do
    from(service in NodeService,
      where:
        service.node_id == parent_as(:node).id and service.kind == :gateway and
          service.status == :approved
    )
  end

  # Each node of the fleet, once for each of `roots`, with what it was last
  # rendered and what it last said, as far as that root goes: a map from a
  # root's fingerprint to its nodes, in the order of their ids. One statement
  # for all of them, so every list and every count is of the same fleet at the
  # same moment. A bundle is certificates one after another, so a document
  # carrying a root is one containing its PEM.
  #
  # `since` is the documents rendered for the node from the one it says its
  # roots are from: whether they are all still there (`whole`), and whether
  # some or every one of them carries the root.
  #
  # Uncompiled (`Sixnet.Repo.uncompiled/1`): several things are read for each node
  # and root, so PostgreSQL's estimate grows with their number, and from some
  # number on it would compile the statement at every read.
  defp standings([]), do: %{}

  defp standings(roots) do
    named = for root <- roots, do: %{fingerprint: root.fingerprint, pem: root.certificate_pem}

    newest =
      from(revision in NodeConfigRevision,
        where: revision.node_id == parent_as(:node).id,
        order_by: [desc: revision.revision],
        limit: 1,
        select: %{
          revision: revision.revision,
          ca_pem: fragment("?->'gateway'->>'ca_pem'", revision.rendered)
        }
      )

    # Every document rendered for the node from the one its word is about to
    # its newest. An aggregate with no grouping, so one row whatever it finds,
    # and none of it for a node that names no document.
    since =
      from(revision in NodeConfigRevision,
        where:
          revision.node_id == parent_as(:node).id and
            revision.revision >= parent_as(:report).revision,
        select: %{
          kept: count(),
          some:
            fragment(
              "coalesce(bool_or(coalesce(strpos(?->'gateway'->>'ca_pem', ?) > 0, false)), false)",
              revision.rendered,
              parent_as(:root).pem
            ),
          every:
            fragment(
              "coalesce(bool_and(coalesce(strpos(?->'gateway'->>'ca_pem', ?) > 0, false)), false)",
              revision.rendered,
              parent_as(:root).pem
            )
        }
      )

    # The roots are what this is `from`, and the fleet is joined to them: a
    # subquery that is joined may read only that binding in what it selects,
    # and `since` selects on the root's certificate.
    from(root in values(named, %{fingerprint: :string, pem: :string}),
      as: :root,
      cross_join: node in Node,
      as: :node,
      where: node.status == :active and not exists(gateway()),
      left_lateral_join: newest in subquery(newest),
      on: true,
      left_join: report in TrustReport,
      as: :report,
      on: report.node_id == node.id,
      left_lateral_join: since in subquery(since),
      on: true,
      left_join: presence in NodePresence,
      on: presence.node_id == node.id,
      left_join: mark in RenderMark,
      on: mark.node_id == node.id,
      left_join: acceptance in CAAcceptance,
      on: acceptance.node_id == node.id and acceptance.root == root.fingerprint,
      order_by: node.id,
      select: %{
        root: root.fingerprint,
        node_id: node.id,
        name: node.name,
        joined_at: node.inserted_at,
        rendered_revision: newest.revision,
        rendered: fragment("coalesce(strpos(?, ?) > 0, false)", newest.ca_pem, root.pem),
        reported: report.roots,
        held: fragment("coalesce(? = ANY(?), false)", root.fingerprint, report.roots),
        spoken_revision: report.revision,
        # Revisions of a node count up by one, so this many rows is every
        # document from the one it named to its newest, the named one too.
        # They skip once where `Sixnet.Overlay.ConfigFloor` was raised, and a
        # node is then waited for until it names a document from after that.
        whole:
          fragment(
            "coalesce(? = ? - ? + 1, false)",
            since.kept,
            newest.revision,
            report.revision
          ),
        some: since.some,
        every: since.every,
        version: presence.version,
        last_seen_at: presence.last_seen_at,
        render: mark.outcome,
        # A tenant's claim on the node has lapsed, by the clock a render is
        # judged by (`Sixnet.Overlay.ClaimExpiry`).
        lapsed:
          fragment(
            """
            EXISTS (
              SELECT 1 FROM node_claims claim
               WHERE claim.node_id = ?
                 AND claim.ended_at IS NULL
                 AND claim.expires_at IS NOT NULL
                 AND (claim.lapsed_at IS NOT NULL
                      OR claim.expires_at <= (clock_timestamp() AT TIME ZONE 'UTC'))
            )
            """,
            node.id
          ),
        accepted: acceptance.reason,
        accepted_at: acceptance.at
      }
    )
    |> then(&Repo.uncompiled(fn -> Repo.all(&1) end))
    |> Enum.group_by(& &1.root)
  end

  defp standing(root), do: [root] |> standings() |> Map.get(root.fingerprint, [])

  # Of a retired root, a node that joined after the last join material
  # carrying it could be redeemed is asked only if it names the root.
  defp asked?(%{held: true}, _root), do: true

  defp asked?(%{joined_at: joined_at}, %{state: :retired, retired_at: %DateTime{} = retired_at}),
    do: DateTime.compare(utc(joined_at), joined_by(retired_at)) != :gt

  defp asked?(_node, _live), do: true

  defp joined_by(%DateTime{} = retired_at) do
    DateTime.add(
      retired_at,
      EnrollmentFlow.preauth_ttl_seconds() + @join_material_margin_seconds,
      :second
    )
  end

  defp utc(%DateTime{} = at), do: at
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  # A node holds a live root when it names it, of a document that carries it,
  # and every document rendered for it since carries it. See "Holding a root
  # takes the node's word, about a document that carries it".
  defp behind(nodes) do
    for node <- nodes, not (node.held and node.whole and node.every) do
      node
      |> Map.drop([
        :root,
        :joined_at,
        :held,
        :rendered,
        :whole,
        :some,
        :every,
        :accepted,
        :accepted_at
      ])
      |> Map.put(:reason, reason(node))
    end
  end

  defp reason(%{rendered_revision: nil}), do: :no_document
  defp reason(%{rendered: false}), do: :not_rendered
  defp reason(%{reported: nil}), do: :not_reported
  defp reason(%{held: false}), do: :not_installed
  defp reason(%{spoken_revision: revision, whole: false}) when is_integer(revision), do: :not_kept
  defp reason(_node), do: :not_confirmed

  # See "A retirement is finished when every node has said so".
  defp retirement(root, nodes) do
    {asked, not_asked} = Enum.split_with(nodes, &asked?(&1, root))
    placed = Enum.group_by(asked, &place/1)

    %{
      root: root,
      nodes: length(nodes),
      asked: length(asked),
      not_asked: length(not_asked),
      done: length(Map.get(placed, :done, [])),
      joined_by: if(root.retired_at, do: joined_by(root.retired_at)),
      trusted_by:
        for node <- Map.get(placed, :trusting, []) do
          node
          |> Map.take([:node_id, :name, :render, :lapsed, :last_seen_at])
          |> Map.put(:reason, if(node.held, do: :reports_it, else: :rendered_with_it))
        end,
      unknown:
        for node <- Map.get(placed, :unknown, []) do
          node
          |> Map.take([:node_id, :name, :spoken_revision, :version, :last_seen_at])
          |> Map.put(:reason, unsettled(node))
        end,
      accepted:
        for node <- Map.get(placed, :accepted, []) do
          node
          |> Map.take([:node_id, :name, :last_seen_at])
          |> Map.merge(%{reason: node.accepted, at: node.accepted_at})
        end
    }
  end

  # Where a node stands with a retired root. What it says comes first: an
  # acceptance settles a node whose word does not, and only that.
  defp place(%{held: true}), do: :trusting
  defp place(%{rendered: true}), do: :trusting

  defp place(%{reported: reported, whole: true, some: false}) when is_list(reported),
    do: :done

  defp place(%{accepted: reason}) when is_binary(reason), do: :accepted
  defp place(_unsettled), do: :unknown

  defp unsettled(%{reported: nil}), do: :not_reported
  defp unsettled(%{spoken_revision: nil}), do: :no_document_named
  defp unsettled(%{whole: false}), do: :not_kept
  defp unsettled(_node), do: :handed_since
end
