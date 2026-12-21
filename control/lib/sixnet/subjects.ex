defmodule Sixnet.Subjects do
  @moduledoc """
  The machines, people and runtimes a client has told 6net about.

  A client pushes these: it puts a subject when one is created or renamed,
  removes it when it is gone, and adds or ends a person's membership of a
  network. 6net reads them to name a node, to check that a node's subject is
  in the network it is joining, and to work out which networks a person's
  devices belong in.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject

  @doc "The subject with this id, removed or not, or `nil`."
  @spec get(Ecto.UUID.t()) :: Subject.t() | nil
  def get(id) when is_binary(id), do: Repo.get(Subject, id)

  @doc """
  Creates the subject, or changes the label of the one with this id, and a
  computer's runner.

  Of an existing subject, the label changes, and so does a computer's runner
  when one is named: a computer is put before it is placed, with no runner,
  and again when it is placed or moved, naming the runner. Naming none leaves
  the runner it has. A client never takes a computer off its runner without
  ending it, which is a removal, so a put without one is never an unplacing,
  and a late or repeated put from before the placement must not undo it.

  One of another tenant, kind or network is not the subject the caller means:
  it is left as it is, and the answer is `{:error, :not_found}`. A computer's
  purpose is fixed when it is made: naming another one later is
  `{:error, :purpose_fixed}` and changes nothing, runner included, and naming
  none leaves it. Only a computer has a runner (`Subject.changeset/2`).

  Whose the id is gets decided by the statement that writes the row. Reading
  it first would leave a moment in which another tenant could take the id and
  have its record overwritten.
  """
  @spec put(map()) ::
          {:ok, Subject.t()} | {:error, :not_found | :purpose_fixed | Ecto.Changeset.t()}
  def put(%{} = attrs) do
    Repo.transact(fn ->
      with {:ok, subject} <- upsert(attrs),
           :ok <- same_purpose(subject, attrs[:purpose]) do
        {:ok, subject}
      end
    end)
  end

  # The statement leaves an existing row's purpose alone and returns the row.
  # A refusal here rolls back the statement, the runner it set included.
  defp same_purpose(%Subject{}, nil), do: :ok
  defp same_purpose(%Subject{purpose: purpose}, purpose), do: :ok
  defp same_purpose(%Subject{}, _another), do: {:error, :purpose_fixed}

  defp upsert(attrs) do
    same_subject =
      from(s in Subject,
        where: fragment("? IS NOT DISTINCT FROM EXCLUDED.tenant_id", s.tenant_id),
        where: fragment("? = EXCLUDED.kind", s.kind),
        where: fragment("? IS NOT DISTINCT FROM EXCLUDED.organization_id", s.organization_id),
        update: [
          set: [
            label: fragment("EXCLUDED.label"),
            handle: fragment("COALESCE(EXCLUDED.handle, ?)", s.handle),
            # Only a computer carries one, and the row is of the same kind.
            runner: fragment("COALESCE(EXCLUDED.runner, ?)", s.runner),
            updated_at: fragment("EXCLUDED.updated_at")
          ]
        ]
      )

    %Subject{}
    |> Subject.changeset(attrs)
    |> Repo.insert(
      on_conflict: same_subject,
      conflict_target: :id,
      returning: true,
      stale_error_field: :id
    )
    |> case do
      {:ok, subject} -> {:ok, subject}
      {:error, changeset} -> {:error, if(stale?(changeset), do: :not_found, else: changeset)}
    end
  end

  # The id was taken, and not by this subject.
  defp stale?(changeset), do: match?({_message, [stale: true]}, changeset.errors[:id])

  @doc "Marks the subject removed. A second call keeps the first time."
  @spec remove(Subject.t(), DateTime.t()) :: {:ok, Subject.t()}
  def remove(subject, at \\ DateTime.utc_now())
  def remove(%Subject{removed_at: %DateTime{}} = subject, _at), do: {:ok, subject}

  def remove(%Subject{} = subject, %DateTime{} = at),
    do: subject |> Ecto.Changeset.change(removed_at: at, handle: nil) |> Repo.update()

  @doc """
  The machines made for a computer, removed ones included, as a query: those in
  its own network that name it. A `computer_id` is not a reference, so a machine
  elsewhere that names it is not its.
  """
  @spec machines_of(Subject.t()) :: Ecto.Query.t()
  def machines_of(%Subject{kind: "computer"} = computer) do
    from(machine in Subject,
      where: machine.kind == "machine" and machine.computer_id == ^computer.id,
      where: machine.organization_id == ^computer.organization_id
    )
  end

  @doc """
  `:ok` while none of these subjects has been removed, held until the caller's
  transaction commits: a removal waits for it, and one that committed first is
  `{:error, :not_found}`.
  """
  @spec hold_live([Ecto.UUID.t()]) :: :ok | {:error, :not_found}
  def hold_live(ids) do
    live =
      Repo.all(
        from(s in Subject,
          where: s.id in ^ids and is_nil(s.removed_at),
          order_by: s.id,
          select: s.id,
          lock: "FOR SHARE"
        )
      )

    if length(live) == length(ids), do: :ok, else: {:error, :not_found}
  end

  @doc "Adds a person to a network, or restores a membership that had ended."
  @spec add_member(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, Membership.t()} | {:error, Ecto.Changeset.t()}
  def add_member(organization_id, user_id) do
    case Repo.get_by(Membership, organization_id: organization_id, user_id: user_id) do
      nil ->
        %Membership{}
        |> Membership.changeset(%{organization_id: organization_id, user_id: user_id})
        |> Repo.insert()

      %Membership{} = membership ->
        membership |> Ecto.Changeset.change(ended_at: nil) |> Repo.update()
    end
  end

  @doc "Ends a person's membership of a network. `:ok` when there was none."
  @spec end_member(Ecto.UUID.t(), Ecto.UUID.t(), DateTime.t()) :: :ok
  def end_member(organization_id, user_id, at \\ DateTime.utc_now()) do
    Repo.update_all(
      from(m in Membership,
        where: m.organization_id == ^organization_id and m.user_id == ^user_id
      ),
      set: [ended_at: at, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc "The live membership a person holds in a network, or `nil`."
  @spec live_membership(Ecto.UUID.t() | nil, Ecto.UUID.t() | nil) :: Membership.t() | nil
  def live_membership(nil, _user_id), do: nil
  def live_membership(_organization_id, nil), do: nil

  def live_membership(organization_id, user_id) do
    Repo.one(
      from(m in Membership,
        where:
          m.organization_id == ^organization_id and m.user_id == ^user_id and
            is_nil(m.ended_at)
      )
    )
  end

  @doc "The networks a person holds a live membership in, by name."
  @spec networks_of(Subject.t() | nil) :: [Network.t()]
  def networks_of(nil), do: []

  def networks_of(%Subject{id: user_id}) do
    Repo.all(
      from(network in Network,
        join: m in Membership,
        on: m.organization_id == network.id,
        where: m.user_id == ^user_id and is_nil(m.ended_at),
        order_by: network.name
      )
    )
  end

  @doc """
  The ids of the networks where any of these people holds a live membership,
  as a query. Whatever the network's state: a lock set built from it must
  hold a closed network's members too.
  """
  @spec live_organization_ids([Ecto.UUID.t()]) :: Ecto.Query.t()
  def live_organization_ids(user_ids) when is_list(user_ids) do
    from(m in Membership,
      where: m.user_id in ^user_ids and is_nil(m.ended_at),
      select: m.organization_id
    )
  end

  @doc """
  The ids of the closed networks where one of these people holds a membership
  the close itself ended, as a query: its `ended_at` is the network's
  `closed_at`, so a reopen will restore it.

  Such a membership still holds its person's place. A close revokes no node
  and ends no grant, so the reopen finds them whole. A membership ended
  before the close, or ended again since, is not here.
  """
  @spec closed_with_organization_ids([Ecto.UUID.t()]) :: Ecto.Query.t()
  def closed_with_organization_ids(user_ids) when is_list(user_ids) do
    from(m in Membership,
      join: network in Network,
      on: network.id == m.organization_id,
      where:
        m.user_id in ^user_ids and not is_nil(network.closed_at) and
          m.ended_at == network.closed_at,
      select: m.organization_id
    )
  end
end
