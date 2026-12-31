defmodule Sixnet.Overlay.DeviceApproval do
  @moduledoc """
  A network that asks for approval: a person's device has a place of its own
  there only when somebody has decided so.

  The decision is `Sixnet.Overlay.UserGrants.put_place/4`, and the place it makes
  is the record of it, or, for a device its person keeps out of the network, the
  standing it leaves. Nothing says that a device waits: a device waits
  while `waiting/0` finds it, and that one query is what everything asks.

    * `Sixnet.Overlay.Grants.ensure/4`, which makes or brings back every place
      that nobody decided about, makes none for a device that is not approved
      (`unapproved?/2`).
    * `list/1` is the devices that wait, and `removed/1` those that the network has
      taken out, in the same form.
    * The links' sweep does not ask for a place on behalf of one that waits
      (`Sixnet.Overlay.OrgLinks.link_places_of_members/0`).

  ## Who waits

  A device of a live member, in a network that asks, with no active place of its
  own there. So a device that is in when the network begins to ask stays in, and
  one whose place has ended waits where its person's membership ended it or the
  tenant let the device go.

  One that a decision took out does not wait: the network has decided about it, and
  that stands until it lets the device in (`Sixnet.Overlay.UserGrants.taken_out?/3`).
  It is on the other list, `removed/1`, in a network that asks and in one that does
  not, and whether or not its person keeps it out.

  A place that is a link's is not the device's own. The device keeps it while it
  waits, as the link's, and accepting the link was the consent to that one.

  A device its person keeps out of the network does not wait
  (`Sixnet.Overlay.PlaceAbsence`): no decision of the network's lets it in. When
  its person ends that, it waits if the network has not let it in: if it was not
  in when it was taken out, or its membership has ended since, and nobody has
  decided about it meanwhile (`Sixnet.Overlay.PlaceStanding`).

  A machine's device, a runtime's and the gateway never wait: no member has them.
  Nor does anything in a closed network, which has no live member.

  ## The setting

  `put/3` writes it under the network's grant lock, which every writer of a
  place holds while it decides. So each place is made wholly before the setting
  changes or wholly after it: one made before is in, and one asked for after is
  decided by the new setting.

  When a network stops asking, the devices that waited have their places from the
  next reconcile of each person's, which `put/3` queues in its own transaction,
  beside any that waits already. One that is absent has its standing by the same
  run. A device whose place a decision ended stays out,
  as in any network (`Sixnet.Overlay.UserGrants.ended_by_an_administrator?/1`).

  Who changed it is written down with it (`Sixnet.Overlay.PlaceDecision`).
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Overlay.PlaceDecision
  alias Sixnet.Overlay.PlaceStanding
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject

  @type device :: %{
          node_id: Ecto.UUID.t(),
          name: String.t(),
          owner: %{kind: :user, id: Ecto.UUID.t(), name: String.t() | nil},
          registered_at: DateTime.t(),
          enrollment_id: Ecto.UUID.t() | nil,
          claim_expires_at: DateTime.t() | nil,
          claim_lapsed: boolean()
        }

  @doc """
  The devices that wait, in every network: the claim of the network's tenant on
  each as `:claim`, and the network as `:network`.
  """
  @spec waiting() :: Ecto.Query.t()
  def waiting do
    from([claim: _claim] in unapproved(),
      where: not exists(PlaceAbsence.here()),
      where: ^dynamic(not (^UserGrants.taken_out()))
    )
  end

  # Those, the ones that would wait if their person did not keep them out, and the
  # ones that were taken out.
  defp unapproved do
    from([network: network] in with_no_place(),
      where: network.device_approval and not exists(PlaceStanding.here(:in))
    )
  end

  # Every device of a live member that has no active place of its own in the
  # network, by the claim of the network's tenant.
  defp with_no_place do
    own =
      from(place in NodeGrant,
        where: place.node_id == parent_as(:claim).node_id,
        where: place.organization_id == parent_as(:network).id,
        where: place.status == :active and is_nil(place.link_id)
      )

    from(claim in NodeClaim,
      as: :claim,
      join: network in Network,
      as: :network,
      on: fragment("? IS NOT DISTINCT FROM ?", network.tenant_id, claim.tenant_id),
      join: membership in Membership,
      on: membership.organization_id == network.id and membership.user_id == claim.user_id,
      join: node in Node,
      on: node.id == claim.node_id,
      where: is_nil(claim.ended_at) and is_nil(membership.ended_at),
      where: node.status == :active and not exists(own)
    )
  end

  @doc """
  Whether the network asks for approval and has not let the device in: it waits,
  or would if its person did not keep it out, or was taken out.
  """
  @spec unapproved?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def unapproved?(node_id, network_id) do
    unapproved()
    |> where([claim: claim], claim.node_id == ^node_id)
    |> where([network: network], network.id == ^network_id)
    |> Repo.exists?()
  end

  @doc """
  The devices that wait in the network, the one that has been the tenant's
  longest first. Each is as `Sixnet.Overlay.Inspection.machines/1` has a device,
  with what it has no place to have left out: no address, name in the network,
  tags or services.
  """
  @spec list(Network.ref()) :: [device()]
  def list(network), do: listed(waiting(), network)

  @doc """
  The devices of the network's members that it has taken out, and has not let in
  since: those of which `Sixnet.Overlay.UserGrants.taken_out?/3` is so. In the
  order and the form of `list/1`. Whether a device's person keeps it out as well is
  not said, and makes no difference to whether it is here.
  """
  @spec removed(Network.ref()) :: [device()]
  def removed(network),
    do: with_no_place() |> where(^UserGrants.taken_out()) |> listed(network)

  # Uncompiled (`Sixnet.Repo.uncompiled/1`): several things are asked of each
  # device, and the estimate of that many is far above what they take.
  defp listed(devices, %{id: network_id}) do
    now = ClaimExpiry.clock()

    from([claim: claim, network: network] in devices,
      where: network.id == ^network_id,
      join: person in Subject,
      on: person.id == claim.user_id,
      order_by: [claim.claimed_at, claim.node_id],
      select: {claim, person.label}
    )
    |> then(&Repo.uncompiled(fn -> Repo.all(&1) end))
    |> Enum.map(fn {%NodeClaim{} = claim, label} ->
      %{
        node_id: claim.node_id,
        name: claim.name,
        owner: %{kind: :user, id: claim.user_id, name: label},
        registered_at: claim.claimed_at,
        enrollment_id: claim.enrollment_id,
        claim_expires_at: claim.expires_at,
        claim_lapsed: ClaimExpiry.lapsed?(claim, now)
      }
    end)
  end

  @doc """
  Has the network ask for approval, or stop asking. One that is so already is
  answered as it is, and nothing is written.

  The network's row is locked before its grant lock, as a close and a reopen
  take them (`Sixnet.Overlay.Roster`).
  """
  @spec put(Actor.t(), Network.ref(), boolean()) :: {:ok, Network.t()} | {:error, term()}
  def put(%Actor{} = actor, %{id: network_id}, asks?) when is_boolean(asks?) do
    AfterCommit.transact(fn ->
      network =
        Repo.one!(from(n in Network, where: n.id == ^network_id, lock: "FOR NO KEY UPDATE"))

      with :ok <- Grants.lock_org(NodeGrantEvent, network_id), do: change(actor, network, asks?)
    end)
  end

  defp change(_actor, %Network{device_approval: asks?} = network, asks?), do: {:ok, network}

  # Whose devices wait, or would, is read before the change, after which none do.
  defp change(actor, %Network{id: network_id} = network, asks?) do
    waited = if asks?, do: [], else: people(network_id)

    with {:ok, changed} <-
           network |> Ecto.Changeset.change(device_approval: asks?) |> Repo.update() do
      :ok = PlaceDecision.about_approval(actor, network_id, asks?)
      :ok = UserGrantWorker.enqueue_each(waited)
      {:ok, changed}
    end
  end

  defp people(network_id) do
    Repo.all(
      from([claim: claim, network: network] in unapproved(),
        where: network.id == ^network_id,
        distinct: true,
        order_by: claim.user_id,
        select: claim.user_id
      )
    )
  end
end
