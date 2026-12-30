defmodule Sixnet.Overlay.OrgLinks do
  @moduledoc """
  Bilateral cross-organization links backed by projected guest `NodeGrant`s.

  A provider organization offers a link to a consumer organization (minting a
  one-time offer token) and declares `exports` in its network policy. Once the
  consumer organization accepts the link with that token, `sync_link/2` projects
  scoped guest `NodeGrant`s inside the consumer's `/80` for every exported
  provider node.

  Because guest addresses live inside the consumer's `/80`, RFC 6724 OS source
  address selection and `tsnode.SourceFor` always choose the consumer org's
  source IP cleanly—even on multi-org devices—and MagicDNS gives linked nodes
  first-class names (`<label>.<provider-slug>.<consumer-slug>.<base>` and
  `<label>.<provider-slug>.<base>`).

  Either organization may revoke the link at any moment, immediately
  deactivating all guest grants and tearing down every filter edge.

  ## What is in a transaction with what

  `revoke/3` is one transaction: the link's status, the end of its guests and
  the renders that close it commit together or not at all.

  The other writers are two steps. `accept/3` activates the link and then
  makes the guests; a policy, a tag or a node's grant in the provider commits
  and then calls `sync_guests/2`, `sync_provider/2` or
  `deactivate_node_exports/3`. A process that stops between the two leaves
  guests that were not made or not ended, and so does a write that is refused,
  which those callers do not hear about. `sweep/2` is what repairs that, once a
  minute, from `Sixnet.Overlay.LinkSweepWorker`.

  A person's device whose owner joins or leaves the consumer changes from a
  link's place to its own or back (`Sixnet.Overlay.Grants`, "A place is its
  device's own or a link's"). The owner's reconcile does it, with `take_over/4`
  for the way back, and `sweep/2` repairs what that missed.

  None of those leaves a provider's node open, with one exception. A render
  reads the links that are active and the provider's exports as they stand
  when it runs, and the provider's own transaction queues a render of its
  nodes, so the host stops admitting the consumer whether or not the guest
  row was ended.

  The exception is a host whose grant in the provider was its only place of
  its own (`Sixnet.Overlay.Grants.deactivate/3`, stopped before its second
  step). The render that grant's end queued does not write the host whole:
  it takes out the address that was lost and keeps the rest, and the guest
  address and the filter that admits the consumer's members to it are among
  the rest. Once the guest is ended, by a revoke or by `sweep/2`, the host
  has no place at all and its render is skipped, so that World stays as it
  is. Nothing in this module closes it; it is
  `Sixnet.Overlay.RenderWorker`'s to close.

  ## A closed organization

  A link with a closed organization at either end carries nothing, and
  nothing of it is ended: the link stays active and its guests stay active,
  so a reopen needs nothing restored, and `sweep/2` leaves such a link alone
  meanwhile. It is the render that leaves the link out
  (`consumer_link_context/1`), so the close and the reopen each have to
  queue a render of both ends.

  A consumer's close does that by itself: the provider's hosts hold guest
  grants in the consumer, and are rendered with its nodes. A provider's
  close renders the provider's own nodes, and the consumers' members are
  none of them, so `enqueue_consumers/1` queues those in the same
  transaction.

  The provider's own host is the exception again. With its organization
  closed its only live place is its guest place, so it is not rendered whole
  and keeps the guest address and the filter to it, as above, until the
  link is revoked or its organization reopens.
  """

  require Logger

  import Ecto.Query

  alias Sixnet.AfterCommit
  alias Sixnet.Overlay.DeviceApproval
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Overlay.PlaceStanding
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject

  @token_prefix "6nl_"

  # A guest's write that was refused. One event for each, from a revoke, a
  # sync and the sweep alike.
  @refused [:sixnet, :overlay, :link_guest, :refused]

  # The most guests under links that are not active one pass of the sweep
  # ends. What it does not reach is still there on the next pass.
  @stray_batch 500

  # The most people one pass of the sweep queues a reconcile for. The next pass
  # starts after them.
  @owner_batch 500

  @doc """
  Creates a pending link offer from `provider_org` to the open network named by
  `consumer_slug`. Returns `{:ok, link, raw_token}` (the token is shown once).
  """
  @spec offer(term(), Network.t(), String.t()) ::
          {:ok, OrgLink.t(), String.t()}
          | {:error, :not_found | :self_link | :organization_closed | :already_linked | term()}
  def offer(_actor, %Network{closed_at: closed}, _slug) when not is_nil(closed),
    do: {:error, :organization_closed}

  def offer(_actor, %Network{tenant_id: nil}, _slug), do: {:error, :not_found}

  def offer(_actor, %Network{} = provider_org, consumer_slug) when is_binary(consumer_slug) do
    slug = String.trim(consumer_slug)

    consumer_org =
      from(n in Network,
        where: n.slug == ^slug and n.tenant_id == ^provider_org.tenant_id and is_nil(n.closed_at)
      )
      |> Repo.one()

    case consumer_org do
      nil ->
        {:error, :not_found}

      %Network{id: id} when id == provider_org.id ->
        {:error, :self_link}

      %Network{} = consumer_org ->
        raw_token =
          @token_prefix <> (:crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false))

        hash = token_hash(raw_token)

        %OrgLink{}
        |> OrgLink.changeset(%{
          provider_org_id: provider_org.id,
          consumer_org_id: consumer_org.id,
          status: :pending,
          token_hash: hash
        })
        |> Repo.insert()
        |> case do
          {:ok, link} ->
            link = Repo.preload(link, [:provider_org, :consumer_org])
            ResourceChanges.announce(provider_org.id, "org_links", link.id)
            {:ok, link, raw_token}

          {:error, %Ecto.Changeset{} = cs} ->
            if Keyword.has_key?(cs.errors, :provider_org_id),
              do: {:error, :already_linked},
              else: {:error, cs}
        end
    end
  end

  @doc """
  Accepts a pending link offer on behalf of `consumer_org` using the one-time
  offer token, activating the link and projecting any currently exported
  provider nodes into `consumer_org`'s `/80`.
  """
  @spec accept(term(), Network.t(), String.t()) ::
          {:ok, OrgLink.t()} | {:error, :not_found | :organization_closed | term()}
  def accept(_actor, %Network{closed_at: closed}, _token) when not is_nil(closed),
    do: {:error, :organization_closed}

  def accept(actor, %Network{id: consumer_id}, raw_token) when is_binary(raw_token) do
    hash = token_hash(String.trim(raw_token))
    now = DateTime.utc_now()

    result =
      AfterCommit.transact(fn ->
        link =
          from(l in OrgLink,
            where:
              l.consumer_org_id == ^consumer_id and l.status == :pending and
                l.token_hash == ^hash,
            lock: "FOR UPDATE"
          )
          |> Repo.one()

        case link do
          nil ->
            {:error, :not_found}

          %OrgLink{} = pending ->
            with {:ok, active} <-
                   pending
                   |> OrgLink.changeset(%{
                     status: :active,
                     accepted_at: now,
                     token_hash: nil
                   })
                   |> Repo.update() do
              ResourceChanges.announce(active.provider_org_id, "org_links", active.id)
              ResourceChanges.announce(active.consumer_org_id, "org_links", active.id)
              {:ok, Repo.preload(active, [:provider_org, :consumer_org])}
            end
        end
      end)

    case result do
      {:ok, link} ->
        :ok = sync_link(actor, link)
        {:ok, link}

      error ->
        error
    end
  end

  @doc """
  Revokes an open (`pending` or `active`) link from either side, in one
  transaction: the link's status, the end of every guest `NodeGrant` under it,
  and a render of every node the link reached.

  The renders are of the consumer's nodes, of each guest's own node, and of
  the nodes the provider exports to this consumer. The last two are the
  provider's hosts, whose Worlds are what admit the consumer's members; a
  render of one reads the links that are active when it runs, so it closes
  the host whether or not that host's guest was ended. Queued with the status
  in one commit, there is no moment at which the link reads revoked and
  nothing is on its way to close it.

  ## A guest that cannot be ended does not stop the revoke

  Each guest is ended under a savepoint
  (`Sixnet.Overlay.Grants.deactivate_link_guest_under_savepoint/3`). One
  whose end is refused is rolled back to its savepoint and left active, and
  the status, the other guests and every render commit as above: the
  refusing guest's node is rendered with the rest, and that render closes it.
  After the commit the guest is logged at error with its link and its node
  and counted (`#{inspect(@refused)}`), and `sweep/2` tries it again on its
  next passes. The answer is `{:ok, link}` either way.

  Nothing short of a guest whose stream no longer folds to a valid row, or
  the database refusing the write, refuses today. The second arrives raised,
  as one of three errors the savepoint function names and rolls back. An
  error that is not a refused write of one guest fails the revoke as it would
  any other writer, and the link is left as it was.

  ## What it costs

  The consumer's grant lock is held from the first guest to the commit, and
  every other writer of a grant in the consumer waits for it. Each guest is
  about eleven statements under it, so a link with a hundred guests holds it
  for something over a thousand statements: about a second on an idle
  database, two or more on a busy one.

  ## Against a sync making a guest at the same moment

  The link's row is locked `FOR NO KEY UPDATE`, and the consumer's grant lock
  is taken after it. `Sixnet.Overlay.Grants.ensure_link_guest/5` holds that
  grant lock while its insert checks the guest's foreign key, which takes
  `FOR KEY SHARE` on this row. `FOR UPDATE` here would refuse that check
  while waiting for the lock its holder has: a deadlock. A revoke changes no
  key column, so it does not ask for the key.

  The guests are read after the grant lock is taken, and
  `ensure_link_guest/5` reads the link again under the same lock. A guest
  made while a revoke is under way is either there to be ended by it, or is
  refused after it.

  A link already revoked is `{:ok, link}`, and any guest still active under
  it is ended as above.
  """
  @spec revoke(term(), Network.t(), Ecto.UUID.t()) ::
          {:ok, OrgLink.t()} | {:error, :not_found | term()}
  def revoke(actor, %Network{id: org_id}, link_id) when is_binary(link_id) do
    case AfterCommit.transact(fn -> revoke_now(actor, org_id, link_id) end) do
      {:ok, {link, left}} ->
        for {guest, reason} <- left, do: refused(:revoke, guest.link_id, guest.node_id, reason)
        {:ok, link}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp revoke_now(actor, org_id, link_id) do
    link =
      from(l in OrgLink,
        where:
          l.id == ^link_id and
            (l.provider_org_id == ^org_id or l.consumer_org_id == ^org_id),
        lock: "FOR NO KEY UPDATE"
      )
      |> Repo.one()

    with %OrgLink{status: was} <- link || {:error, :not_found},
         {:ok, revoked} <- mark_revoked(link),
         revoked = Repo.preload(revoked, [:provider_org, :consumer_org]),
         :ok <- Grants.lock_org(NodeGrantEvent, revoked.consumer_org_id),
         guests = active_guests(revoked),
         left = end_guests(actor, guests),
         {:ok, _renders} <- close(revoked, guests, was) do
      {:ok, {revoked, left}}
    end
  end

  defp mark_revoked(%OrgLink{status: :revoked} = already), do: {:ok, already}

  defp mark_revoked(%OrgLink{} = open) do
    with {:ok, revoked} <-
           open
           |> OrgLink.changeset(%{
             status: :revoked,
             revoked_at: DateTime.utc_now(),
             token_hash: nil
           })
           |> Repo.update() do
      ResourceChanges.announce(revoked.provider_org_id, "org_links", revoked.id)
      ResourceChanges.announce(revoked.consumer_org_id, "org_links", revoked.id)
      {:ok, revoked}
    end
  end

  defp active_guests(%OrgLink{id: link_id, consumer_org_id: consumer_id}) do
    from(g in NodeGrant,
      where: g.organization_id == ^consumer_id and g.link_id == ^link_id and g.status == :active,
      order_by: g.id
    )
    |> Repo.all()
  end

  # The guests that could not be ended, each with why.
  defp end_guests(actor, guests) do
    Enum.flat_map(guests, fn guest ->
      case Grants.deactivate_link_guest_under_savepoint(actor, guest, "link revoked") do
        :ok -> []
        {:error, reason} -> [{guest, reason}]
      end
    end)
  end

  # A link that was only offered reached nobody, and one revoked before now
  # with no guest left was closed by the revoke that revoked it.
  defp close(%OrgLink{}, [], was) when was != :active, do: {:ok, []}

  # Each guest's node is named because nothing else queues it: an ended
  # guest's node is no longer one of the consumer's, and it need not be among
  # the provider's exports either, if the export was withdrawn and the guest
  # not yet ended. The exported nodes are named for the ones with no guest
  # yet. All of them in one enqueue, and not one for each guest, while the
  # consumer's grant lock is held.
  defp close(%OrgLink{} = link, guests, _was) do
    hosts = Map.keys(compute_provider_exports(link.provider_org_id, link.consumer_org.slug))

    with {:ok, consumers} <- RenderWorker.enqueue_organization(link.consumer_org_id),
         {:ok, hosts} <- RenderWorker.enqueue(Enum.map(guests, & &1.node_id) ++ hosts) do
      {:ok, consumers ++ hosts}
    end
  end

  @doc "Lists all non-revoked outgoing (provider) and incoming (consumer) links for `org_id`."
  @spec list(Ecto.UUID.t()) :: %{outgoing: [OrgLink.t()], incoming: [OrgLink.t()]}
  def list(org_id) when is_binary(org_id) do
    outgoing =
      from(l in OrgLink,
        where: l.provider_org_id == ^org_id and l.status in [:pending, :active],
        order_by: [desc: l.inserted_at],
        preload: [:provider_org, :consumer_org]
      )
      |> Repo.all()

    incoming =
      from(l in OrgLink,
        where: l.consumer_org_id == ^org_id and l.status in [:pending, :active],
        order_by: [desc: l.inserted_at],
        preload: [:provider_org, :consumer_org]
      )
      |> Repo.all()

    %{outgoing: outgoing, incoming: incoming}
  end

  @doc "Reconciles guest grants for every active outgoing link of `provider_org_id`."
  @spec sync_provider(term(), Ecto.UUID.t()) :: :ok
  def sync_provider(actor, provider_org_id) when is_binary(provider_org_id) do
    provider_org_id |> outgoing() |> Enum.each(&reconcile(actor, &1, :sync))
  end

  @doc """
  `sync_provider/2` for a writer whose own transaction has queued a render of
  the provider's nodes and of its consumers' (`enqueue_consumers/1`), as a
  policy's save does. It makes and ends the guests and queues nothing itself, so
  that each node is rendered once for the save. A guest that is made or ended
  queues what it changes with its own write, as every change of a place does
  (`Sixnet.Overlay.Grants`).
  """
  @spec sync_guests(term(), Ecto.UUID.t()) :: :ok
  def sync_guests(actor, provider_org_id) when is_binary(provider_org_id) do
    provider_org_id |> outgoing() |> Enum.each(&reconcile(actor, &1, :guests))
  end

  defp outgoing(provider_org_id) do
    from(l in OrgLink,
      where: l.provider_org_id == ^provider_org_id and l.status == :active,
      preload: [:provider_org, :consumer_org]
    )
    |> Repo.all()
  end

  @doc """
  Reconciles projected guest `NodeGrant`s in `link.consumer_org` to match
  `link.provider_org`'s current `exports` policy, and renders both ends.

  For the writer that has just changed what the provider exports: every
  exported node is asked for its guest, the guests no longer exported are
  ended, and the consumer's nodes and every node touched are rendered whether
  or not a guest changed, because the ports an export allows may have.

  A guest's write that is refused with an `{:error, _}` is logged at error
  and counted (`#{inspect(@refused)}`), and `sweep/2` tries it again. One the
  database refuses is raised to the caller, as it was before there was a
  sweep; the guests after it are left to the sweep as well.
  """
  @spec sync_link(term(), OrgLink.t()) :: :ok
  def sync_link(actor, %OrgLink{} = link) do
    _counts = reconcile(actor, link, :sync)
    :ok
  end

  @typedoc """
  What one pass over the links did: the links it took, the guests it made
  and ended, the guest writes that were refused, and the links it could not
  reconcile at all.
  """
  @type counts :: %{
          links: non_neg_integer(),
          made: non_neg_integer(),
          ended: non_neg_integer(),
          refused: non_neg_integer(),
          failed: non_neg_integer()
        }

  @nothing %{links: 0, made: 0, ended: 0, refused: 0, failed: 0}

  @doc """
  Brings the guests into line with the links, for everything a writer left
  undone: `Sixnet.Overlay.LinkSweepWorker` runs it once a minute.

  Three things, in this order:

    * every guest still active under a link that is not active is ended, at
      most `:strays` a pass (#{@stray_batch} unless told otherwise);
    * for every person whose device is in an open organization with a gateway
      by a link, or was, and who is a live member there, a
      `Sixnet.Overlay.UserGrantWorker` is queued, which makes the place their
      own; at most `:owners` people a pass (#{@owner_batch} unless told
      otherwise), taken in turn as the links are (below);
    * for every active link between two open organizations, the guests the
      provider's exports call for and that are missing are made, the guests
      under the link that are not named for its provider are given their name,
      and the guests no longer exported are ended. A person's device whose
      owner is a live member of the consumer is asked for no guest, and one
      whose own place there has ended while its owner is not is.

  Each guest made or ended is its own transaction and queues its renders in
  it. A pass that finds nothing to repair writes nothing: no event, no
  render, no job.

  ## What it repairs

  A link accepted whose guests were not made; a policy, a tag or a node's
  grant in the provider that committed and whose sync did not run; a guest's
  write that was refused, by a revoke or a sync; and the exports that move
  with no sync at all: a service approved or removed, a claim that changes, a
  node granted into the provider. And a place that is not whose it should be
  since its device's owner joined or left the consumer.

  ## Nothing one guest or one link does stops the pass

  A guest's write that is refused is counted, logged at error with its link
  and node (`#{inspect(@refused)}`), and passed over, whether the refusal is
  an `{:error, _}` or is raised: each write is a transaction of its own, so
  one that raises has left nothing half written. The other guests of that
  link, and the links after it, are done all the same.

  A link that cannot be reconciled at all, because reading its provider's
  exports raises, is logged at error and counted as `:failed`, and the pass
  goes on to the next. `:next` moves past it like any other link, so a link
  that fails every time is tried once each time round the ring and holds
  nothing else back.

  A guest that goes on refusing is one error line for each pass that meets
  it, from each arm that does: one from the first arm above, and a second
  from the other once a new link between the same two organizations wants
  that guest back.

  ## A guest is read again before it is ended

  The guests to end are read with no lock, and a guest is one row for its
  node in the consumer whichever link holds it. A link accepted between that
  read and the end takes the row over. So each end reads the guest again
  under the consumer's grant lock and leaves it unless it is still under the
  link it was read under, and, for the first arm, that link is still not
  active (`Sixnet.Overlay.Grants.deactivate_link_guest/4`, `:only`).

  ## A guest held under another link

  A node two providers export to one consumer has one grant there, and so one
  guest: the first link's to bring it there. Where it is active under a link
  that is itself active it is left to that link, by a sync as by the sweep, and
  whether or not that link's provider is closed. Once that link is revoked, or
  no longer exports the node, the guest is the other's by the next pass, at the
  same address and under that provider's name.

  ## A pass is bounded

  The active links are taken in the order of their ids, starting after
  `:after` and round to the start again, and a pass stops taking them once it
  has run for `:budget_ms` or has taken `:links` of them, whichever is given
  and comes first. It always takes one. The answer's `:next` is the last link
  it took, for the next pass to start after: the links wait their turn in a
  ring, and the one checked longest ago is the next one checked. `:next` is
  `nil` when the pass reached every link, and the next pass starts wherever
  it is told to.

  The people whose reconcile is queued take turns in the same way, in the order
  of their ids from just after `:owners_after`, and `:owners_next` is where the
  next pass starts. So one whose reconcile fails every time is asked for again
  once in each round, and holds nobody back: among N such people everyone is
  asked for within N / #{@owner_batch} passes, rounded up.

  ## What it costs, and how long a guest can wait

  A pass with nothing to repair is three statements and eight more for each
  link, and the time goes with the nodes of each link's provider. Measured
  with one provider: 2 ms a link at 10 nodes, 3 ms at 100, 25 ms at 1,000,
  52 ms at 3,000. Measured in review with every link to a provider of its
  own, ten nodes each, on a busy machine: 0.7 s for 100 links and 1.9 s for
  300.

  So with the worker's two seconds a pass reaches every link up to a few
  hundred of them, and a guest waits a minute at most. Beyond that the ring
  is in use and the wait is a minute for each two seconds a whole round
  takes: about ten minutes at 3,000 links by the figures above. A guest
  under a link that is not active waits one pass, or one more for each
  #{@stray_batch} such guests ahead of it; they are taken lowest id first,
  so that many that refuse for ever would hold back the ones behind them.
  """
  @spec sweep(term(), keyword()) :: %{
          links: non_neg_integer(),
          made: non_neg_integer(),
          ended: non_neg_integer(),
          refused: non_neg_integer(),
          failed: non_neg_integer(),
          next: Ecto.UUID.t() | nil,
          owners_next: Ecto.UUID.t() | nil
        }
  def sweep(actor, opts \\ []) do
    started = System.monotonic_time(:millisecond)
    budget = Keyword.get(opts, :budget_ms)
    most = Keyword.get(opts, :links)

    spent? = fn taken ->
      taken > 0 and
        ((is_integer(most) and taken >= most) or
           (is_integer(budget) and System.monotonic_time(:millisecond) - started >= budget))
    end

    strays = end_strays(actor, Keyword.get(opts, :strays, @stray_batch))
    owners_next = queue_owners(opts)
    ring = active_links(Keyword.get(opts, :after))

    {counts, last, taken} =
      Enum.reduce_while(ring, {strays, nil, 0}, fn link, {counts, last, taken} ->
        if spent?.(taken) do
          {:halt, {counts, last, taken}}
        else
          {:cont, {add(counts, repair(actor, link)), link.id, taken + 1}}
        end
      end)

    Map.merge(counts, %{
      next: if(taken < length(ring), do: last),
      owners_next: owners_next
    })
  end

  defp add(left, right), do: Map.merge(left, right, fn _key, a, b -> a + b end)

  # The guests a revoke could not end, and any other left active under a link
  # that is not. Read with no lock, so each is read again under the lock its
  # end takes: `only: :stray`.
  defp end_strays(actor, most) do
    from(g in NodeGrant,
      join: l in OrgLink,
      on: l.id == g.link_id,
      where: g.status == :active and l.status != :active,
      order_by: g.id,
      limit: ^most
    )
    |> Repo.all()
    |> Enum.reduce(@nothing, fn guest, counts ->
      end_guest = fn ->
        Grants.deactivate_link_guest(actor, guest, "the link is not active", only: :stray)
      end

      case guest_write(:repair, end_guest) do
        {:ok, %NodeGrant{}} ->
          %{counts | ended: counts.ended + 1}

        {:ok, :left} ->
          counts

        {:error, reason} ->
          refused(:sweep, guest.link_id, guest.node_id, reason)
          %{counts | refused: counts.refused + 1}
      end
    end)
  end

  # Answers the last person queued for where there are more, and nil where the
  # pass reached them all. A person's reconcile is unique while it waits, so one
  # that has not run since the last pass is not queued twice.
  defp queue_owners(opts) do
    owners =
      link_places_of_members()
      |> Enum.map(& &1.owner_id)
      |> Enum.uniq()
      |> Enum.sort()
      |> from_after(Keyword.get(opts, :owners_after), & &1)

    turn = Enum.take(owners, Keyword.get(opts, :owners, @owner_batch))
    Enum.each(turn, fn owner_id -> {:ok, _job} = UserGrantWorker.enqueue(owner_id) end)

    if length(turn) < length(owners), do: List.last(turn)
  end

  # `sorted` from just after `cursor` and round to the start.
  defp from_after(sorted, cursor, id) do
    {before, rest} = Enum.split_with(sorted, &(is_binary(cursor) and id.(&1) <= cursor))
    rest ++ before
  end

  @typedoc "A place that is, or was, a link's, of a device whose owner is a live member there."
  @type link_place_of_member :: %{
          network: Network.t(),
          node_id: Ecto.UUID.t(),
          owner_id: Ecto.UUID.t(),
          label: String.t(),
          status: :active | :inactive,
          link_id: Ecto.UUID.t()
        }

  @doc """
  The places that are a link's, active or ended, of a person's device whose
  owner is a live member of the network: the owner's next
  `Sixnet.Overlay.UserGrants.reconcile/1` makes each the device's own. Not one of
  a device that waits for approval there, which no reconcile does
  (`Sixnet.Overlay.DeviceApproval`): it is the link's until it is approved. Nor
  one of a device its person keeps out of the network
  (`Sixnet.Overlay.PlaceAbsence`) or that the network has taken out
  (`Sixnet.Overlay.PlaceStanding`).

  In an open network with a gateway: a reconcile places a device in no other.
  Reads only. In the order of the network's slug, then the device's label.
  """
  @spec link_places_of_members() :: [link_place_of_member()]
  def link_places_of_members do
    waiting =
      from([claim: claim, network: network] in DeviceApproval.waiting(),
        where: claim.node_id == parent_as(:place).node_id,
        where: network.id == parent_as(:place).organization_id
      )

    places =
      from(place in NodeGrant,
        as: :place,
        join: network in assoc(place, :organization),
        as: :network,
        join: node in Node,
        on: node.id == place.node_id and node.status == :active,
        join: claim in NodeClaim,
        as: :claim,
        on:
          claim.node_id == place.node_id and is_nil(claim.ended_at) and
            fragment("? IS NOT DISTINCT FROM ?", claim.tenant_id, network.tenant_id),
        join: membership in Membership,
        on:
          membership.organization_id == network.id and membership.user_id == claim.user_id and
            is_nil(membership.ended_at),
        where: not is_nil(place.link_id) and is_nil(network.closed_at),
        where: not exists(waiting) and not exists(PlaceAbsence.here()),
        where: not exists(PlaceStanding.here(:removed)),
        select: %{
          network: network,
          node_id: place.node_id,
          owner_id: claim.user_id,
          label: place.dns_label,
          status: place.status,
          link_id: place.link_id
        }
      )
      |> Repo.all()

    served =
      for id <- places |> Enum.map(& &1.network.id) |> Enum.uniq(),
          match?({:ok, _gateway}, Grants.gateway_endpoint(id)),
          into: MapSet.new(),
          do: id

    places
    |> Enum.filter(&MapSet.member?(served, &1.network.id))
    # Sorted here and not by the database, whose collation is not this order.
    |> Enum.sort_by(&{&1.network.slug, &1.label, &1.node_id})
  end

  @typedoc """
  What changes hands at the first reconciles and sweeps of the release that has
  the rule. `edges` is what the network's policy opens at the place now, which
  only a `link:` rule can, a device whose claim has lapsed counted as there.
  """
  @type hand_overs :: %{
          to_owners: [
            %{place: link_place_of_member(), from: String.t(), edges: [tuple()] | :unread}
          ],
          to_links: [
            %{network: Network.t(), node_id: Ecto.UUID.t(), label: String.t(), to: String.t()}
          ],
          back_to_owners: [link_place_of_member()],
          unread: [%{link_id: Ecto.UUID.t(), error: String.t()}]
        }

  @doc """
  The places that are not whose they are to be: a link's of a member's device,
  active (`to_owners`) or ended (`back_to_owners`), and a person's own that has
  ended, the person no member, where an active link's export names the device
  (`to_links`). `unread` are the links whose provider's exports could not be
  read. For `Sixnet.Release.link_place_report/0`. Reads only.
  """
  @spec hand_overs() :: hand_overs()
  def hand_overs do
    {active, ended} = Enum.split_with(link_places_of_members(), &(&1.status == :active))
    {unread, to_links} = own_places_for_links()

    %{
      to_owners: Enum.map(active, &with_what_stops/1),
      to_links: to_links,
      back_to_owners: ended,
      unread: unread
    }
  end

  defp with_what_stops(%{network: network, node_id: node_id, link_id: link_id} = place) do
    grant = Repo.get_by!(NodeGrant, node_id: node_id, organization_id: network.id)

    %OrgLink{provider_org: provider} =
      OrgLink |> Repo.get!(link_id) |> Repo.preload(:provider_org)

    {:ok, %Postgrex.INET{address: address}} = Grants.address(grant)

    edges =
      with {:ok, edges} <- Policies.edges_to(network, ["#{:inet.ntoa(address)}/128"]), do: edges

    %{place: place, from: provider.slug, edges: edges}
  end

  # A device two links name is the first's, as it is the sweep's.
  defp own_places_for_links do
    {unread, named} =
      nil
      |> active_links()
      |> Enum.flat_map(fn link ->
        try do
          compute_provider_exports(link.provider_org_id, link.consumer_org.slug)
        rescue
          raised ->
            [error | _rest] = raised |> Exception.message() |> String.split("\n")
            [{:unread, %{link_id: link.id, error: error}}]
        else
          exported -> link |> ended_of_people(Map.keys(exported)) |> Enum.map(&{:named, &1})
        end
      end)
      |> Enum.split_with(&match?({:unread, _link}, &1))

    places =
      named
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq_by(&{&1.network.id, &1.node_id})
      |> Enum.sort_by(&{&1.network.slug, &1.label, &1.node_id})

    {Enum.map(unread, &elem(&1, 1)), places}
  end

  # Of these nodes, the people's whose own place in the link's consumer has
  # ended, not by a decision, and who are no members there. Not one its
  # person keeps out.
  defp ended_of_people(%OrgLink{consumer_org: consumer, provider_org: provider}, node_ids) do
    node_ids =
      (node_ids -- of_members(consumer.id, node_ids)) --
        PlaceAbsence.node_ids(consumer.id, node_ids)

    from(claim in NodeClaims.live_in(consumer.id),
      join: place in NodeGrant,
      on: place.node_id == claim.node_id and place.organization_id == ^consumer.id,
      where: claim.node_id in ^node_ids and not is_nil(claim.user_id),
      where: is_nil(place.link_id) and place.status == :inactive,
      select: place
    )
    |> Repo.all()
    |> Enum.reject(&UserGrants.taken_out?(&1.node_id, consumer.id, &1))
    |> Enum.map(fn %NodeGrant{node_id: node_id, dns_label: label} ->
      %{network: consumer, node_id: node_id, label: label, to: provider.slug}
    end)
  end

  @doc """
  Makes the places of a person's devices in `consumer`, which the caller has
  just ended because the person is no member there any more, the places of the
  links whose exports name the devices. A device that none names has no place
  there.

  In the caller's transaction, `Sixnet.Overlay.UserGrants.reconcile_locked/2`'s,
  so there is no moment between the two in which such a device is not there. The
  caller holds the person's lock and every organization's lock that takes, the
  consumer's among them, and `Sixnet.Overlay.Grants` asks for the consumer's
  again. The links and the exports are read with no lock: a policy, a tag or a
  link that changes meanwhile syncs or ends its own guests after it commits.

  The exports are read once for all the devices, in six queries however many
  links there are, and of these devices alone: the time does not go with the
  nodes of the providers. A device goes to the first link that names it, in the
  order of the links' ids.

  A provider whose policy cannot be compiled is logged and passed over: the
  person has left the consumer whatever another organization's policy says. A
  device left with no place by that is logged as well, and `sweep/2` gives it
  one once the policy can be. An error of the database's is raised, and ends the
  caller's transaction.
  """
  @spec take_over(term(), [Ecto.UUID.t()], Network.t(), Ecto.UUID.t()) :: :ok | {:error, term()}
  def take_over(_actor, _node_ids, %Network{closed_at: closed}, _owner_id)
      when not is_nil(closed),
      do: :ok

  def take_over(actor, node_ids, %Network{} = consumer, owner_id) do
    {exports, unread} = consumer |> links_naming(node_ids) |> exports_of(consumer.slug, node_ids)

    Enum.reduce_while(node_ids, :ok, fn node_id, :ok ->
      case take_first(actor, node_id, consumer, owner_id, exports) do
        {:ok, :none} ->
          if unread != [], do: log_waiting(node_id, consumer)
          {:cont, :ok}

        {:ok, _taken_or_not_a_links} ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  # The active links into the consumer from an open provider in which one of the
  # devices has a place. Whether it is a place an export can name is
  # `own_places/2`'s to ask.
  defp links_naming(%Network{id: consumer_id}, node_ids) do
    placed =
      from(place in NodeGrant,
        where: place.node_id in ^node_ids and place.status == :active,
        select: place.organization_id
      )

    from(link in OrgLink,
      join: provider in assoc(link, :provider_org),
      where: link.consumer_org_id == ^consumer_id and link.status == :active,
      where: link.provider_org_id in subquery(placed) and is_nil(provider.closed_at),
      order_by: link.id,
      preload: [provider_org: provider]
    )
    |> Repo.all()
  end

  defp take_first(actor, node_id, consumer, owner_id, exports) do
    Enum.reduce_while(exports, {:ok, :none}, fn {link, exported}, none ->
      with %{^node_id => %{source_label: source_label}} <- exported,
           name = {source_label, link.provider_org.slug},
           {:ok, taken} <-
             Grants.ensure_link_guest_in_transaction(
               actor,
               node_id,
               consumer,
               {link.id, name},
               owner_id
             ) do
        {:halt, {:ok, taken}}
      else
        %{} -> {:cont, none}
        {:error, reason} when reason in [:link_not_active, :node_not_active] -> {:cont, none}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # What each link exports of these devices, and the links whose provider's
  # policy could not be compiled. Everything is read before anything is
  # compiled, so no error of the database's is caught here.
  defp exports_of([], _consumer_slug, _node_ids), do: {[], []}

  defp exports_of(links, consumer_slug, node_ids) do
    facts = links |> Enum.map(& &1.provider_org_id) |> facts_about(node_ids)

    Enum.reduce(Enum.reverse(links), {[], []}, fn link, {exports, unread} ->
      %{policy: policy} = facts = Map.fetch!(facts, link.provider_org_id)

      try do
        policy |> Compiler.compile_exports(consumer_slug, facts) |> Map.take(node_ids)
      rescue
        raised ->
          Logger.error(
            "link=#{link.id}: the provider's exports could not be read " <>
              "(#{inspect(raised.__struct__)})"
          )

          {exports, [link.id | unread]}
      else
        exported -> {[{link, exported} | exports], unread}
      end
    end)
  end

  defp log_waiting(node_id, %Network{id: consumer_id}) do
    Logger.error(
      "node=#{node_id} network=#{consumer_id}: the device's owner left the network, and it " <>
        "has no place there until the links' sweep can read the exports that could not be read"
    )
  end

  # What `compute_provider_exports/2` reads, for several providers at once and
  # for these devices alone.
  #
  # An export names a device by facts of the device's own, with one exception: a
  # bare name is a person's handle where one of that handle has a device in the
  # provider, and a device's name only otherwise. So the devices of people whose
  # handle is the name of one of these are read as well.
  defp facts_about(provider_ids, node_ids) do
    devices = own_places(provider_ids, dynamic([place], place.node_id in ^node_ids))
    names = devices |> Enum.map(fn {place, _claim} -> place.dns_label end) |> Enum.uniq()

    namesakes =
      own_places(
        provider_ids,
        dynamic(
          [user: user],
          fragment("lower(?)", user.handle) in ^names and is_nil(user.removed_at)
        )
      )

    places =
      (devices ++ namesakes)
      |> Enum.uniq_by(fn {place, _claim} -> place.id end)
      |> Enum.group_by(fn {place, _claim} -> place.organization_id end)

    services =
      from(service in NodeService,
        where: service.organization_id in ^provider_ids and service.node_id in ^node_ids,
        where: ^NodeService.read_by_policy()
      )
      |> Repo.all()
      |> Enum.group_by(& &1.organization_id)

    policies =
      from(policy in NetworkPolicy,
        where: policy.organization_id in ^provider_ids,
        select: {policy.organization_id, policy.parsed_policy}
      )
      |> Repo.all()
      |> Map.new()

    platform_machines = Policies.platform_machines(provider_ids)

    Map.new(provider_ids, fn id ->
      here = Map.get(places, id, [])

      {id,
       %{
         policy: policies[id],
         grants: Enum.map(here, &elem(&1, 0)),
         claims: Map.new(here, fn {place, claim} -> {place.node_id, claim} end),
         services: Map.get(services, id, []),
         platform_machines: Map.fetch!(platform_machines, id)
       }}
    end)
  end

  # The active places of devices' own in these organizations, each with the
  # claim its organization's tenant has on the device
  # (`Sixnet.Overlay.Policies.claims_with_handles/1`).
  defp own_places(org_ids, which) do
    from(place in NodeGrant,
      join: network in assoc(place, :organization),
      left_join: claim in NodeClaim,
      on:
        claim.node_id == place.node_id and is_nil(claim.ended_at) and
          fragment("? IS NOT DISTINCT FROM ?", claim.tenant_id, network.tenant_id),
      left_join: user in Subject,
      as: :user,
      on: user.id == claim.user_id,
      where: place.organization_id in ^org_ids,
      where: place.status == :active and is_nil(place.link_id),
      where: ^which,
      preload: [organization: network],
      select: {place, %{user_id: claim.user_id, handle: user.handle}}
    )
    |> Repo.all()
  end

  # One guest's write. In the sweep it is a transaction of its own, so
  # whatever it raises has left nothing half written and is that guest's
  # refusal, to be counted and passed over like one that was answered. A
  # sync's is left to raise to the writer that called it, as it always has.
  defp guest_write(:repair, write) do
    write.()
  rescue
    raised -> {:error, raised}
  end

  defp guest_write(_sync, write), do: write.()

  # One link's turn in the sweep. Whatever is raised here is not a guest's
  # write, which `guest_write/2` has already answered for: it is the link's
  # exports or its guests that could not be read. The link is counted as
  # taken, so the pass and the ring both move past it.
  defp repair(actor, %OrgLink{} = link) do
    reconcile(actor, link, :repair)
  rescue
    raised ->
      Logger.error(
        "link sweep: link=#{link.id} could not be reconciled: " <> Grants.refusal_kind(raised)
      )

      %{@nothing | links: 1, failed: 1}
  end

  # The active links between two open organizations, in the order of their
  # ids from just after `cursor` and round to the start.
  defp active_links(cursor) do
    from(l in OrgLink,
      join: p in assoc(l, :provider_org),
      join: c in assoc(l, :consumer_org),
      where: l.status == :active and is_nil(p.closed_at) and is_nil(c.closed_at),
      order_by: l.id,
      preload: [provider_org: p, consumer_org: c]
    )
    |> Repo.all()
    |> from_after(cursor, & &1.id)
  end

  # `:sync` asks every exported node for its guest and always renders, for a
  # writer that has just changed the exports. `:guests` asks them all too and
  # renders nothing, for the writer that queued both ends with its change.
  # `:repair` asks only the nodes a read says have none and renders only what it
  # changed, for the sweep.
  defp reconcile(actor, %OrgLink{status: :active} = link, mode) do
    link = Repo.preload(link, [:provider_org, :consumer_org])
    provider = link.provider_org
    consumer = link.consumer_org

    if Network.closed?(provider) or Network.closed?(consumer) do
      @nothing
    else
      exported = compute_provider_exports(provider.id, consumer.slug)
      guests = active_guests(link)

      # Not those in the consumer in their own right, or to be, nor those their
      # person keeps out of it or it has taken out. The writer asks this again
      # under its locks; here it saves asking the writer.
      node_ids = Map.keys(exported)

      theirs =
        exported
        |> Map.drop(of_members(consumer.id, node_ids))
        |> Map.drop(PlaceAbsence.node_ids(consumer.id, node_ids))
        |> Map.drop(PlaceStanding.removed(consumer.id, node_ids))

      wanted =
        case mode do
          :repair -> Map.drop(theirs, placed(link, Map.keys(theirs)))
          _sync -> theirs
        end

      made =
        for {node_id, %{source_label: source_label}} <- wanted do
          name = {source_label, provider.slug}
          make = fn -> Grants.ensure_link_guest(actor, node_id, consumer, link.id, name) end
          {node_id, guest_write(mode, make)}
        end

      # Deactivate any guest grants no longer exported. They were read with
      # no lock, so each is read again under the lock its end takes.
      ended =
        for guest <- guests, not is_map_key(exported, guest.node_id) do
          end_guest = fn ->
            Grants.deactivate_link_guest(actor, guest, "export removed", only: :under_link)
          end

          {guest.node_id, guest_write(mode, end_guest)}
        end

      changed = for {node_id, {:ok, %NodeGrant{}}} <- made ++ ended, do: node_id

      # Re-render consumer org nodes + all touched provider nodes so export ip
      # ceiling updates propagate immediately.
      if mode == :sync or (mode == :repair and changed != []) do
        AfterCommit.transact(fn ->
          {:ok, _} = RenderWorker.enqueue_organization(consumer.id)
          touched = if(mode == :sync, do: exported, else: wanted)
          {:ok, _} = RenderWorker.enqueue(Map.keys(touched) ++ Enum.map(ended, &elem(&1, 0)))
          {:ok, :ok}
        end)
      end

      refusals =
        for {node_id, {:error, reason}} <- made ++ ended, reason != :link_not_active do
          refused(if(mode == :repair, do: :sweep, else: :sync), link.id, node_id, reason)
        end

      %{
        links: 1,
        # A sync asks for guests that are already there; only a repair's are new,
        # or newly named.
        made: if(mode == :repair, do: count_ok(made), else: 0),
        ended: count_ok(ended),
        refused: length(refusals),
        failed: 0
      }
    end
  end

  defp reconcile(_actor, %OrgLink{}, _mode), do: @nothing

  defp count_ok(results), do: Enum.count(results, &match?({_node_id, {:ok, %NodeGrant{}}}, &1))

  # Of these nodes, the devices of people who are live members of the network.
  defp of_members(network_id, node_ids) do
    from(claim in NodeClaims.live_in(network_id),
      join: membership in Membership,
      on:
        membership.organization_id == ^network_id and membership.user_id == claim.user_id and
          is_nil(membership.ended_at),
      where: claim.node_id in ^node_ids,
      select: claim.node_id
    )
    |> Repo.all()
  end

  # The exported nodes that need nothing made in the consumer: one with an
  # active place of its own there, which a guest never replaces; one whose own
  # there has ended, where it is a machine's or a decision ended it; one
  # whose guest is active under this link and named for its provider; and one
  # whose guest is active under another link that is itself active, which is
  # left to that link.
  #
  # The writer answers each of them the same way again under its locks. They are
  # left out here so that the sweep does not ask it for them each minute.
  defp placed(%OrgLink{id: link_id, consumer_org_id: consumer_id} = link, node_ids) do
    from(g in NodeGrant,
      left_join: l in OrgLink,
      on: l.id == g.link_id,
      left_join: claim in subquery(NodeClaims.live_in(consumer_id)),
      on: claim.node_id == g.node_id,
      where: g.organization_id == ^consumer_id and g.node_id in ^node_ids,
      where:
        is_nil(g.link_id) or
          (g.status == :active and (g.link_id == ^link_id or l.status == :active)),
      select: {g, claim.user_id}
    )
    |> Repo.all()
    |> Enum.filter(fn
      {%NodeGrant{link_id: nil, status: :inactive} = own, owner_id} ->
        is_nil(owner_id) or UserGrants.taken_out?(own.node_id, consumer_id, own)

      {%NodeGrant{link_id: ^link_id} = guest, _owner_id} ->
        NodeGrant.named_for?(guest, link.provider_org.slug)

      _active ->
        true
    end)
    |> Enum.map(fn {place, _owner_id} -> place.node_id end)
  end

  defp refused(source, link_id, node_id, reason) do
    Logger.error(
      "a link guest's write was refused (#{source}): link=#{link_id} node=#{node_id} " <>
        "reason=#{Grants.refusal_kind(reason)}"
    )

    :telemetry.execute(@refused, %{count: 1}, %{
      source: source,
      link_id: link_id,
      node_id: node_id,
      reason: reason
    })
  end

  @doc """
  Deactivates any active link-guest grants for `node_id` that originated from
  `provider_org_id` (called when `node_id` loses its grant in `provider_org_id`).
  """
  @spec deactivate_node_exports(term(), Ecto.UUID.t(), Ecto.UUID.t(), ended_with: Ecto.UUID.t()) ::
          :ok
  def deactivate_node_exports(actor, node_id, provider_org_id, opts \\ []) do
    guests =
      from(g in NodeGrant,
        join: l in OrgLink,
        on: l.id == g.link_id,
        where:
          g.node_id == ^node_id and g.status == :active and l.provider_org_id == ^provider_org_id
      )
      |> Repo.all()

    # Read with no lock, so each is read again under the lock its end takes: a
    # place that is the device's own by then is not the link's to end.
    Enum.each(guests, fn guest ->
      opts = [only: :under_link] ++ opts
      Grants.deactivate_link_guest(actor, guest, "provider node deactivated", opts)
    end)

    :ok
  end

  @doc """
  Loads the active incoming-link context for `consumer_org_id`:
    * `:links_by_id` — `%{link_id => %{provider_slug: slug, provider_org_id: id}}`
    * `:link_ceilings` — `%{{link_id, node_id} => [{proto, {first, last}}]}`
    * `:provider_slugs` — `MapSet` of active provider org slugs
  """
  @spec consumer_link_context(Ecto.UUID.t()) :: %{
          links_by_id: map(),
          link_ceilings: map(),
          provider_slugs: MapSet.t(String.t())
        }
  def consumer_link_context(consumer_org_id) when is_binary(consumer_org_id) do
    links =
      from(l in OrgLink,
        join: p in assoc(l, :provider_org),
        join: c in assoc(l, :consumer_org),
        where:
          l.consumer_org_id == ^consumer_org_id and l.status == :active and
            is_nil(p.closed_at) and is_nil(c.closed_at),
        preload: [provider_org: p, consumer_org: c]
      )
      |> Repo.all()

    links_by_id =
      Map.new(links, fn l ->
        {l.id, %{provider_slug: l.provider_org.slug, provider_org_id: l.provider_org_id}}
      end)

    link_ceilings =
      Enum.reduce(links, %{}, fn link, acc ->
        exports = compute_provider_exports(link.provider_org_id, link.consumer_org.slug)

        Enum.reduce(exports, acc, fn {node_id, %{caps: caps}}, map ->
          Map.put(map, {link.id, node_id}, caps)
        end)
      end)

    provider_slugs = MapSet.new(links, & &1.provider_org.slug)

    %{
      links_by_id: links_by_id,
      link_ceilings: link_ceilings,
      provider_slugs: provider_slugs
    }
  end

  @doc """
  Queues a render of every node that holds a place in an open organization
  `provider_org_id` exports to over an active link, in the caller's
  transaction.

  For what changes what every such node is given and is in no ledger of
  theirs, so that nothing else would find them owed a render: the provider's
  policy (`Sixnet.Overlay.Policies.set/4`), whose exports say which ports they
  reach, and its close and its reopen (`Sixnet.Overlay.Roster`). A render of a
  consumer's node reads the links whose two ends are open
  (`consumer_link_context/1`): after the close it leaves the provider's
  nodes out of the consumer's paths and names, and after the reopen it
  brings them back.

  The nodes are the consumer's own, and whatever else holds a place there:
  its gateway, and the hosts other providers export to it. A provider with
  no active link, or whose consumers are all closed, queues nothing.

  `opts` are `Sixnet.Overlay.RenderWorker.enqueue/3`'s.
  """
  @spec enqueue_consumers(Ecto.UUID.t()) :: {:ok, [Oban.Job.t()]}
  @spec enqueue_consumers(Ecto.UUID.t(), priority: 0..9) :: {:ok, [Oban.Job.t()]}
  def enqueue_consumers(provider_org_id, opts \\ []) when is_binary(provider_org_id) do
    from(g in NodeGrant,
      join: l in OrgLink,
      on: l.consumer_org_id == g.organization_id,
      join: c in assoc(l, :consumer_org),
      where: l.provider_org_id == ^provider_org_id and l.status == :active,
      where: is_nil(c.closed_at) and g.status == :active,
      distinct: true,
      select: g.node_id
    )
    |> Repo.all()
    |> RenderWorker.enqueue(Oban, opts)
  end

  @doc "Consumer org slugs that currently have an active outgoing link from `provider_org_id`."
  @spec active_export_slugs(Ecto.UUID.t()) :: MapSet.t(String.t())
  def active_export_slugs(provider_org_id) when is_binary(provider_org_id) do
    from(l in OrgLink,
      join: c in assoc(l, :consumer_org),
      where:
        l.provider_org_id == ^provider_org_id and l.status == :active and is_nil(c.closed_at),
      select: c.slug
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @typedoc """
  A service that stands on a device in an organization the device is in by a
  link, and the paths to it that have not ended. `selected_exit?`: whether it
  is the relay that organization's exit is set to.
  """
  @type guest_service :: %{
          network: Network.t(),
          provider_slug: String.t() | nil,
          node_id: Ecto.UUID.t(),
          label: String.t(),
          place: :active | :inactive,
          service_id: Ecto.UUID.t(),
          kind: String.t(),
          port: pos_integer(),
          status: :declared | :approved,
          selected_exit?: boolean(),
          paths: [guest_path()]
        }

  @typedoc "One path to such a service. `open?`: whether it drew an edge before the rule."
  @type guest_path :: %{
          basis: atom(),
          grantee_node_id: Ecto.UUID.t(),
          grantee_label: String.t(),
          expires_at: DateTime.t() | nil,
          open?: boolean()
        }

  @doc """
  Every service that is not removed on a device in an organization where the
  device's place is by a link, with the paths to it that are not ended. It
  writes nothing.

  A device that is there by a link takes no service there
  (`Sixnet.Overlay.Render`, "A device that is there by a link takes no
  service"), so none of these renders: this is what was written before the
  doors refused it. For `Sixnet.Release.link_guest_services_report/0`.

  A path is `open?` where releases before the rule could draw an edge for it:
  the service approved, the device's place and the grantee's active, and the
  path not lapsed at `now`. Those are the edges the first render under the
  rule takes away. It reads those four facts and no others, so it is the most
  that goes and may be more than was drawn: no edge was drawn, for one, where
  a tenant's claim on the node at either end has lapsed, or while the
  organization has no gateway.

  A relay the organization's exit is set to is `selected_exit?`
  (`Sixnet.Overlay.EgressSelection`): no node leaves through it from the
  first render under the rule, and the selection stays as it was made until
  the organization selects another relay or clears it.

  In the order of the organization's slug, then the device's label there, then
  the port; a service's paths by basis, then the grantee's label.
  """
  @spec guest_services(DateTime.t()) :: [guest_service()]
  def guest_services(now \\ DateTime.utc_now()) do
    services =
      from(service in NodeService,
        join: place in NodeGrant,
        on:
          place.node_id == service.node_id and
            place.organization_id == service.organization_id,
        join: network in assoc(place, :organization),
        left_join: link in OrgLink,
        on: link.id == place.link_id,
        left_join: provider in assoc(link, :provider_org),
        left_join: exit in OrgEgress,
        on:
          exit.organization_id == service.organization_id and
            exit.selected_service_id == service.id,
        where: not is_nil(place.link_id) and service.status != :removed,
        select: %{
          network: network,
          provider_slug: provider.slug,
          node_id: service.node_id,
          label: place.dns_label,
          place: place.status,
          service_id: service.id,
          kind: service.kind,
          port: service.port,
          status: service.status,
          selected_exit?: not is_nil(exit.organization_id)
        }
      )
      |> Repo.all()
      # Sorted here and not by the database, whose collation is not this order.
      |> Enum.sort_by(&{&1.network.slug, &1.label, &1.port, &1.service_id})

    paths =
      from(reach in ReachGrant,
        join: grantee in NodeGrant,
        on:
          grantee.node_id == reach.grantee_node_id and
            grantee.organization_id == reach.organization_id,
        where: reach.service_id in ^Enum.map(services, & &1.service_id),
        where: reach.status == :active,
        select:
          {reach.service_id,
           %{
             id: reach.id,
             basis: reach.basis,
             grantee_node_id: reach.grantee_node_id,
             grantee_label: grantee.dns_label,
             expires_at: reach.expires_at,
             grantee_place: grantee.status
           }}
      )
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    for service <- services do
      paths =
        for path <-
              paths
              |> Map.get(service.service_id, [])
              |> Enum.sort_by(&{to_string(&1.basis), &1.grantee_label, &1.id}) do
          open? =
            service.status == :approved and service.place == :active and
              path.grantee_place == :active and not lapsed?(path, now)

          path |> Map.drop([:grantee_place, :id]) |> Map.put(:open?, open?)
        end

      service |> Map.put(:kind, to_string(service.kind)) |> Map.put(:paths, paths)
    end
  end

  @typedoc """
  A path that has not ended, held by a device in an organization the device is
  in by a link, to a service on a device whose place there is its own.
  `open?`: whether it drew an edge before the rule.
  """
  @type guest_held_path :: %{
          network: Network.t(),
          provider_slug: String.t() | nil,
          node_id: Ecto.UUID.t(),
          label: String.t(),
          place: :active | :inactive,
          path_id: Ecto.UUID.t(),
          basis: atom(),
          basis_ref: Ecto.UUID.t() | nil,
          expires_at: DateTime.t() | nil,
          service_id: Ecto.UUID.t(),
          kind: String.t(),
          port: pos_integer(),
          host_node_id: Ecto.UUID.t(),
          host_label: String.t(),
          open?: boolean()
        }

  @doc """
  Every path that is not ended and is held by a device in an organization
  where the device's place is by a link. It writes nothing.

  Such a device is given no path there (`Sixnet.Overlay.Render`, "A device
  that is there by a link takes no service"), so none of these renders: this
  is what was written before the writers refused it. For
  `Sixnet.Release.link_guest_services_report/0`.

  A path to a service that is itself on a device there by a link is left out:
  `guest_services/1` lists it under that service.

  A path is `open?` where releases before the rule could draw an edge for it:
  the service approved, both places active and the path not lapsed at `now`.
  It is the most that goes, as in `guest_services/1`.

  In the order of the organization's slug, then the device's label there, then
  the basis, the host's label and the port.
  """
  @spec guest_held_paths(DateTime.t()) :: [guest_held_path()]
  def guest_held_paths(now \\ DateTime.utc_now()) do
    from(reach in ReachGrant,
      join: place in NodeGrant,
      on:
        place.node_id == reach.grantee_node_id and
          place.organization_id == reach.organization_id,
      join: service in NodeService,
      on: service.id == reach.service_id,
      join: host in NodeGrant,
      on: host.node_id == service.node_id and host.organization_id == service.organization_id,
      join: network in assoc(place, :organization),
      left_join: link in OrgLink,
      on: link.id == place.link_id,
      left_join: provider in assoc(link, :provider_org),
      where: reach.status == :active,
      where: not is_nil(place.link_id) and is_nil(host.link_id),
      select: %{
        path_id: reach.id,
        network: network,
        provider_slug: provider.slug,
        node_id: place.node_id,
        label: place.dns_label,
        place: place.status,
        basis: reach.basis,
        basis_ref: reach.basis_ref,
        expires_at: reach.expires_at,
        service_id: service.id,
        kind: service.kind,
        port: service.port,
        status: service.status,
        host_node_id: host.node_id,
        host_label: host.dns_label,
        host_place: host.status
      }
    )
    |> Repo.all()
    # Sorted here and not by the database, whose collation is not this order.
    |> Enum.sort_by(
      &{&1.network.slug, &1.label, &1.node_id, to_string(&1.basis), &1.host_label, &1.port,
       &1.path_id}
    )
    |> Enum.map(fn path ->
      open? =
        path.status == :approved and path.place == :active and path.host_place == :active and
          not lapsed?(path, now)

      path
      |> Map.drop([:status, :host_place])
      |> Map.put(:kind, to_string(path.kind))
      |> Map.put(:open?, open?)
    end)
  end

  # The renderer's own clock on a path: one with no expiry stands only on a
  # basis that needs none.
  defp lapsed?(%{expires_at: nil, basis: basis}, _now),
    do: basis not in ReachGrant.unbounded_bases()

  defp lapsed?(%{expires_at: %DateTime{} = expires_at}, now),
    do: DateTime.compare(expires_at, now) != :gt

  defp compute_provider_exports(provider_org_id, consumer_slug) do
    case Repo.get_by(NetworkPolicy, organization_id: provider_org_id) do
      %NetworkPolicy{parsed_policy: %{} = parsed} ->
        grants =
          NodeGrant
          |> where(
            [g],
            g.organization_id == ^provider_org_id and g.status == :active and is_nil(g.link_id)
          )
          |> preload(:organization)
          |> Repo.all()

        services =
          NodeService
          |> where([s], s.organization_id == ^provider_org_id)
          |> where(^NodeService.read_by_policy())
          |> Repo.all()

        claims = Policies.claims_with_handles(provider_org_id)

        Compiler.compile_exports(parsed, consumer_slug, %{
          grants: grants,
          services: services,
          claims: claims,
          platform_machines: Policies.platform_machines_of(provider_org_id)
        })

      _none ->
        %{}
    end
  end

  defp token_hash(token), do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
end
