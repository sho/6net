defmodule Sixnet.Api do
  @moduledoc """
  What a tenant may do to its own records: the operations behind the control
  API.

  Every function takes the tenant first and finds records through it. A
  record another tenant owns, or one no tenant owns, answers
  `{:error, :not_found}`, the same as one that does not exist, so a tenant
  learns nothing about ids that are not its own.

  The client has already decided that its person or agent may do this. The
  actor it names is recorded and not interpreted.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Api.Lookup
  alias Sixnet.Api.Params
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Repo
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  @network_kinds ~w(machine runtime computer)

  @type error :: {:error, :not_found | :invalid | atom() | Ecto.Changeset.t()}

  ## Networks

  @doc """
  Creates the network with this id, or renames it.

  A new network needs a name and a slug and is given its address prefix. The
  slug is fixed from then on, because every name in the network hangs under
  it; sending a different one later is `{:error, :slug_fixed}`.

  A new slug may not have the form of an id (`Network.slug_of_id_form?/1`). A
  device reads the name of an organization as an id or as a slug by its form,
  never as both (`idWord` in the client's forwarder). Only a new slug is
  asked: a call that repeats the slug that is stored renames, whatever its
  form.

  A tenant that has made as many networks as it may, closed ones included, is
  `{:error, :network_limit}`, and can still rename the ones it has. When the
  installation has no prefix left for anyone it is
  `{:error, :prefix_space_exhausted}`. Neither leaves a network behind.
  """
  @spec put_network(Tenant.t(), Ecto.UUID.t(), map()) ::
          {:ok, :created | :updated, Network.t()} | error()
  def put_network(%Tenant{} = tenant, id, attrs) do
    with {:ok, id} <- Lookup.uuid(id) do
      case Repo.get(Network, id) do
        nil ->
          create_network(tenant, id, attrs)

        %Network{tenant_id: tenant_id} = network when tenant_id == tenant.id ->
          rename(network, attrs)

        %Network{} ->
          {:error, :not_found}
      end
    end
  end

  defp create_network(tenant, id, attrs) do
    result =
      Repo.transact(fn ->
        with :ok <- Tenants.lock_networks(tenant),
             false <- Repo.exists?(from(n in Network, where: n.id == ^id)),
             :ok <- Tenants.network_room(tenant),
             {:ok, network} <- insert_network(tenant, id, attrs),
             {:ok, _prefix} <- Overlay.prefix(network) do
          {:ok, {:created, Repo.get!(Network, id)}}
        else
          # The same call, sent twice at once: the other made it while this one
          # waited, so it is there now and is not one network too many.
          true -> {:ok, :made_meanwhile}
          {:error, reason} -> {:error, reason}
        end
      end)

    case result do
      {:ok, {:created, network}} -> {:ok, :created, network}
      {:ok, :made_meanwhile} -> put_network(tenant, id, attrs)
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert_network(tenant, id, attrs) do
    %Network{id: id, tenant_id: tenant.id}
    |> Ecto.Changeset.cast(attrs, [:name, :slug])
    |> Ecto.Changeset.validate_required([:name, :slug])
    |> Ecto.Changeset.validate_length(:name, max: 200)
    |> Ecto.Changeset.validate_format(:slug, Network.slug_format())
    |> Ecto.Changeset.validate_change(:slug, &not_an_id/2)
    |> Ecto.Changeset.unique_constraint(:slug)
    |> Ecto.Changeset.unique_constraint(:id, name: :networks_pkey)
    |> Repo.insert()
  end

  defp not_an_id(:slug, slug) do
    if Network.slug_of_id_form?(slug), do: [slug: "has the form of an id"], else: []
  end

  # The slug sent is compared with the one stored and is not judged: only a new
  # one is.
  defp rename(%Network{} = network, attrs) do
    case attrs do
      %{"slug" => slug} when slug != network.slug ->
        {:error, :slug_fixed}

      _same_or_absent ->
        network
        |> Ecto.Changeset.cast(attrs, [:name])
        |> Ecto.Changeset.validate_required([:name])
        |> Ecto.Changeset.validate_length(:name, max: 200)
        |> Repo.update()
        |> case do
          {:ok, network} -> {:ok, :updated, network}
          {:error, changeset} -> {:error, changeset}
        end
    end
  end

  @spec get_network(Tenant.t(), term()) :: {:ok, Network.t()} | error()
  defdelegate get_network(tenant, id), to: Lookup, as: :network

  @doc "Where the network's nodes dial its gateway, or nil until one is placed there."
  @spec gateway(Network.t()) :: %{address: String.t(), port: pos_integer()} | nil
  def gateway(%Network{id: id}) do
    case Overlay.gateway_endpoint(id) do
      {:ok, endpoint} -> Map.take(endpoint, [:address, :port])
      {:error, :no_gateway} -> nil
    end
  end

  @doc """
  Closes a network. Its members' and machines' nodes keep their credentials
  and addresses but the network carries nothing until it is reopened. Closing
  a closed network changes nothing and answers it as it is.
  """
  @spec close_network(Tenant.t(), term()) :: {:ok, Network.t()} | error()
  def close_network(%Tenant{} = tenant, id) do
    with {:ok, network} <- get_network(tenant, id) do
      case Overlay.close_network(network) do
        {:error, :already_closed} -> get_network(tenant, id)
        other -> other
      end
    end
  end

  @doc """
  Reopens a closed network, restoring the memberships the close ended. Each
  machine and runtime registered there is given its place, if it has none.
  """
  @spec reopen_network(Tenant.t(), term()) :: {:ok, Network.t()} | error()
  def reopen_network(%Tenant{} = tenant, id) do
    with {:ok, network} <- get_network(tenant, id) do
      case Overlay.reopen_network(network) do
        {:error, :not_closed} -> get_network(tenant, id)
        other -> other
      end
    end
  end

  @doc """
  Has the network ask for approval before a person's device has a place in it, or
  stop asking, by `actor`. One that is so already changes nothing and is answered
  as it is. See `Sixnet.Overlay.DeviceApproval`.
  """
  @spec put_device_approval(Tenant.t(), Actor.t(), term(), boolean()) ::
          {:ok, Network.t()} | error()
  def put_device_approval(%Tenant{} = tenant, %Actor{} = actor, id, asks?) do
    with {:ok, network} <- get_network(tenant, id),
         do: Overlay.put_device_approval(%{actor | network_id: network.id}, network, asks?)
  end

  ## People

  @doc "Creates the person with this id, or changes their label."
  @spec put_person(Tenant.t(), term(), map()) :: {:ok, Subject.t()} | error()
  def put_person(%Tenant{} = tenant, id, attrs) do
    with {:ok, id} <- Lookup.uuid(id) do
      Subjects.put(%{
        id: id,
        kind: "user",
        label: attrs["label"],
        handle: attrs["handle"],
        tenant_id: tenant.id
      })
    end
  end

  @doc """
  Removes a person: ends every membership they hold, which withdraws the
  addresses their nodes held, and marks them removed, all or nothing.
  """
  @spec remove_person(Tenant.t(), term()) :: {:ok, Subject.t()} | error()
  def remove_person(%Tenant{} = tenant, id) do
    with {:ok, person} <- Lookup.person(tenant, id), do: Overlay.remove_person(person)
  end

  ## Members

  @spec add_member(Tenant.t(), term(), term()) :: {:ok, Membership.t()} | error()
  def add_member(%Tenant{} = tenant, network_id, person_id) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, person} <- Lookup.live_person(tenant, person_id) do
      Overlay.add_membership(person, network)
    end
  end

  @doc "Ends a membership. One that is not there is `{:error, :not_found}`."
  @spec end_member(Tenant.t(), term(), term()) :: {:ok, Membership.t()} | error()
  def end_member(%Tenant{} = tenant, network_id, person_id) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, person} <- Lookup.person(tenant, person_id) do
      case Overlay.end_membership(person, network) do
        {:error, :membership_not_found} -> {:error, :not_found}
        other -> other
      end
    end
  end

  ## Machines, runtimes and computers

  @doc """
  Creates a machine, runtime or computer in a network, or changes its label.
  Its kind and its network never change. A computer may name the `runner` it is
  placed on, and a later put that names another moves it; one that names none
  leaves it placed (`Sixnet.Subjects.put/1`). A computer may name its
  `purpose`, `site_runtime` for the one that runs the network's Sites, which
  never changes either: `{:error, :purpose_fixed}`.
  """
  @spec put_subject(Tenant.t(), term(), term(), map()) :: {:ok, Subject.t()} | error()
  def put_subject(%Tenant{} = tenant, network_id, id, attrs) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, id} <- Lookup.uuid(id),
         {:ok, kind} <- network_kind(attrs["kind"]) do
      Subjects.put(%{
        id: id,
        kind: kind,
        label: attrs["label"],
        organization_id: network.id,
        computer_id: attrs["computer_id"],
        runner: attrs["runner"],
        purpose: attrs["purpose"],
        tenant_id: tenant.id
      })
    end
  end

  @doc """
  Removes a machine, runtime or computer. Its nodes are revoked and its open
  enrolments ended, in one transaction with the removal: a computer's are those
  of every machine made for it. Removing one again finishes what was left.
  """
  @spec remove_subject(Tenant.t(), Actor.t(), term(), term()) :: {:ok, Subject.t()} | error()
  def remove_subject(%Tenant{} = tenant, %Actor{} = actor, network_id, id) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, subject} <- subject(tenant, network, id) do
      case subject do
        %Subject{kind: "machine", computer_id: nil} ->
          Overlay.remove_machine(%{actor | network_id: network.id}, subject)

        %Subject{} ->
          Overlay.remove_subject(%{actor | network_id: network.id}, subject)
      end
    end
  end

  ## Nodes

  @doc """
  Mints the join material for a machine: the one-time key its connector
  joins with, the head to dial and the gateway to exchange with. It is
  returned once and not stored.

  A machine that already has a live node is
  `{:error, {:machine_has_live_node, %{node_ids: ids}}}` unless `"replace"`
  is true. Then `replaces` names them, and they are revoked once a device has
  joined with the new key: until then, and if none does, they are as they were.
  `replaced` is always `[]`, since nothing is revoked by this call. Each call
  mints a new key; one that is never used expires.

  A closed network is `{:error, :organization_closed}`, with nothing minted and
  no node revoked, as it is for a computer's machine (`enroll_computer/5`).
  """
  @spec enroll_machine(Tenant.t(), Actor.t(), term(), term(), map()) ::
          {:ok, %{enrollment: map(), replaced: [], replaces: [Ecto.UUID.t()]}} | error()
  def enroll_machine(%Tenant{} = tenant, %Actor{} = actor, network_id, id, attrs) do
    with :ok <- no_claim_expiry(attrs),
         {:ok, %Network{closed_at: closed_at} = network} <- get_network(tenant, network_id),
         {:ok, %Subject{kind: "machine", computer_id: nil, removed_at: nil} = machine} <-
           subject(tenant, network, id),
         nil <- closed_at,
         {:ok, _gateway} <- Overlay.ensure_gateway(network),
         {:ok, done} <-
           Overlay.enroll_machine(
             %{actor | network_id: network.id},
             %{machine_id: machine.id, name: nil},
             enrol_options(attrs)
           ) do
      {:ok, Map.take(done, [:enrollment, :replaced, :replaces])}
    else
      {:ok, %Subject{}} -> {:error, :not_found}
      %DateTime{} -> {:error, :organization_closed}
      other -> other
    end
  end

  defp enrol_options(attrs) do
    [replace: attrs["replace"] == true] ++ given_reason(attrs)
  end

  defp given_reason(%{"reason" => reason}) when is_binary(reason) and reason != "",
    do: [reason: String.slice(reason, 0, 500)]

  defp given_reason(_attrs), do: []

  ## A computer's nodes

  # The client asks for these as its computer does, at each boot until it has
  # joined, and when it retires one. A computer's machine is refused everywhere
  # else, so that nothing but the computer's own join can give it a node.

  @doc """
  Enrols a computer's machine, `"machine_id"`, or says that it need not be.

  `"node_key"` is the key the guest holds, if it holds one. When that is the key
  of the machine's live node and the node finished joining through this call,
  the answer is `{:kept, node_id}`: nothing is minted and nothing changes.
  Otherwise it is `{:minted, join_material}`. The machine's live nodes are then
  revoked, with `"reason"`, and its enrolments nobody has used are ended, so
  asking again leaves one that works.

  The old nodes go before the new key is made, so a guest never holds one
  beside a live node: if the head then refuses, the computer has neither until
  the call is made again. See `Sixnet.Overlay.enroll_computer/5`.
  """
  @spec enroll_computer(Tenant.t(), Actor.t(), term(), term(), map()) ::
          {:ok, {:kept, Ecto.UUID.t()} | {:minted, map()}} | error()
  def enroll_computer(%Tenant{} = tenant, %Actor{} = actor, network_id, id, attrs) do
    with :ok <- no_claim_expiry(attrs),
         {:ok, %Network{closed_at: closed_at} = network} <- get_network(tenant, network_id),
         {:ok, %Subject{removed_at: nil} = computer} <- computer(tenant, network, id),
         computer_id = computer.id,
         {:ok, %Subject{kind: "machine", computer_id: ^computer_id, removed_at: nil} = machine} <-
           subject(tenant, network, attrs["machine_id"]),
         {:ok, node_key} <- node_key(attrs["node_key"]),
         nil <- closed_at do
      Overlay.enroll_computer(
        %{actor | network_id: network.id},
        network,
        computer,
        machine,
        [node_key: node_key] ++ given_reason(attrs)
      )
    else
      {:ok, %Subject{}} -> {:error, :not_found}
      %DateTime{} -> {:error, :organization_closed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp node_key(key) when key in [nil, ""], do: {:ok, nil}
  defp node_key(key) when is_binary(key), do: {:ok, key}
  defp node_key(_other), do: {:error, :invalid}

  @doc """
  Revokes every live node of a computer and ends the enrolments nobody has used,
  and leaves the computer and its machine as they are. Answers the ids of the
  nodes that its machines had and the tenant has no longer, whichever call let
  them go, so the same call answers the same again. A computer that has been
  removed, or whose network is closed, is still retired by this.
  """
  @spec revoke_computer_nodes(Tenant.t(), Actor.t(), term(), term(), map()) ::
          {:ok, [Ecto.UUID.t()]} | error()
  def revoke_computer_nodes(%Tenant{} = tenant, %Actor{} = actor, network_id, id, attrs) do
    reason = Params.reason(attrs, "the computer's nodes were revoked through the control API")

    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, computer} <- computer(tenant, network, id) do
      actor = %{actor | network_id: network.id}
      machines = Subjects.machines_of(computer)

      machines
      |> order_by([machine], machine.id)
      |> Repo.all()
      |> Enum.reduce_while(:ok, fn machine, :ok ->
        case Overlay.revoke_computer_nodes(actor, network, machine, reason) do
          {:ok, _node_ids} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        :ok -> {:ok, NodeClaims.let_go(machines, tenant.id)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Whether a machine, runtime or computer has been on the network. `seen_since`
  is whether a live node of its joined or was heard from after `"since"`, or at
  all without one, and `last_seen_at` is when one was last heard from.
  """
  @spec presence(Tenant.t(), term(), term(), map()) ::
          {:ok, %{seen_since: boolean(), last_seen_at: DateTime.t() | nil}} | error()
  def presence(%Tenant{} = tenant, network_id, id, params) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, subject} <- subject(tenant, network, id),
         {:ok, since} <- since(params["since"]) do
      %{joined_at: joined_at, last_seen_at: last_seen_at} = Overlay.subject_presence(subject)

      {:ok,
       %{
         seen_since: Enum.any?([joined_at, last_seen_at], &after?(&1, since)),
         last_seen_at: last_seen_at
       }}
    end
  end

  defp since(nil), do: {:ok, nil}
  defp since(at), do: Params.time(at)

  defp after?(nil, _since), do: false
  defp after?(%DateTime{}, nil), do: true
  defp after?(%DateTime{} = at, since), do: DateTime.after?(at, since)

  @doc """
  Mints the join material for a device of a person who is a member of the
  network. `"label"` names the device.

  Anybody else is `{:error, :not_found}`, and no gateway is placed for them. So
  is everybody while the network is closed: the close ended their memberships.
  `{:error, :organization_closed}` is for a member whose network closed while
  the head was making the key.

  `"claim_expires_in"`, whole seconds, gives the tenant's claim on the device
  an expiry that long after the device joins or is attached with this
  material (`Sixnet.Overlay.ClaimExpiry`). Without it the claim never lapses.
  """
  @spec enroll_person(Tenant.t(), Actor.t(), term(), term(), map()) ::
          {:ok, %{enrollment: map()}} | error()
  def enroll_person(%Tenant{} = tenant, %Actor{} = actor, network_id, person_id, attrs) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, person} <- Lookup.live_person(tenant, person_id),
         {:ok, label} <- device_label(attrs["label"]),
         {:ok, expiry} <- claim_expires_in(attrs),
         %Membership{} <- Subjects.live_membership(network.id, person.id),
         {:ok, gateway} <- Overlay.ensure_gateway(network),
         {:ok, minted} <-
           Overlay.create_enrollment_for_user(
             %{actor | network_id: network.id},
             person,
             label,
             expiry
           ) do
      {:ok, %{enrollment: Overlay.join_material(minted, gateway)}}
    else
      nil -> {:error, :not_found}
      {:error, :subject_not_in_organization} -> {:error, :not_found}
      other -> other
    end
  end

  defp device_label(label) when is_binary(label) do
    case String.trim(label) do
      "" -> {:error, :invalid}
      trimmed -> {:ok, String.slice(trimmed, 0, 100)}
    end
  end

  defp device_label(_other), do: {:error, :invalid}

  # Ten years. The column is a 32-bit integer, and nobody means longer.
  @max_claim_seconds 10 * 365 * 86_400

  defp claim_expires_in(%{"claim_expires_in" => seconds})
       when is_integer(seconds) and seconds in 1..@max_claim_seconds//1,
       do: {:ok, [claim_expires_in: seconds]}

  defp claim_expires_in(%{"claim_expires_in" => nil}), do: {:ok, []}
  defp claim_expires_in(%{"claim_expires_in" => _other}), do: {:error, :invalid}
  defp claim_expires_in(_attrs), do: {:ok, []}

  # Only a person's device has a claim that lapses. A machine, a runtime or a
  # computer is unattended, and nobody is there to sign in again.
  defp no_claim_expiry(%{"claim_expires_in" => given}) when not is_nil(given),
    do: {:error, :claim_expiry_not_allowed}

  defp no_claim_expiry(_attrs), do: :ok

  @doc """
  Revokes one of the tenant's nodes that the network carries. The node loses
  its place in every network of the tenant's at once: a revocation is about the
  machine. A device another tenant has too stays in that one's networks, and the
  tenant is not told so. Revoking a revoked node answers it as it is. The
  platform's gateway is in the network too and is not the tenant's to revoke.
  """
  @spec revoke_node(Tenant.t(), Actor.t(), term(), term(), map()) ::
          {:ok, Overlay.Node.t()} | error()
  def revoke_node(%Tenant{} = tenant, %Actor{} = actor, network_id, node_id, attrs) do
    reason = Params.reason(attrs, "revoked through the control API")

    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, node} <- Lookup.past_node(tenant, node_id) do
      case Overlay.revoke_node(%{actor | network_id: network.id}, node, network, reason) do
        {:error, :node_not_in_organization} -> {:error, :not_found}
        other -> other
      end
    end
  end

  ## Lookups

  defp subject(%Tenant{id: tenant_id}, %Network{id: network_id}, id) do
    with {:ok, id} <- Lookup.uuid(id),
         %Subject{} = subject <-
           Repo.one(
             from(s in Subject,
               where:
                 s.id == ^id and s.tenant_id == ^tenant_id and s.organization_id == ^network_id and
                   s.kind in ^@network_kinds
             )
           ) do
      {:ok, subject}
    else
      _missing -> {:error, :not_found}
    end
  end

  # Removed or not.
  defp computer(tenant, network, id) do
    case subject(tenant, network, id) do
      {:ok, %Subject{kind: "computer"} = computer} -> {:ok, computer}
      _another_or_none -> {:error, :not_found}
    end
  end

  defp network_kind(kind) when kind in @network_kinds, do: {:ok, kind}
  defp network_kind(_other), do: {:error, :invalid}
end
