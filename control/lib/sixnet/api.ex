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
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants.Tenant

  @network_kinds ~w(machine runtime computer)

  @type error :: {:error, :not_found | :invalid | atom() | Ecto.Changeset.t()}

  ## Networks

  @doc """
  Creates the network with this id, or renames it.

  A new network needs a name and a slug and is given its address prefix. The
  slug is fixed from then on, because every name in the network hangs under
  it; sending a different one later is `{:error, :slug_fixed}`.
  """
  @spec put_network(Tenant.t(), Ecto.UUID.t(), map()) ::
          {:ok, :created | :updated, Network.t()} | error()
  def put_network(%Tenant{} = tenant, id, attrs) do
    with {:ok, id} <- uuid(id) do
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
        with {:ok, network} <- insert_network(tenant, id, attrs),
             {:ok, _prefix} <- Overlay.prefix(network) do
          {:ok, Repo.get!(Network, id)}
        end
      end)

    with {:ok, network} <- result, do: {:ok, :created, network}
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
  def get_network(%Tenant{id: tenant_id}, id) do
    with {:ok, id} <- uuid(id),
         %Network{} = network <- Repo.get_by(Network, id: id, tenant_id: tenant_id) do
      {:ok, network}
    else
      _missing -> {:error, :not_found}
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
    with {:ok, id} <- uuid(id), :ok <- free_or_own(tenant, id, "user") do
      Subjects.put(%{id: id, kind: "user", label: attrs["label"], tenant_id: tenant.id})
    end
  end

  @doc """
  Removes a person: ends every membership they hold, which withdraws the
  addresses their nodes held, then marks them removed.
  """
  @spec remove_person(Tenant.t(), term()) :: {:ok, Subject.t()} | error()
  def remove_person(%Tenant{} = tenant, id) do
    with {:ok, person} <- person(tenant, id) do
      for network <- Subjects.networks_of(person) do
        {:ok, _ended} = Overlay.end_membership(person, network)
      end

      Subjects.remove(person)
    end
  end

  ## Members

  @spec add_member(Tenant.t(), term(), term()) :: {:ok, Membership.t()} | error()
  def add_member(%Tenant{} = tenant, network_id, person_id) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, person} <- live_person(tenant, person_id) do
      Overlay.add_membership(person, network)
    end
  end

  @doc "Ends a membership. One that is not there is `{:error, :not_found}`."
  @spec end_member(Tenant.t(), term(), term()) :: {:ok, Membership.t()} | error()
  def end_member(%Tenant{} = tenant, network_id, person_id) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, person} <- person(tenant, person_id) do
      case Overlay.end_membership(person, network) do
        {:error, :membership_not_found} -> {:error, :not_found}
        other -> other
      end
    end
  end

  ## Machines, runtimes and computers

  @doc """
  Creates a machine, runtime or computer in a network, or changes its label.
  Its kind and its network never change.
  """
  @spec put_subject(Tenant.t(), term(), term(), map()) :: {:ok, Subject.t()} | error()
  def put_subject(%Tenant{} = tenant, network_id, id, attrs) do
    with {:ok, network} <- get_network(tenant, network_id),
         {:ok, id} <- uuid(id),
         {:ok, kind} <- network_kind(attrs["kind"]),
         :ok <- free_or_own(tenant, id, kind, network.id) do
      Subjects.put(%{
        id: id,
        kind: kind,
        label: attrs["label"],
        organization_id: network.id,
        computer_id: attrs["computer_id"],
        runner: attrs["runner"],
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

  ## Lookups

  defp person(%Tenant{id: tenant_id}, id) do
    with {:ok, id} <- uuid(id),
         %Subject{} = person <- Repo.get_by(Subject, id: id, tenant_id: tenant_id, kind: "user") do
      {:ok, person}
    else
      _missing -> {:error, :not_found}
    end
  end

  defp live_person(tenant, id) do
    case person(tenant, id) do
      {:ok, %Subject{removed_at: nil} = person} -> {:ok, person}
      _removed_or_missing -> {:error, :not_found}
    end
  end

  defp subject(%Tenant{id: tenant_id}, %Network{id: network_id}, id) do
    with {:ok, id} <- uuid(id),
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

  # An id is free, or already this tenant's subject of the same kind (and
  # network). Anything else is `:not_found`: the id is someone else's.
  defp free_or_own(tenant, id, kind, network_id \\ nil) do
    case Repo.get(Subject, id) do
      nil ->
        :ok

      %Subject{tenant_id: tid, kind: ^kind, organization_id: ^network_id} when tid == tenant.id ->
        :ok

      %Subject{} ->
        {:error, :not_found}
    end
  end

  defp network_kind(kind) when kind in @network_kinds, do: {:ok, kind}
  defp network_kind(_other), do: {:error, :invalid}

  defp uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :not_found}
    end
  end
end
