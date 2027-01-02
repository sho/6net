defmodule Sixnet.Api.Nodes do
  @moduledoc """
  A tenant's nodes, found by what the client has in hand: a node's id, its
  address, the credential it presented, or the enrolment it joined with.

  A device may be several tenants' at once, and each of these answers for the
  calling tenant alone: its own claim, networks and owner for the node, and
  nothing that says another has it too. A tenant that has let a device go is
  told it is `revoked`, whether or not it is still on the network for somebody
  else, because the difference between the two is another tenant's business.

  The platform's gateway is no tenant's, and is not found here.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Api.Lookup
  alias Sixnet.Api.Params
  alias Sixnet.Overlay
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  @type error :: {:error, atom() | Ecto.Changeset.t()}

  @typedoc "What control tells a tenant's nodes today, as `settings/1` answers it."
  @type settings :: %{
          login_origin: String.t() | nil,
          login_origin_from: :tenant | :installation,
          login_origin_error: :missing_login_origin | :invalid_login_origin | nil,
          head_url: String.t() | nil
        }

  @doc """
  The sign-in origin and the head's address that control names to the tenant's
  nodes now.

  `login_origin` is nil where control names none, and `login_origin_error` then
  says why. `login_origin_from` is whose setting was read. `head_url` is nil
  where the installation has no public address for the head.
  """
  @spec settings(Tenant.t()) :: {:ok, settings()}
  def settings(%Tenant{id: tenant_id}) do
    {from, named} = Tenants.login_origin_from(tenant_id)

    {origin, error} =
      case named do
        {:ok, origin} -> {origin, nil}
        {:error, reason} -> {nil, reason}
      end

    {:ok,
     %{
       login_origin: origin,
       login_origin_from: from,
       login_origin_error: error,
       head_url: Overlay.public_head_url()
     }}
  end

  @doc """
  The nodes holding an address in the network, with their owner, address and
  presence. `presence` says what a node last reported of itself where the node
  is the tenant's own, and of the gateway only when it was last heard from.
  """
  @spec list(Tenant.t(), term()) :: {:ok, [map()]} | error()
  def list(%Tenant{} = tenant, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id) do
      reports =
        tenant |> Lookup.node_ids(network) |> MapSet.to_list() |> Overlay.presence_reports()

      {:ok,
       network
       |> Overlay.machines_for_display()
       |> Enum.map(&%{&1 | presence: Map.get(reports, &1.node_id, &1.presence)})}
    end
  end

  @doc """
  The devices that wait for approval in the network: those of its members that
  have no place of their own there, while it asks. None where it does not, and
  not one its person keeps out or the network has taken out. See
  `Sixnet.Overlay.DeviceApproval`.
  """
  @spec waiting(Tenant.t(), term()) :: {:ok, [map()]} | error()
  def waiting(%Tenant{} = tenant, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         do: {:ok, Overlay.waiting_devices(network)}
  end

  @doc """
  The devices of the network's members that it has taken out and not let in since,
  whether or not it asks for approval. See `Sixnet.Overlay.DeviceApproval`.
  """
  @spec removed(Tenant.t(), term()) :: {:ok, [map()]} | error()
  def removed(%Tenant{} = tenant, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         do: {:ok, Overlay.removed_devices(network)}
  end

  @doc "One node in `list/2`."
  @spec in_network(Tenant.t(), term(), term()) :: {:ok, map()} | error()
  def in_network(tenant, network_id, id) do
    with {:ok, nodes} <- list(tenant, network_id),
         {:ok, id} <- Lookup.uuid(id) do
      case Enum.find(nodes, &(&1.node_id == id)) do
        nil -> {:error, :not_found}
        node -> {:ok, node}
      end
    end
  end

  @doc """
  A node the tenant has, or had, across all of its networks. `network_ids` is
  the tenant's networks it has an address in, and `control_closed` whether the
  tenant has closed every one it could be served from: a network it is in by a
  link alone is not one of those. `claim_expires_at` is
  when the tenant's claim on it lapses, or nil, and `claim_lapsed` whether it
  has: the tenant's own claim and nobody else's.
  """
  @spec get(Tenant.t(), term()) :: {:ok, map()} | error()
  def get(%Tenant{} = tenant, id) do
    with {:ok, node} <- Lookup.past_node(tenant, id),
         do: {:ok, Map.merge(identity(tenant, node), %{id: node.id, presence: presence(node)})}
  end

  defp identity(%Tenant{id: tenant_id}, %Node{} = node) do
    Map.merge(
      %{
        name: node.name,
        status: node.status,
        owner: Overlay.node_owner(node),
        network_ids: network_ids(node, tenant_id),
        control_closed: Overlay.node_control_closed?(node, tenant_id)
      },
      claim_expiry(NodeClaims.live_for(node.id, tenant_id))
    )
  end

  defp claim_expiry(nil), do: %{claim_expires_at: nil, claim_lapsed: false}

  defp claim_expiry(%NodeClaim{} = claim) do
    %{
      claim_expires_at: claim.expires_at,
      claim_lapsed: ClaimExpiry.lapsed?(claim, ClaimExpiry.clock())
    }
  end

  @doc """
  Sets when the tenant's claim on a person's device lapses: `"expires_at"`, an
  RFC 3339 time, or null for never. See `Sixnet.Overlay.ClaimExpiry` for
  what a lapse does and `Sixnet.Overlay.Nodes.set_claim_expiry/5` for the
  rules: the expiry only moves later unless `"shorten"` is true, and the
  expiry it already has changes nothing. With `"if_none"` true it is set only
  on a claim that has none.

  It finds the tenant's own live claim. A device the tenant does not have, has
  let go of, or that only another tenant has is `{:error, :not_found}`.
  """
  @spec set_claim_expiry(Tenant.t(), Actor.t(), term(), map()) :: {:ok, map()} | error()
  def set_claim_expiry(%Tenant{id: tenant_id} = tenant, %Actor{} = actor, id, attrs) do
    with {:ok, node} <- Lookup.node(tenant, id),
         {:ok, expires_at} <- expires_at(attrs),
         {:ok, shorten} <- Params.flag(attrs["shorten"]),
         {:ok, if_none} <- Params.flag(attrs["if_none"]),
         {:ok, claim} <-
           Overlay.set_claim_expiry(actor, node, tenant_id, expires_at,
             shorten: shorten,
             if_none: if_none
           ) do
      {:ok, Map.put(claim_expiry(claim), :id, node.id)}
    end
  end

  # The key must be there: a body without one is not a request for never.
  defp expires_at(%{"expires_at" => nil}), do: {:ok, nil}
  defp expires_at(%{"expires_at" => at}), do: Params.stored_time(at)
  defp expires_at(_attrs), do: {:error, :invalid}

  defp network_ids(%Node{id: node_id}, tenant_id) do
    Repo.all(
      from(grant in NodeGrant,
        join: network in Network,
        on: network.id == grant.organization_id,
        where: grant.node_id == ^node_id and grant.status == :active,
        where: network.tenant_id == ^tenant_id,
        order_by: network.id,
        select: network.id
      )
    )
  end

  # What a device says of itself is the tenant's to read while it has it.
  defp presence(%Node{status: :active, id: id}),
    do: [id] |> Overlay.presence_reports() |> Map.fetch!(id)

  defp presence(%Node{}), do: nil

  @doc """
  Lets go of a node: it leaves every network of the tenant's, and nothing
  anywhere else. The last tenant to let go of a device revokes it. Letting go
  again answers the same. See `Sixnet.Overlay.release_node/4`.
  """
  @spec release(Tenant.t(), Actor.t(), term(), map()) :: {:ok, Node.t()} | error()
  def release(%Tenant{} = tenant, %Actor{} = actor, id, attrs) do
    reason = Params.reason(attrs, "revoked through the control API")

    with {:ok, node} <- Lookup.past_node(tenant, id),
         do: actor |> Overlay.release_node(node, tenant.id, reason) |> released()
  end

  @doc """
  Gives a person's device its own place in one of the tenant's networks, or
  brings back the one it had there. `"enrollment_id"` is the enrolment of the
  claim the caller decided about, null for one no enrolment made: any other
  claim is `{:error, :claim_changed}`. `status` is `active`, or `absent` for a
  device its person keeps out, which has none until they end that. See
  `Sixnet.Overlay.UserGrants.put_place/4`.
  """
  @spec put_place(Tenant.t(), Actor.t(), term(), term(), map()) :: {:ok, map()} | error()
  def put_place(tenant, actor, network_id, id, attrs),
    do: place(tenant, actor, network_id, id, attrs, status_of(&Overlay.put_place/4))

  @doc """
  Ends a person's device's own place in one of the tenant's networks, and in no
  other. It stays the tenant's. `"enrollment_id"` is as in `put_place/5`. Ending
  it again answers the same. See `Sixnet.Overlay.UserGrants.end_place/4`.
  """
  @spec end_place(Tenant.t(), Actor.t(), term(), term(), map()) :: {:ok, map()} | error()
  def end_place(tenant, actor, network_id, id, attrs),
    do: place(tenant, actor, network_id, id, attrs, status_of(&Overlay.end_place/4))

  # What a decision about a place came to, where there is one and where not.
  defp status_of(decide) do
    fn actor, node, network, enrollment_id ->
      with {:ok, decided} <- decide.(actor, node, network, enrollment_id),
           do: {:ok, %{network_id: network.id, node_id: node.id, status: status(decided)}}
    end
  end

  defp status(%NodeGrant{status: :active}), do: :active
  defp status(%NodeGrant{}), do: :removed
  defp status(status) when status in [:absent, :removed], do: status

  @doc """
  Keeps a person's device out of one of the tenant's networks, for the person,
  and ends the place it has there. The actor is that person, and to any other it
  is `{:error, :not_found}`, as `absences/3` is. `"enrollment_id"` is as in
  `put_place/5`. See `Sixnet.Overlay.UserGrants.keep_out/4`.
  """
  @spec put_absence(Tenant.t(), Actor.t(), term(), term(), map()) :: {:ok, map()} | error()
  def put_absence(tenant, actor, network_id, id, attrs),
    do: place(tenant, actor, network_id, id, attrs, &Overlay.keep_out/4)

  @doc "Ends `put_absence/5`. See `Sixnet.Overlay.UserGrants.end_absence/4`."
  @spec end_absence(Tenant.t(), Actor.t(), term(), term(), map()) :: {:ok, map()} | error()
  def end_absence(tenant, actor, network_id, id, attrs),
    do: place(tenant, actor, network_id, id, attrs, &Overlay.end_absence/4)

  @doc """
  What a person keeps out of the tenant's networks, for that person alone: the
  actor must be the one named, and live. For anybody else it is
  `{:error, :not_found}`, whether or not there is such a person. See
  `Sixnet.Overlay.PlaceAbsence.of_person/2`.
  """
  @spec absences(Tenant.t(), Actor.t(), term()) :: {:ok, [PlaceAbsence.kept_out()]} | error()
  def absences(%Tenant{id: tenant_id} = tenant, %Actor{kind: "user", id: acting}, id) do
    with {:ok, id} <- Lookup.uuid(id),
         {:ok, ^id} <- Lookup.uuid(acting),
         {:ok, person} <- Lookup.live_person(tenant, id) do
      {:ok, Overlay.absences_of_person(tenant_id, person.id)}
    else
      _another_or_nobody -> {:error, :not_found}
    end
  end

  def absences(%Tenant{}, %Actor{}, _id), do: {:error, :not_found}

  defp place(%Tenant{} = tenant, %Actor{} = actor, network_id, id, attrs, decide) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, node} <- Lookup.node(tenant, id),
         {:ok, enrollment_id} <- enrollment_id(attrs) do
      %{actor | network_id: network.id}
      |> decide.(node, network, enrollment_id)
      |> released()
    end
  end

  # The key must be there: a body without one says of no claim that it is the one.
  defp enrollment_id(%{"enrollment_id" => nil}), do: {:ok, nil}
  defp enrollment_id(%{"enrollment_id" => id}), do: Params.uuid(id)
  defp enrollment_id(_attrs), do: {:error, :invalid}

  @doc """
  Whether `credential` is the one the node holds, for a client a node has
  presented it to. Answers who the node is, or `{:error, :invalid_credential}`:
  for a wrong or missing credential and for a revoked node alike.

  A node whose own networks are all closed is still who it says. `control_closed`
  is for the client to act on.

  It is never a 2xx for a claim that is over. That a claim is over is
  `verify_released/3`'s to say, and the two stay two calls.
  """
  @spec verify_credential(Tenant.t(), term(), term()) :: {:ok, map()} | error()
  def verify_credential(%Tenant{} = tenant, id, credential) do
    with {:ok, node} <- Lookup.past_node(tenant, id) do
      case admitted(node, credential) do
        :ok ->
          identity = tenant |> identity(node) |> Map.delete(:status)
          {:ok, Map.merge(identity, %{ok: true, node_id: node.id})}

        {:error, _why} ->
          {:error, :invalid_credential}
      end
    end
  end

  defp admitted(node, credential) when is_binary(credential),
    do: Overlay.admit_node_credential(node, credential)

  defp admitted(_node, _missing), do: {:error, :bad_credential}

  @doc """
  Whether `credential` is the one the node holds and the tenant has the node no
  more: its claim on it is over, because it let the node go or the node is
  revoked. For a client that a node asks whether it is done with it.

  A claim that has lapsed is not over, and nor is one made after an older one
  ended. Anything but a yes is refused as `verify_credential/3` refuses it, and
  so is the right credential of a node the tenant has: for a node's own
  credential and a tenant that has or had the node, one of the two says yes and
  the other does not.

  It answers of the calling tenant's claim alone, admits nothing and changes
  nothing. What it reads is to be kept for good (`Sixnet.Overlay.Nodes`, "What
  outlives a node", which names the one exception).
  """
  @spec verify_released(Tenant.t(), term(), term()) :: {:ok, map()} | error()
  def verify_released(%Tenant{} = tenant, id, credential) do
    with {:ok, node} <- Lookup.past_node(tenant, id) do
      # The credential first, so that a refusal costs the same whichever it is.
      if Overlay.confirms_node_credential?(node, credential) and node.status == :revoked,
        do: {:ok, %{node_id: node.id, released: true}},
        else: {:error, :invalid_credential}
    end
  end

  @doc """
  The node an overlay address is, in which of the tenant's networks. Only an
  address in use: one that a node has given up is nobody's.
  """
  @spec resolve(Tenant.t(), term()) :: {:ok, map()} | error()
  def resolve(%Tenant{id: tenant_id} = tenant, address) do
    with {:ok, address} <- Params.ipv6(address),
         {:ok, %{node: %Node{id: node_id}, grant: grant, organization: network}} <-
           Overlay.resolve_address(address),
         %Network{tenant_id: ^tenant_id} <- network,
         {:ok, node} <- Lookup.node(tenant, node_id) do
      {:ok, %{node_id: node.id, network_id: network.id, grant_id: grant.id, status: node.status}}
    else
      {:error, :invalid} -> {:error, :invalid}
      _unknown_or_not_its_own -> {:error, :not_found}
    end
  end

  @doc """
  How far an enrolment has got, and the node that joined with it. Nothing it
  was issued: the join material is answered once, when it is minted.
  """
  @spec enrollment(Tenant.t(), term()) :: {:ok, map()} | error()
  def enrollment(%Tenant{} = tenant, id) do
    with {:ok, enrollment} <- Lookup.enrollment(tenant, id) do
      {:ok,
       %{
         id: enrollment.id,
         status: enrollment.state,
         network_id: enrollment.organization_id,
         node_id: enrollment.node_id,
         machine_id: enrollment.machine_id,
         person_id: enrollment.user_id
       }}
    end
  end

  @doc """
  Takes an enrolment back, whether or not a device has used it: an open one is
  refused, and the node of one that was used is let go of as `release/4` does.
  Asking again answers the same. See `Sixnet.Overlay.cancel_enrollment/4`.

  `status` is `:revoked` wherever there is a node, and then says nothing of
  whether another tenant has it.
  """
  @spec cancel_enrollment(Tenant.t(), Actor.t(), term(), map()) :: {:ok, map()} | error()
  def cancel_enrollment(%Tenant{} = tenant, %Actor{} = actor, id, attrs) do
    reason = Params.reason(attrs, "revoked through the control API")

    with {:ok, enrollment} <- Lookup.enrollment(tenant, id),
         do: actor |> Overlay.cancel_enrollment(enrollment, tenant.id, reason) |> released()
  end

  defp released({:error, :node_not_claimed}), do: {:error, :not_found}

  defp released({:error, {:revocation_orgs_changed, _id}}),
    do: {:error, :machine_access_changed}

  defp released(result), do: result
end
