defmodule Sixnet.Overlay.UserGrants do
  @moduledoc """
  The organizations a person's node belongs in, and the reconciliation that
  keeps its grants there.

  A person's node holds a grant wherever the person does — every live
  membership — less the platform organization, which every staff member
  belongs to and which is the gateway operator's own, never a tenant a laptop
  is addressed in. An organization with no placed gateway is left out too,
  because `Sixnet.Overlay.RenderWorker` renders no World for a node until
  every organization it is granted in has one, so a single gateway-less
  membership would strand the node everywhere. `reconcile/1` closes that gap
  rather than leaving it standing: for a person with a node, it places the
  platform's gateway first wherever they belong and there is none. `organizations_for/1` is the
  set, in organization prefix order — `Sixnet.Overlay.RenderWorker`'s order,
  whose first is the node's home — so the organization a person's machine
  enrolls through is the one its rendered config pins.

  `reconcile/1` is a reconciliation rather than a reaction to one change, so
  any run converges whatever it missed, in three steps:

    * it **places** the platform's gateway, through
      `Sixnet.Overlay.Platform.place_gateway/3`, in every organization the
      person belongs to that has none — skipped for a person with no active
      node, so an organization's `/80` and gateway arrive with its first
      machine and not with a signup, and on an installation whose platform has
      no gateway yet. A placement that is refused is logged and that
      organization left as it was; a gateway standing on another node is the
      operator's to swap, so placement asks only of an organization with no
      gateway at all.
    * it **ensures** a grant in every organization of `organizations_for/1`
      that lacks an active one. A grant that reconciliation itself ended
      (its last `deactivated` says "membership ended") is reactivated, see
      `Sixnet.Overlay.Grants.ensure_in_transaction/4`; a grant an admin ended,
      through `Sixnet.Overlay.deactivate_address/3` or `end_place/4`, stands
      and is left alone, by a link as well (`ended_by_an_administrator?/1`),
      until `put_place/4` brings it back.
    * it **ends** the active grants in organizations where the person has no
      live membership at all, as "membership ended". Only in organizations of
      the person's own tenant: their device may be another tenant's as well
      (`Sixnet.Overlay.NodeClaims`), and is not theirs to take out of that one.
      With no membership left the tenant's claim on the device ends. A membership the close
      of its organization ended counts as held here: a close ends no grant
      and revokes no node, so a reopen finds them whole (see
      `Sixnet.Accounts.Subjects.closed_with_organization_ids/1`). A live membership whose
      organization has no gateway right now keeps its grant: ending it would
      withdraw the reach grants an admin made there for good, while an active
      grant there only delays the World until the gateway returns.

  ## A network that asks for approval

  A membership alone gives a device no place in one
  (`Sixnet.Overlay.DeviceApproval`): there the second step, and
  `ensure_member_grant/4`, make none and bring none back, and the device waits
  for `put_place/4`. What it has already it keeps, and the third step ends it as
  in any other.

  ## A device its person keeps out

  A person may keep a device of theirs out of a network they are, or will be, a
  member of (`Sixnet.Overlay.PlaceAbsence`, `keep_out/4`). None of the above, and
  no `put_place/4`, gives it a place there until they end that
  (`end_absence/4`). What the network decides about the device meanwhile, or has
  decided, is kept apart from that (`Sixnet.Overlay.PlaceStanding`): the second
  step, `put_place/4` and `end_place/4` write down the place it would have, and an
  end of the membership that it has none any more. Once the absence is over the
  second step gives the device the place that is written down, if there is one.

  ## A place that is a link's

  A device may also be in an organization because another exports it there
  over a link (`NodeGrant.link_id`, `Sixnet.Overlay.OrgLinks`). It has one
  place there, and a membership outranks a link:

    * where the person is a live member, the second step makes a link's place
      their own, active or ended, and `ensure_member_grant/4` does the same.
      `Sixnet.Overlay.Grants` ("A place is its device's own or a link's") says
      what that takes with it.
    * where the person is no member, a link's place is left as it is. That is
      where an exported device ordinarily is.
    * where the third step ends the person's own place, the place becomes the
      link's in the same transaction if an active link's export names the
      device (`Sixnet.Overlay.OrgLinks.take_over/4`). All the places that end,
      of all the person's devices, are ended first: a device that has left the
      provider too is exported by it no longer, and the exports are read once.

  Ending the device's own place in the provider still ends the places the
  provider's links gave it (`Sixnet.Overlay.Grants.deactivate/3`), and a
  person's last membership ending still lets the device go, with every place
  it holds in the tenant.

  Idempotent; a second run answers `{:ok, %{ensured: [], ended: []}}`.

  Run by `Sixnet.Overlay.UserGrantWorker`, enqueued in the same transaction
  by every membership added or ended (`Sixnet.Overlay.Roster`) and by the
  registration of a person's device (`Sixnet.Overlay.EnrollmentFlow`). The
  second is what reaches the organizations the person joined before they had a
  device, whose gateways nothing had placed.

  A registration also queues a `Sixnet.Overlay.GrantWorker` for each
  organization that already has a gateway, and that job may run long after the
  membership it was queued for has ended. `ensure_member_grant/4` is what it
  calls for a person's node: the membership is read again under the same lock
  `reconcile/1` and a removal take, so the two cannot disagree.

  The actor is `Principal.system(source: :overlay_membership)`: no person
  decided this — the membership did, with the node. A grant's is bound to the organization the
  grant is in; a placement's to the platform organization, whose authority
  placement is. Both are cascades in `Sixnet.Overlay`'s sense and are gated
  nowhere: `Sixnet.Overlay.place_gateway/3`'s `:overlay_platform_manage`
  rule is a role rule, and a system principal holds no role.
  """

  import Ecto.Query

  alias Sixnet.Subjects
  alias Sixnet.Overlay.Network
  alias Sixnet.Actor
  alias Sixnet.Subjects.Subject
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Overlay.PlaceDecision
  alias Sixnet.Overlay.PlaceStanding
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.NodeSubject
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  require Logger

  # The reason reconciliation ends a grant with, and the mark by which it
  # knows a grant is its own to bring back.
  @membership_ended "membership ended"

  # The reason `keep_out/4` gives. The place is its person's to have back, by
  # `end_absence/4`, and until then the absence is what keeps it ended. A release
  # from before there were absences takes it for an admin's end.
  @kept_out "kept out by its person"

  # The reason `end_place/4` gives. Neither of the two above, which would have
  # the next reconciliation bring the place back.
  @removed "removed from the network"

  @type outcome :: %{ensured: [NodeGrant.t()], ended: [NodeGrant.t()]}

  @doc """
  The organizations the person's node is granted in, in organization prefix
  order: the order the renderer lists a node's grants in, so the first is the
  node's home.
  """
  @spec organizations_for(Subject.t()) :: [Network.ref()]
  def organizations_for(%Subject{kind: "user"} = user) do
    platform = Network.platform_id()

    user
    |> Subjects.networks_of()
    |> Enum.reject(&(&1.id == platform))
    |> Enum.filter(&match?({:ok, _gateway}, Grants.gateway_endpoint(&1.id)))
    # Re-read after the gateway check: the structs above were read before it,
    # and an organization whose first gateway was placed in between carries a
    # stale nil prefix.
    |> Enum.map(&Repo.reload!/1)
    |> Enum.sort_by(&prefix_index/1)
  end

  # Every organization here has a gateway, which holds a grant, which needs a
  # prefix: the index is always there to read.
  defp prefix_index(%{overlay_prefix: prefix}) do
    {:ok, index} = Prefix.index_of(prefix)
    index
  end

  @doc """
  Places the platform's gateway where the person belongs and none stands — if
  they have an active node at all — then makes the person's grants match their
  memberships, as the moduledoc says.

  Returns what changed in the person's grants; a placement is not among them.
  A person with no active node, or none of whose grants is out of step, is
  `{:ok, %{ensured: [], ended: []}}`.

  Placement runs first and outside the transaction below:
  `Sixnet.Overlay.Platform` writes its three facts as three transactions in
  lock order on purpose, and folding them into one would invert that order. A
  placement that fails — another node's gateway landed in between, the gateway
  node holds a deactivated grant there that `Platform` will not reuse, the
  gateway node is revoked — is a warning in the log and leaves that
  organization as it was, out of the person's grants until an operator places
  a gateway; the person's other organizations are granted all the same, and
  the next run tries again. A refusal after which a gateway does stand is
  another member's run placing it at the same moment, and is only a debug
  line. Nothing about one organization's gateway may stop
  a person's grants from following their memberships everywhere else.

  The grants are one transaction under the person's advisory lock, taken
  before the memberships are read: two runs for one person — a membership
  written while a run is already executing queues a second — would otherwise
  read the memberships at different moments and undo each other, one ending a
  grant the other had just ensured. Nothing else takes this lock, and the grant
  writers' organization locks are taken inside it, so there is one lock
  order. A writer that answers `:obsolete` has nothing to place there and wrote
  nothing, and the run goes on. The first refusal of any other kind rolls the
  run back as `{:error, reason}`, and the next run does it all again; it is
  idempotent.

  The same lock is taken, and let go, before the nodes are read for the
  placement. `Sixnet.Overlay.UserGrantWorker` is unique per person, so a
  device registering while a run is starting may find that run's job still
  queued and add none of its own. A registration holds this lock until it
  commits, so a run that has waited for it sees the device.
  """
  @spec reconcile(Ecto.UUID.t()) :: {:ok, outcome()} | {:error, term()}
  def reconcile(user_id) do
    user = Repo.get!(Subject, user_id)

    # Read here only to ask whether the person has a node at all; the locked
    # step below reads them again under the lock, as it always has.
    with {:ok, nodes} <- admitted_nodes(user_id) do
      place_gateways(user, nodes, Platform.gateway_node())

      Nodes.with_fresh_orgs(fn ->
        AfterCommit.transact(fn ->
          with :ok <- lock(user_id),
               {:ok, locked} <- lock_organizations(user_id) do
            reconcile_locked(user, locked)
          end
        end)
      end)
    end
  end

  defp admitted_nodes(user_id) do
    AfterCommit.transact(fn ->
      with :ok <- lock(user_id), do: {:ok, Nodes.active_for_user(user_id)}
    end)
  end

  @doc """
  Gives a person's node its place in one organization, if the person is a
  live member of it at that moment.

  For a grant decided earlier than it is made. The person's lock is taken
  before the membership is read and held until the grant commits, and a
  removal takes it too: a membership that ended first gives no grant, and one
  that ends after finds the grant and ends it.

  `{:error, :obsolete}` when there is nothing to grant: no live membership, a
  node no longer active, a device that was taken out of here, or one that waits
  for approval here. As in `reconcile/1`, a grant that an admin ended is not
  brought back. `{:ok, :absent}` for a device its person keeps out, which would
  have had one (`Sixnet.Overlay.Grants.ensure/4`).
  """
  @spec ensure_member_grant(Actor.t(), Node.t(), Network.ref(), keyword()) ::
          {:ok, NodeGrant.t() | :absent} | {:error, :obsolete | term()}
  def ensure_member_grant(
        %Actor{} = actor,
        %Node{id: node_id, user_id: user_id} = node,
        %{id: org_id} = organization,
        opts \\ []
      )
      when is_binary(user_id) do
    # The prefix before the person's lock: `ensure_each/3` says what deadlocks
    # otherwise. The membership is read first as well, so that a person who has
    # left does not cost an organization one.
    with :ok <- member(org_id, user_id),
         {:ok, prefix} <- Prefix.ensure(organization) do
      AfterCommit.transact(fn ->
        with :ok <- lock(user_id),
             :ok <- member(org_id, user_id),
             :ok <- Grants.lock_organizations([org_id]),
             :ok <- not_ended_by_admin(node_id, org_id) do
          organization = %{organization | overlay_prefix: prefix}
          Grants.ensure(actor, node, organization, Keyword.put(opts, :owner_id, user_id))
        end
      end)
    end
  end

  defp member(org_id, user_id),
    do: if(Subjects.live_membership(org_id, user_id), do: :ok, else: {:error, :obsolete})

  defp not_ended_by_admin(node_id, org_id) do
    case Repo.get_by(NodeGrant, node_id: node_id, organization_id: org_id) do
      %NodeGrant{status: :active} -> :ok
      grant -> if taken_out?(node_id, org_id, grant), do: {:error, :obsolete}, else: :ok
    end
  end

  @doc """
  Gives a person's device its own place in one network, by a decision about
  that device there: one that was ended, by `end_place/4` too, is brought back
  on the terms of `Sixnet.Overlay.Grants.ensure/4`, and one that is a link's
  becomes the device's own. A place it has already is answered as it is. Where
  the network asks for approval, this is it (`Sixnet.Overlay.DeviceApproval`).

  For a device its person keeps out it is the same decision, and stands as the
  device's (`Sixnet.Overlay.PlaceStanding`): `{:ok, :absent}`, with no place made
  until the person ends that. Everything that refuses it for any other device
  refuses it for this one.

  `enrollment_id` is the enrollment of the claim the decision was about, nil
  for a claim none made. Everything is read under the locks:

    * `{:error, :node_not_claimed}`: the network's tenant has no claim on it;
    * `{:error, :not_a_persons_device}`: the claim is a machine's or a runtime's;
    * `{:error, :claim_changed}`: it is not the claim that was named;
    * `{:error, :organization_closed}`, `{:error, :not_a_member}`: a person's
      device has a place of its own only where the person is a live member;
    * `{:error, :no_gateway}`: a device with a place in a network without one
      is given no new World in any (`Sixnet.Overlay.RenderWorker`).

  In a caller's transaction it may answer `{:error, {:revocation_orgs_changed,
  node_id}}`, as `Sixnet.Overlay.Nodes.with_fresh_orgs/1` says.

  Who let the device in is written down with the place of its own that it is given,
  now or once its person no longer keeps it out (`Sixnet.Overlay.PlaceDecision`).
  """
  @spec put_place(Actor.t(), Node.t(), Network.t(), Ecto.UUID.t() | nil) ::
          {:ok, NodeGrant.t() | :absent} | {:error, term()}
  def put_place(%Actor{} = actor, %Node{id: node_id}, %Network{id: org_id}, enrollment_id) do
    deciding(:the_network, node_id, org_id, enrollment_id, fn claim ->
      %NodeClaim{user_id: user_id} = claim
      organization = Repo.get!(Network, org_id)

      cond do
        Network.closed?(organization) ->
          {:error, :organization_closed}

        is_nil(Subjects.live_membership(org_id, user_id)) ->
          {:error, :not_a_member}

        true ->
          with {:ok, _gateway} <- Grants.gateway_endpoint(org_id) do
            let_in(actor, claim, organization)
          end
      end
    end)
  end

  defp let_in(actor, %NodeClaim{node_id: node_id, user_id: user_id} = claim, organization) do
    at = DateTime.utc_now()
    had_one? = own_place?(node_id, organization.id)
    opts = [owner_id: user_id, approved: true]

    with {:ok, given} <-
           Grants.ensure_in_transaction(actor, Repo.get!(Node, node_id), organization, opts) do
      if given != :absent and not had_one?,
        do: :ok = PlaceDecision.about_device(actor, :let_in, claim, organization.id, at)

      {:ok, given}
    end
  end

  # A link's place is not the device's own.
  defp own_place?(node_id, org_id) do
    place = Repo.get_by(NodeGrant, node_id: node_id, organization_id: org_id, status: :active)
    match?(%NodeGrant{link_id: nil}, place)
  end

  @doc """
  Ends the place of its own that a person's device has in one network, and
  nothing in any other but the places that network's links gave it
  (`Sixnet.Overlay.Grants.deactivate/3`). It stands: no membership and no link
  brings the place back under this claim, only `put_place/4`.

  A device its person keeps out has no place to end. Where it would have one it is
  taken out the same, by its standing (`Sixnet.Overlay.PlaceStanding`):
  `{:ok, :removed}`.

  Ending it again answers the same. `{:error, :not_found}` where there is no
  such place to end, and `{:error, :link_place}` where the device is there by a
  link, which ends with the link or the export. The other refusals are
  `put_place/4`'s of the same names. A closed network is no bar.

  Who took the device out is written down beside it, where that ended its place
  (`Sixnet.Overlay.PlaceDecision`).
  """
  @spec end_place(Actor.t(), Node.t(), Network.t(), Ecto.UUID.t() | nil) ::
          {:ok, NodeGrant.t() | :removed} | {:error, term()}
  def end_place(%Actor{} = actor, %Node{id: node_id}, %Network{id: org_id}, enrollment_id) do
    deciding(:the_network, node_id, org_id, enrollment_id, fn %NodeClaim{id: claim_id} = claim ->
      case Repo.get_by(NodeGrant, node_id: node_id, organization_id: org_id) do
        %NodeGrant{status: :active, link_id: nil} = place ->
          at = DateTime.utc_now()

          with {:ok, ended} <- Grants.deactivate(actor, place, @removed, claim_id: claim_id) do
            :ok = PlaceDecision.about_device(actor, :taken_out, claim, org_id, at)
            {:ok, ended}
          end

        %NodeGrant{status: :active} ->
          {:error, :link_place}

        none_or_ended ->
          take_out(actor, claim, org_id, none_or_ended)
      end
    end)
  end

  # Of a device with no place there. One that would have one is taken out, and one
  # that is out by such a decision is answered as it is.
  defp take_out(actor, %NodeClaim{node_id: node_id}, org_id, place) do
    cond do
      PlaceStanding.of(node_id, org_id) == :in ->
        :ok = PlaceStanding.put(node_id, org_id, :removed, actor)
        {:ok, :removed}

      taken_out?(node_id, org_id, place) ->
        {:ok, :removed}

      true ->
        {:error, :not_found}
    end
  end

  @typedoc "Whether a device is absent from a network."
  @type absence :: %{network_id: Ecto.UUID.t(), node_id: Ecto.UUID.t(), absent: boolean()}

  @doc """
  Keeps a person's device out of one network, for the person
  (`Sixnet.Overlay.PlaceAbsence`): ends the place it has there, its own or a
  link's, and has nothing give it one until `end_absence/4`. A place of its own
  ends as by `end_place/4`, with what rested on it.

  The actor is the person whose claim it is, a `user` by that id. To anybody else,
  and of a machine's or a runtime's device to everybody, it is `{:error,
  :not_found}`, whatever `enrollment_id` they name. That is read under the locks,
  as the claim is.

  The person need be no member of the network, and the network may be closed. The
  other refusals are `:node_not_claimed` and `:claim_changed`, as `put_place/4`
  has them. Doing it again answers the same, and ends a place that the device has
  all the same.

  It undoes nothing of the network's: a device that is in when its person takes it
  out is in still by its standing (`Sixnet.Overlay.PlaceStanding`).
  """
  @spec keep_out(Actor.t(), Node.t(), Network.t(), Ecto.UUID.t() | nil) ::
          {:ok, absence()} | {:error, term()}
  def keep_out(%Actor{} = actor, %Node{id: node_id}, %Network{id: org_id}, enrollment_id) do
    deciding({:its_person, actor}, node_id, org_id, enrollment_id, fn %NodeClaim{id: claim_id} ->
      :ok = PlaceAbsence.put(claim_id, org_id)

      with {:ok, _ended} <- leave(PlaceAbsence.by_its_person(actor), node_id, org_id),
           do: {:ok, %{network_id: org_id, node_id: node_id, absent: true}}
    end)
  end

  defp leave(actor, node_id, org_id) do
    case Repo.get_by(NodeGrant, node_id: node_id, organization_id: org_id, status: :active) do
      nil ->
        {:ok, nil}

      %NodeGrant{link_id: nil} = own ->
        # After the end, which the standing is said of.
        with {:ok, ended} <- Grants.deactivate(actor, own, @kept_out) do
          :ok = PlaceStanding.put(node_id, org_id, :in)
          {:ok, ended}
        end

      %NodeGrant{} = guest ->
        Grants.deactivate_link_guest(actor, guest, @kept_out)
    end
  end

  @doc """
  Ends what `keep_out/4` set. The device then has the place there that it would
  have had without it: from the person's next reconcile, which this queues in its
  own transaction, or a link's from the next pass of the links' sweep. What the
  network decided before the absence and during it holds: one it has taken out
  stays out, and one it has let in does not wait for approval. One that is not
  absent is answered as it is.

  The actor and the refusals are `keep_out/4`'s. No event is the person's: the run
  that makes the place writes them.
  """
  @spec end_absence(Actor.t(), Node.t(), Network.t(), Ecto.UUID.t() | nil) ::
          {:ok, absence()} | {:error, term()}
  def end_absence(%Actor{} = actor, %Node{id: node_id}, %Network{id: org_id}, enrollment_id) do
    deciding({:its_person, actor}, node_id, org_id, enrollment_id, fn %NodeClaim{} = claim ->
      if PlaceAbsence.delete(claim.id, org_id),
        do: :ok = UserGrantWorker.enqueue_each([claim.user_id])

      {:ok, %{network_id: org_id, node_id: node_id, absent: false}}
    end)
  end

  # Runs `fun` with the claim the decision names, holding what decides about
  # it: the person's lock, those of every organization the device is in, for
  # the places at the far ends of links that end with this one, and then the
  # device's own, under which the claim is read again.
  #
  # `whose` is `:the_network`, for a decision of the network's, or `{:its_person,
  # actor}` for one that is only the person's to make.
  defp deciding(whose, node_id, org_id, enrollment_id, fun) do
    Nodes.with_fresh_orgs(fn ->
      AfterCommit.transact(fn ->
        with {:ok, %{id: claim_id, user_id: user_id}} <-
               named(whose, node_id, org_id, enrollment_id),
             :ok <- lock(user_id),
             {:ok, locked} <- lock_organizations(user_id, [org_id]),
             :ok <- Ledger.lock_now(NodeEvent.ledger_spec(), node_id, Repo),
             {:ok, %{id: ^claim_id} = claim} <- named(whose, node_id, org_id, enrollment_id),
             :ok <- Nodes.check_revocation_orgs(node_id, locked) do
          fun.(claim)
        else
          {:ok, %NodeClaim{}} -> {:error, :claim_changed}
          {:error, reason} -> {:error, reason}
        end
      end)
    end)
  end

  # The person's claim that the decision names. An enrollment makes one claim,
  # but where none is named two claims may be meant one after the other.
  # Whose it is comes first: to anybody else nothing is said of the claim.
  defp named(whose, node_id, org_id, enrollment_id) do
    claim = NodeClaims.live_for(node_id, NodeClaims.tenant_of(org_id))

    cond do
      is_nil(claim) -> {:error, :node_not_claimed}
      not theirs?(whose, claim) -> {:error, :not_found}
      is_nil(claim.user_id) -> {:error, :not_a_persons_device}
      claim.enrollment_id != enrollment_id -> {:error, :claim_changed}
      true -> {:ok, claim}
    end
  end

  defp theirs?(:the_network, %NodeClaim{}), do: true

  defp theirs?({:its_person, %Actor{kind: "user", id: id}}, %NodeClaim{user_id: person}),
    do: Ecto.UUID.cast(id) == {:ok, person}

  defp theirs?({:its_person, %Actor{}}, %NodeClaim{}), do: false

  # A person with no node has nothing to bring onto 6net: an organization's /80
  # and its gateway arrive with its first machine. An installation whose
  # platform has no gateway yet has nothing to place.
  defp place_gateways(%Subject{kind: "user"}, [], _gateway), do: :ok
  defp place_gateways(%Subject{kind: "user"}, _nodes, nil), do: :ok

  defp place_gateways(%Subject{kind: "user"} = user, _nodes, %Node{} = gateway) do
    platform = Platform.organization()
    actor = Actor.system(:overlay_membership, network_id: platform.id)

    user
    |> Subjects.networks_of()
    |> Enum.reject(&(&1.id == platform.id))
    |> Enum.filter(&is_nil(Grants.gateway_service(&1.id)))
    |> Enum.each(&place_gateway_in(actor, gateway, &1))
  end

  @doc false
  # One organization's placement. Public, undocumented, so the race-path test
  # can drive the slower of two concurrent runs directly: two members of one
  # organization reconciling at once both read no gateway, and the slower
  # one's grant or declaration is refused by the unique index the faster one's
  # satisfied. The re-read tells that apart from a refusal an operator must see.
  @spec place_gateway_in(Actor.t(), Node.t(), Network.ref()) :: :ok
  def place_gateway_in(%Actor{} = actor, %Node{} = gateway, %{id: _} = organization) do
    with {:error, reason} <- Platform.place_gateway(actor, gateway, organization) do
      if Grants.gateway_service(organization.id) do
        Logger.debug(
          "UserGrants: the platform gateway #{gateway.id} in organization " <>
            "#{organization.id} was placed by a concurrent run (#{inspect(reason)})"
        )
      else
        Logger.warning(
          "UserGrants: could not place the platform gateway #{gateway.id} in organization " <>
            "#{organization.id}: #{inspect(reason)}; the network has no gateway until one is " <>
            "placed there. The placement job tries again each minute, and leaves a listener " <>
            "that was removed for an operator to put back"
        )
      end
    end

    :ok
  end

  @doc "Serializes membership and personal-node admission before organization locks."
  def lock(user_id) do
    case Ecto.Adapters.SQL.query(
           Repo,
           "SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))",
           ["user_grants:" <> user_id]
         ) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Whether the person is a live member of the network, read under their lock:
  the transaction holds it already, or takes it here if nobody else has it.

  For a writer that decides by a membership with organizations' locks in hand,
  and so may not wait for this one (`lock/1` comes before them). It never
  waits: `false` where another transaction has the lock, as that one is
  changing what the answer would be read from, and queues a reconcile of the
  person that decides it again.
  """
  @spec member_under_lock?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def member_under_lock?(org_id, user_id) do
    %{rows: [[held?]]} =
      Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1::text, 0))", [
        "user_grants:" <> user_id
      ])

    held? and not is_nil(Subjects.live_membership(org_id, user_id))
  end

  @doc """
  Locks the full organization set after the person lock, enrollment before grant
  ledgers, and answers the set: what `reconcile_locked/2` may work in.
  """
  @spec lock_organizations(Ecto.UUID.t(), [Ecto.UUID.t()]) ::
          {:ok, MapSet.t()} | {:error, term()}
  def lock_organizations(user_id, extra_org_ids \\ []) do
    user = Repo.get!(Subject, user_id)
    member_orgs = Enum.map(Subjects.networks_of(user), & &1.id)
    node_orgs = Enum.flat_map(Nodes.active_for_user(user_id), &Nodes.revocation_org_ids(&1.id))

    org_ids = extra_org_ids ++ member_orgs ++ closed_with(user_id) ++ node_orgs

    with :ok <- NodeSubject.lock_machine_organizations(org_ids), do: {:ok, MapSet.new(org_ids)}
  end

  # The closed organizations whose close ended this person's membership: they
  # hold the person's place until a reopen restores it or a deprovision
  # re-stamps the row. See `Sixnet.Accounts.Subjects.closed_with_organization_ids/1`.
  defp closed_with(user_id), do: Repo.all(Subjects.closed_with_organization_ids([user_id]))

  @doc """
  The organizations `lock_organizations/2` would lock for each of these
  people, as one set, in one query: their live memberships and those the
  close of a still-closed organization ended, plus every
  organization their active nodes hold a grant row in or enrolled through
  (`Sixnet.Overlay.Nodes.revocation_org_ids/1`). For a writer that locks
  many people's sets at once, the close of an organization, which hands it to
  one `Sixnet.Overlay.NodeSubject.lock_machine_organizations/1`. Unordered;
  that function sorts.
  """
  @spec organization_ids_for_users([Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def organization_ids_for_users([]), do: []

  def organization_ids_for_users(user_ids) when is_list(user_ids) do
    nodes =
      from(claim in NodeClaim,
        join: node in Node,
        on: node.id == claim.node_id and node.status == :active,
        where: claim.user_id in ^user_ids and is_nil(claim.ended_at),
        select: node.id
      )

    grants =
      from(grant in NodeGrant,
        where: grant.node_id in subquery(nodes),
        select: grant.organization_id
      )

    enrollments =
      from(enrollment in Enrollment,
        where: enrollment.node_id in subquery(nodes),
        select: enrollment.organization_id
      )

    user_ids
    |> Subjects.live_organization_ids()
    |> union(^Subjects.closed_with_organization_ids(user_ids))
    |> union(^grants)
    |> union(^enrollments)
    |> Repo.all()
  end

  @doc """
  Reconciles inside a membership transaction, whose caller already holds the
  person lock and the locks of `locked`, the set `lock_organizations/2` answered.

  It locks no organization itself. The set may have grown since: the person's
  device can be attached to another tenant meanwhile, under that tenant's
  person's lock and not this one's. That tenant's organization may sort before
  one held here, and to wait for it would be to wait out of order, for a
  release there that is waiting for ours. Ending this tenant's place needs no
  lock of that one's unless the device ends with it. Whatever does need one is
  `{:error, {:revocation_orgs_changed, node_id}}`: the caller rolls its whole
  transaction back and starts again (`Sixnet.Overlay.Nodes.with_fresh_orgs/1`).
  """
  @spec reconcile_locked(Subject.t(), MapSet.t()) :: {:ok, outcome()} | {:error, term()}
  def reconcile_locked(%Subject{kind: "user"} = user, %MapSet{} = locked) do
    by_id = user |> organizations_for() |> Map.new(&{&1.id, &1})
    platform = Network.platform_id()

    # A membership the close of its organization ended still holds the
    # person's place there: its grant is neither ended nor, were it the last,
    # its node revoked, so a reopen finds both as the close left them. While
    # closed, the render leaves the organization out
    # (`Sixnet.Overlay.RenderWorker`) and the node's control channel is
    # refused if every place of its own is closed (`Nodes.control_closed?/1`).
    live = for organization <- Subjects.networks_of(user), do: organization.id

    member_of =
      for org_id <- live ++ closed_with(user.id),
          org_id != platform,
          into: MapSet.new(),
          do: org_id

    nodes = Nodes.active_for_user(user.id)
    :ok = lock_nodes_to_revoke(nodes, member_of)

    # With no membership left the claims end below, and their standings with them.
    :ok = PlaceStanding.leave(user.id, MapSet.to_list(member_of))

    with {:ok, outcome} <- reconcile_nodes(user, nodes, by_id, member_of, locked),
         :ok <- leave_to_links(user, outcome.ended),
         do: {:ok, outcome}
  end

  defp reconcile_nodes(user, nodes, by_id, member_of, locked) do
    Enum.reduce_while(nodes, {:ok, %{ensured: [], ended: []}}, fn node, {:ok, acc} ->
      case reconcile_node(user, node, by_id, member_of, locked) do
        {:ok, outcome} ->
          {:cont,
           {:ok, %{ensured: acc.ensured ++ outcome.ensured, ended: acc.ended ++ outcome.ended}}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  # Every node this call will revoke is locked before the first revoke, as a
  # machine's removal does (`Sixnet.Accounts`). Each revoke's projection
  # takes `overlay:render` and `overlay:derp_revocations` and holds them to the
  # commit, so a second node's lock taken after them would invert the order a
  # rotation from head takes, and the two would deadlock.
  defp lock_nodes_to_revoke(nodes, member_of) do
    if MapSet.size(member_of) == 0 do
      nodes
      |> Enum.sort_by(& &1.id)
      |> Enum.reduce_while(:ok, fn node, :ok ->
        case Ledger.lock_now(NodeEvent.ledger_spec(), node.id, Repo) do
          :ok -> {:cont, :ok}
          {:error, _reason} = error -> {:halt, error}
        end
      end)
    else
      :ok
    end
  end

  defp reconcile_node(user, %Node{id: node_id} = node, by_id, member_of, locked) do
    # Only in their tenant's organizations: the device may be another tenant's
    # too, and its grants there follow that tenant's memberships.
    grants =
      Repo.all(
        from(g in NodeGrant,
          join: organization in assoc(g, :organization),
          where: g.node_id == ^node_id,
          where:
            fragment(
              "? IS NOT DISTINCT FROM ?",
              organization.tenant_id,
              type(^user.tenant_id, :binary_id)
            )
        )
      )

    if MapSet.size(member_of) == 0 do
      actor = Actor.system(:overlay_membership)

      with {:ok, _} <-
             Nodes.release(actor, node, user.tenant_id, "last membership ended", locked) do
        ended = grants |> Enum.filter(&(&1.status == :active)) |> Enum.map(&Repo.reload!/1)
        {:ok, %{ensured: [], ended: ended}}
      end
    else
      with :ok <-
             Nodes.check_orgs(node_id, Map.keys(by_id) ++ organization_ids(grants), locked) do
        reconcile_grants(node, grants, by_id, member_of)
      end
    end
  end

  defp organization_ids(grants), do: Enum.map(grants, & &1.organization_id)

  defp reconcile_grants(node, grants, by_id, member_of) do
    by_org = Map.new(grants, &{&1.organization_id, &1})

    to_ensure =
      by_id
      |> Map.keys()
      |> Enum.filter(&ours_to_ensure?(node.id, &1, Map.get(by_org, &1)))

    with {:ok, ensured} <- ensure_each(node, to_ensure, by_id),
         {:ok, ended} <- end_each(grants, member_of) do
      {:ok, %{ensured: ensured, ended: ended}}
    end
  end

  # The places just ended, to the links that export the devices there, where
  # one does. What cannot be read now the sweep of the links makes good. With no
  # membership left every place of theirs in the tenant has ended, so no export
  # names one.
  defp leave_to_links(%Subject{id: user_id}, ended) do
    ended
    |> Enum.group_by(& &1.organization_id, & &1.node_id)
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn {org_id, node_ids}, :ok ->
      organization = Repo.get!(Network, org_id)

      case OrgLinks.take_over(actor(organization), node_ids, organization, user_id) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # No grant yet is placed; an ended one is brought back only if
  # reconciliation ended it, or if it ended before the device was last claimed.
  # Letting a device go ends every grant it had, and a person who joins with it
  # again is starting over: no admin has ended the place it is asking for.
  #
  # A place that is a link's is to be the person's own, active or ended: this
  # is asked only where they are a member.
  #
  # Nor is any brought back, or made, for a device that was taken out while its
  # person kept it out.
  defp ours_to_ensure?(_node_id, _org_id, %NodeGrant{status: :active, link_id: nil}), do: false
  defp ours_to_ensure?(node_id, org_id, place), do: not taken_out?(node_id, org_id, place)

  @doc """
  Whether a decision of the network's has taken the device out, and stands: no
  membership gives it a place and no link does. `place` is the one the device has
  there, or nil, and is no active one of its own.

  Its standing says so where it has one (`Sixnet.Overlay.PlaceStanding`), whatever
  was decided before. Where it has none, the end of its own place does
  (`ended_by_an_administrator?/1`).
  """
  @spec taken_out?(Ecto.UUID.t(), Ecto.UUID.t(), NodeGrant.t() | nil) :: boolean()
  def taken_out?(node_id, org_id, place) do
    case {PlaceStanding.of(node_id, org_id), place} do
      {nil, %NodeGrant{status: :inactive, link_id: nil}} -> ended_by_an_administrator?(place)
      {standing, _place} -> standing == :removed
    end
  end

  @doc """
  What `taken_out?/3` answers, as a condition for a query that has the live claim
  of the network's tenant on the device as `:claim`, and the network as
  `:network`. It is of a device with no active place of its own there.
  """
  @spec taken_out() :: Ecto.Query.dynamic_expr()
  def taken_out do
    dynamic(
      exists(PlaceStanding.here(:removed)) or
        (not exists(PlaceStanding.here()) and exists(ended_by_an_administrator()))
    )
  end

  # The device's own place, where `ended_by_an_administrator?/1` is so of it: its
  # last end is none of those that undo themselves.
  defp ended_by_an_administrator do
    last =
      from(later in NodeGrantEvent,
        where: later.node_grant_id == parent_as(:own).id and later.kind == "deactivated",
        select: max(later.seq)
      )

    undone =
      from(e in NodeGrantEvent,
        where: e.node_grant_id == parent_as(:own).id and e.seq == subquery(last),
        where:
          fragment("?->>'reason'", e.payload) in ^[@membership_ended, @kept_out] or
            (is_nil(fragment("?->>'claim_id'", e.payload)) and
               e.occurred_at < parent_as(:claim).claimed_at) or
            fragment("?->>'claim_id' <> ?::text", e.payload, parent_as(:claim).id)
      )

    from(place in NodeGrant,
      as: :own,
      where: place.node_id == parent_as(:claim).node_id,
      where: place.organization_id == parent_as(:network).id,
      where: place.status == :inactive and is_nil(place.link_id),
      where: not exists(undone)
    )
  end

  @doc """
  Whether a place of a device's own that has ended was ended by a decision
  about the place, and so stands: no membership brings it back, and no link
  takes it.

  The reason its last `deactivated` gives is what says so. It is not such an
  end where reconciliation wrote it, where its person did (`keep_out/4`), or
  where the network's tenant has claimed the device since. An end nothing
  recorded is taken for one.

  An end that names the claim it was decided under (`end_place/4`, and the
  tenant's letting the device go) stands for as long as the tenant's claim is
  that one. For any other the claim's time is held against the end's, and each
  is the clock of the host that wrote it.

  This asks the place's own events and no standing: `taken_out?/3` asks both.
  """
  @spec ended_by_an_administrator?(NodeGrant.t()) :: boolean()
  def ended_by_an_administrator?(%NodeGrant{
        id: grant_id,
        node_id: node_id,
        organization_id: org_id,
        status: :inactive,
        link_id: nil
      }) do
    case last_end(grant_id) do
      %{reason: reason} when reason in [@membership_ended, @kept_out] ->
        false

      %{} = last ->
        claim = NodeClaims.live_for(node_id, NodeClaims.tenant_of(org_id))
        is_nil(claim) or ended_under?(last, claim)

      nil ->
        true
    end
  end

  defp ended_under?(%{claim_id: nil, at: at}, claim),
    do: not DateTime.before?(at, claim.claimed_at)

  defp ended_under?(%{claim_id: claim_id}, claim), do: claim_id == claim.id

  defp last_end(grant_id) do
    Repo.one(
      from(e in NodeGrantEvent,
        where: e.node_grant_id == ^grant_id and e.kind == "deactivated",
        order_by: [desc: e.seq],
        limit: 1,
        select: %{
          reason: e.payload["reason"],
          claim_id: e.payload["claim_id"],
          at: e.occurred_at
        }
      )
    )
  end

  # `:obsolete` is a node revoked between the read above and the grant's own
  # lock, or one that waits for approval: nothing to ensure, and not a failure.
  # `ensure_in_transaction/4` and not `ensure/4`, whose `:obsolete` comes out of a
  # transaction frame of its own and so rolls this whole run back, the places
  # already ensured with it.
  defp ensure_each(node, org_ids, by_id) do
    org_ids
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn org_id, {:ok, done} ->
      organization = Map.fetch!(by_id, org_id)

      # No prefix may be assigned here, and `Grants.ensure_in_transaction/4`
      # takes only an organization that has one. A caller of
      # `reconcile_locked/2` may hold a lock on the organizations row: the
      # close's `FOR NO KEY UPDATE`, or `insert_membership/1`'s `FOR SHARE`,
      # taken before `UserGrants.lock/1`. An assign would then wait for the
      # installation-wide `overlay:prefix` advisory lock, while a
      # `Grants.grant/3` for the same organization holds `overlay:prefix` and
      # waits for that row (assign's update of `overlay_prefix`, a key
      # column): a deadlock. It can't happen while every organization in
      # `by_id` has a prefix, which `organizations_for/1` guarantees by
      # keeping only organizations with a gateway (a gateway implies a
      # prefix). `UserGrantsTest` pins it: `reconcile_locked/2` spends no
      # prefix slot.
      ensured =
        Grants.ensure_in_transaction(actor(organization), node, organization,
          owner_id: node.user_id
        )

      case ensured do
        {:ok, :absent} -> {:cont, {:ok, done}}
        {:ok, grant} -> {:cont, {:ok, done ++ [grant]}}
        {:error, :obsolete} -> {:cont, {:ok, done}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # A place that is a link's is not a membership's to end: the moduledoc says
  # why.
  defp end_each(grants, member_of) do
    grants
    |> Enum.filter(&(&1.status == :active and is_nil(&1.link_id)))
    |> Enum.reject(&MapSet.member?(member_of, &1.organization_id))
    |> Enum.sort_by(& &1.organization_id)
    |> Enum.reduce_while({:ok, []}, fn grant, {:ok, done} ->
      organization = Repo.get!(Network, grant.organization_id)

      case Grants.deactivate(actor(organization), grant, @membership_ended) do
        {:ok, ended} -> {:cont, {:ok, done ++ [ended]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp actor(%{id: _} = organization),
    do: Actor.system(:overlay_membership, network_id: organization.id)
end
