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
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Network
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
    |> Ecto.Changeset.validate_format(:slug, ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/)
    |> Ecto.Changeset.unique_constraint(:slug)
    |> Ecto.Changeset.unique_constraint(:id, name: :networks_pkey)
    |> Repo.insert()
  end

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

  @doc "Reopens a closed network, restoring the memberships the close ended."
  @spec reopen_network(Tenant.t(), term()) :: {:ok, Network.t()} | error()
  def reopen_network(%Tenant{} = tenant, id) do
    with {:ok, network} <- get_network(tenant, id) do
      case Overlay.reopen_network(network) do
        {:error, :not_closed} -> get_network(tenant, id)
        other -> other
      end
    end
  end

  ## People

  @doc "Creates the person with this id, or changes their label."
  @spec put_person(Tenant.t(), term(), map()) :: {:ok, Subject.t()} | error()
  def put_person(%Tenant{} = tenant, id, attrs) do
    with {:ok, id} <- Lookup.uuid(id) do
      Subjects.put(%{id: id, kind: "user", label: attrs["label"], tenant_id: tenant.id})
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
  Its kind and its network never change. A computer may name its `purpose`,
  `site_runtime` for the one that runs the network's Sites, which never changes
  either: `{:error, :purpose_fixed}`.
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
  Removes a machine, runtime or computer. A machine's nodes are revoked and
  its open enrolments refused, in one transaction with the removal.
  """
  @spec remove_subject(Tenant.t(), Actor.t(), term(), term()) :: {:ok, Subject.t()} | error()
  def remove_subject(%Tenant{} = tenant, %Actor{} = actor, network_id, id) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, subject} <- subject(tenant, network, id) do
      case subject do
        %Subject{kind: "machine", computer_id: nil} ->
          Overlay.remove_machine(%{actor | network_id: network.id}, subject)

        %Subject{} ->
          Subjects.remove(subject)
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
  is true, which revokes those nodes once the new key is minted: an enrolment
  that fails leaves them as they were. Each call mints a new key; one that is
  never used expires.
  """
  @spec enroll_machine(Tenant.t(), Actor.t(), term(), term(), map()) ::
          {:ok, %{enrollment: map(), replaced: [Ecto.UUID.t()]}} | error()
  def enroll_machine(%Tenant{} = tenant, %Actor{} = actor, network_id, id, attrs) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, %Subject{kind: "machine", computer_id: nil, removed_at: nil} = machine} <-
           subject(tenant, network, id),
         {:ok, _gateway} <- Overlay.ensure_gateway(network),
         {:ok, done} <-
           Overlay.enroll_machine(
             %{actor | network_id: network.id},
             %{machine_id: machine.id, name: nil},
             enrol_options(attrs)
           ) do
      {:ok, Map.take(done, [:enrollment, :replaced])}
    else
      {:ok, %Subject{}} -> {:error, :not_found}
      other -> other
    end
  end

  defp enrol_options(attrs) do
    reason =
      if is_binary(attrs["reason"]), do: [reason: String.slice(attrs["reason"], 0, 500)], else: []

    [replace: attrs["replace"] == true] ++ reason
  end

  @doc """
  Mints the join material for a device of a person who is a member of the
  network. `"label"` names the device.
  """
  @spec enroll_person(Tenant.t(), Actor.t(), term(), term(), map()) ::
          {:ok, %{enrollment: map()}} | error()
  def enroll_person(%Tenant{} = tenant, %Actor{} = actor, network_id, person_id, attrs) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, person} <- Lookup.live_person(tenant, person_id),
         {:ok, label} <- device_label(attrs["label"]),
         {:ok, gateway} <- Overlay.ensure_gateway(network),
         {:ok, minted} <-
           Overlay.create_enrollment_for_user(%{actor | network_id: network.id}, person, label) do
      {:ok, %{enrollment: Overlay.join_material(minted, gateway)}}
    else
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

  @doc "The nodes holding an address in the network, with their owner, address and last-seen time."
  @spec list_nodes(Tenant.t(), term()) :: {:ok, [map()]} | error()
  def list_nodes(%Tenant{} = tenant, network_id) do
    with {:ok, network} <- get_network(tenant, network_id) do
      {:ok, Overlay.machines_for_display(network)}
    end
  end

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
    reason =
      if is_binary(attrs["reason"]),
        do: String.slice(attrs["reason"], 0, 500),
        else: "revoked through the control API"

    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, node} <- Lookup.revocable_node(tenant, node_id) do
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

  defp network_kind(kind) when kind in @network_kinds, do: {:ok, kind}
  defp network_kind(_other), do: {:error, :invalid}
end
