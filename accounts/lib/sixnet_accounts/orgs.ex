defmodule SixnetAccounts.Orgs do
  @moduledoc """
  Organisations and who is in them.

  Everybody has a personal organisation, made with their account. It is only a
  record here until their first device: `request_network/2` is what asks the
  control API for its network, because a network uses up an address prefix for
  good and an account that never joins a device should not.

  Every change takes the organisation's row first (`lock/1`), so the commands
  it writes for the control API are in the order the changes were made.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.NetworkBudget
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Slug
  alias SixnetAccounts.Repo

  @name_length 64

  @doc """
  Makes an account's personal organisation, with the account as its owner.
  Nothing is asked of the control API.
  """
  @spec create_personal(Account.t()) :: {:ok, Org.t()}
  def create_personal(%Account{} = account) do
    true = Repo.in_transaction?()
    org = insert_org(personal_name(account.label), personal: true)
    Repo.insert!(%Membership{org_id: org.id, account_id: account.id, role: :owner})
    {:ok, org}
  end

  # An address may hold marks that a name may not, because names are sent in
  # mails.
  defp personal_name(label) do
    name = label |> String.replace(~r/[\/:\p{C}]/u, "-") |> String.slice(0, @name_length)
    {first, rest} = String.split_at(name, 1)
    String.slice(String.upcase(first) <> rest, 0, @name_length)
  end

  # The random part makes a taken slug unlikely, and another try settles it.
  defp insert_org(name, fields, tries \\ 5) when tries > 0 do
    now = DateTime.utc_now()

    row =
      Map.merge(Map.new(fields), %{
        id: UUIDv7.generate(),
        name: name,
        slug: Slug.new(name),
        inserted_at: now,
        updated_at: now
      })

    case Repo.insert_all(Org, [row],
           on_conflict: :nothing,
           conflict_target: :slug,
           returning: true
         ) do
      {1, [org]} -> org
      {0, _taken} -> insert_org(name, fields, tries - 1)
    end
  end

  @doc "An account's personal organisation."
  @spec personal(Account.t()) :: Org.t()
  def personal(%Account{id: id}) do
    Repo.one!(
      from(o in Org,
        join: m in Membership,
        on: m.org_id == o.id,
        where: o.personal and m.account_id == ^id
      )
    )
  end

  @doc "The organisation's row, held until the transaction ends."
  @spec lock(Ecto.UUID.t()) :: Org.t()
  def lock(org_id) do
    true = Repo.in_transaction?()
    Repo.one!(from(o in Org, where: o.id == ^org_id, lock: "FOR NO KEY UPDATE"))
  end

  @doc """
  Asks for a personal organisation's network, and for its owner to be in it.
  Once asked, it is not asked again.

  Call it in the transaction that records the first device's enrolment, and
  deliver the organisation's lane once that has committed
  (`SixnetAccounts.Control.deliver/1`).
  """
  @spec request_network(Account.t()) ::
          {:ok, Org.t()} | {:error, :account_closed | :no_networks_left_today}
  def request_network(%Account{} = account) do
    true = Repo.in_transaction?()

    with {:ok, account} <- Accounts.lock_active(account.id) do
      case lock(personal(account).id) do
        %Org{network_requested_at: nil} = org -> request_network(org, account)
        org -> {:ok, org}
      end
    end
  end

  defp request_network(org, account) do
    with :ok <- NetworkBudget.reserve() do
      org =
        org
        |> Ecto.Changeset.change(network_requested_at: DateTime.utc_now())
        |> Repo.update!()

      actor = Commands.actor(account)
      Commands.put_network(org, actor)
      Commands.add_member(org, account, actor)
      {:ok, org}
    end
  end

  @typedoc """
  How an organisation's network stands:

    * `:none` - it has not been asked for;
    * `:in_force` - the control API has done everything asked of it;
    * `:taking_effect` - something is still on its way there;
    * `:no_room` - the control API has no prefix for it, and it is asked again;
    * `:held` - nothing is being sent until an operator has looked.
  """
  @type network_status :: :none | :in_force | :taking_effect | :no_room | :held

  @spec network_status(Org.t()) :: network_status()
  def network_status(%Org{network_requested_at: nil}), do: :none

  def network_status(%Org{id: id}) do
    case Commands.lane_status(id) do
      :empty -> :in_force
      status -> status
    end
  end
end
