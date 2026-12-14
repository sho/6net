defmodule Sixnet.AccountsFixtures do
  @moduledoc """
  Networks, people, machines and memberships for tests: the records a client
  pushes before it asks for anything.
  """

  import Ecto.Query

  alias Sixnet.ActorHelpers
  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Subject

  defp unique, do: System.unique_integer([:positive])

  def organization_fixture(attrs \\ %{}) do
    n = unique()

    attrs =
      Map.merge(
        %{id: UUIDv7.generate(), name: "Test Network #{n}", slug: "net-#{n}"},
        Map.new(attrs)
      )

    Repo.insert!(
      struct!(Network, Map.take(attrs, [:id, :name, :slug, :overlay_prefix, :closed_at]))
    )
  end

  @doc "The platform network, made once."
  def system_org_fixture do
    case Repo.get(Network, Network.platform_id()) do
      %Network{} = network ->
        network

      nil ->
        Repo.insert!(%Network{id: Network.platform_id(), name: "6net", slug: "sixnet"},
          on_conflict: :nothing
        )

        Repo.get!(Network, Network.platform_id())
    end
  end

  def mark_organization_closed(%Network{id: id}, closed_at \\ DateTime.utc_now()) do
    {1, _} = Repo.update_all(from(n in Network, where: n.id == ^id), set: [closed_at: closed_at])
    Repo.get!(Network, id)
  end

  def user_fixture(attrs \\ %{}) do
    attrs = Map.new(attrs)
    label = attrs[:label] || local_part(attrs[:email]) || "person-#{unique()}"
    {:ok, user} = Subjects.put(%{id: attrs[:id] || UUIDv7.generate(), kind: "user", label: label})
    user
  end

  def workos_user_fixture(attrs \\ %{}), do: user_fixture(attrs)

  defp local_part(nil), do: nil
  defp local_part(email), do: email |> String.split("@") |> hd()

  def machine_fixture(attrs \\ %{}) do
    attrs = Map.new(attrs)

    organization_id =
      attrs[:organization_id] || (attrs[:organization] && attrs[:organization].id) ||
        organization_fixture().id

    {:ok, machine} =
      Subjects.put(%{
        id: attrs[:id] || UUIDv7.generate(),
        kind: "machine",
        label: attrs[:label] || attrs[:slug] || attrs[:hostname] || "machine-#{unique()}",
        organization_id: organization_id,
        computer_id: attrs[:computer_id]
      })

    machine
  end

  @doc """
  A membership. The role is the client's and is not stored; the test process
  remembers it so `scope_for_user/2` can say it on the actor, as a client
  would.
  """
  def organization_membership_fixture(
        %Network{id: id},
        %Subject{kind: "user"} = user,
        attrs \\ %{}
      ) do
    {:ok, membership} = Subjects.add_member(id, user.id)
    Process.put({:test_role, id, user.id}, Map.get(Map.new(attrs), :role, :member))
    membership
  end

  @doc "A person acting in a network with the role their membership fixture gave them."
  def scope_for_user(%Subject{kind: "user"} = user, %Network{id: id} = network, _surface \\ nil) do
    role = if Process.get({:test_role, id, user.id}) in [:admin, :owner], do: :manage, else: :read
    ActorHelpers.actor_for(user, network, role)
  end

  @doc "A person, a network they are a member of, and that person acting there as a manager."
  def workos_user_org_scope_fixture(user_attrs \\ %{}, org_attrs \\ %{}) do
    user = user_fixture(user_attrs)
    network = organization_fixture(org_attrs)
    organization_membership_fixture(network, user, %{role: :owner})
    ActorHelpers.actor_for(user, network, :manage)
  end
end
