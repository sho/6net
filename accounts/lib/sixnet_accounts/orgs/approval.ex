defmodule SixnetAccounts.Orgs.Approval do
  @moduledoc """
  An organisation that asks for approval: a member's new device waits until an
  owner lets it in. This reads and turns the setting, lists the devices that
  wait, and lets one in.

  The control API keeps all of it (`control/README.md`, "Devices that wait for
  approval"), and nothing is copied here. So each change is one call made while
  the owner waits (`SixnetAccounts.Control.Direct`), and not a command in the
  organisation's lane.

  ## Who may do what

  An owner reads the whole list, turns the setting and lets devices in, their
  own among them. A member reads whether the organisation asks, and which of
  their own devices wait. That is decided here, from this service's own rows,
  before anything is asked, and a member's list is cut to their devices by
  those rows, whatever was answered. Only a device of a live member's is let
  in. Any other id is `:no_such_device`, and nothing is sent about it.

  A personal organisation does not ask: it is where its person's devices are
  read from (`SixnetAccounts.Cli.Devices`).

  Every call names the person who is signed in, and says whether it only reads.

  ## What is passed on

  The control API answers `active` or `absent` when a device is let in. Both
  are `:ok` here, and which it was does not leave this module: nothing here says
  that a person keeps a device of theirs out.

  An answer that cannot be read is `:unknown`, and never an empty list or a
  setting that is off. A `control/` without these routes is answered for in
  the same way.

  Who turned the setting, and who gave a device its place by letting it in, the
  control API records: the organisation's activity tells it
  (`SixnetAccounts.Orgs.Inspection`). Here the setting has a line in the log,
  also where no answer says that it was turned.
  """

  import Ecto.Query

  require Logger

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Direct
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Repo

  @typedoc "A device that waits. `owner` is its person's label here."
  @type waiting :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          owner: String.t(),
          enrollment_id: Ecto.UUID.t() | nil
        }

  @type error :: :not_found | :forbidden | :personal | :org_not_ready

  @type refusal :: :no_such_device | Direct.refusal()

  ## Reading

  @doc """
  Whether the organisation asks for approval, and the devices that wait: all of
  them for an owner, and their own for a member. Each is `:unknown` where the
  control API did not say.
  """
  @spec read(Account.t(), String.t()) ::
          {:ok, Org.t(), :owner | :member,
           %{asks: boolean() | :unknown, waiting: [waiting()] | :unknown}}
          | {:error, error()}
  def read(%Account{} = account, slug) do
    with {:ok, org, role} <- shared(account, slug) do
      {:ok, org, role, standing(account, org, role)}
    end
  end

  defp standing(account, org, role) do
    case Direct.read(account, "/networks/#{org.id}") do
      {:ok, %{"device_approval" => true}} ->
        %{asks: true, waiting: waiting(account, org, role)}

      # Nothing waits where nothing is asked.
      {:ok, %{"device_approval" => false}} ->
        %{asks: false, waiting: []}

      _not_said ->
        %{asks: :unknown, waiting: :unknown}
    end
  end

  defp waiting(account, org, role) do
    with rows when is_list(rows) <- everybodys(account, org) do
      labels = Map.new(Orgs.members(org), &{&1.account_id, &1.label})
      shown(role, account, Enum.filter(rows, &is_map_key(labels, &1.owner)), labels)
    end
  end

  @doc """
  Whether a device of the account's waits in the organisation, which the caller
  knows them to be a member of. No other device is told of.
  """
  @spec waits?(Account.t(), Org.t(), Ecto.UUID.t()) :: boolean() | :unknown
  def waits?(%Account{id: id} = account, %Org{} = org, node_id) do
    with rows when is_list(rows) <- everybodys(account, org),
         do: Enum.any?(rows, &(&1.node_id == node_id and &1.owner == id))
  end

  # The whole list, `owner` still an account's id.
  defp everybodys(account, org) do
    with {:ok, %{"waiting" => rows}} when is_list(rows) <-
           Direct.read(account, "/networks/#{org.id}/waiting"),
         {:ok, rows} <- readable(rows) do
      rows
    else
      _not_said -> :unknown
    end
  end

  # One row that cannot be read is a device that would be missing from the list.
  defp readable(rows) do
    read = Enum.map(rows, &row/1)
    if :unread in read, do: :error, else: {:ok, read}
  end

  defp row(%{"node_id" => node, "owner" => %{"id" => owner}, "enrollment_id" => claim} = row) do
    with {:ok, node} <- Ecto.UUID.cast(node),
         {:ok, owner} <- Ecto.UUID.cast(owner),
         {:ok, claim} <- claim(claim) do
      %{node_id: node, name: name(row["name"]), owner: owner, enrollment_id: claim}
    else
      _no_id -> :unread
    end
  end

  defp row(_other), do: :unread

  defp name(name) when is_binary(name) and name != "", do: name
  defp name(_none), do: nil

  defp shown(:owner, _account, rows, labels), do: labelled(rows, labels)

  defp shown(_member, %Account{id: id}, rows, labels) do
    said = Enum.filter(rows, &(&1.owner == id))
    held = held(said)
    whose = Enum.map(said, &theirs?(held[&1.node_id], &1, id))

    # One that no row here knows yet has just joined, and is not theirs to be
    # shown until one does. Nor is it to be told as not waiting.
    if :unknown in whose,
      do: :unknown,
      else: labelled(for({row, true} <- Enum.zip(said, whose), do: row), labels)
  end

  # Whether a listed device is the account's, by the row here. A row marked
  # removed still says whose the claim it was written for is.
  defp theirs?(%Device{removed_at: nil, account_id: owner}, _row, id), do: owner == id

  defp theirs?(%Device{account_id: id, enrollment_id: claim}, %{enrollment_id: claim}, id)
       when is_binary(claim),
       do: true

  defp theirs?(_no_row_or_another_claims, _row, _id), do: :unknown

  defp labelled(rows, labels), do: Enum.map(rows, &%{&1 | owner: labels[&1.owner]})

  defp held(rows) do
    ids = Enum.map(rows, & &1.node_id)
    Map.new(Repo.all(from(d in Device, where: d.node_id in ^ids)), &{&1.node_id, &1})
  end

  ## Changing

  @doc """
  Has the organisation ask for approval, or stop asking. Owners only. When it
  stops, the devices that wait come in. Nil, for a form that says neither, is
  `:refused` to an owner, and to anybody else what they are told of any other.
  """
  @spec put(Account.t(), String.t(), boolean() | nil) ::
          {:ok, Org.t()} | {:error, error() | refusal()}
  def put(%Account{} = account, slug, asks?) when is_boolean(asks?) or is_nil(asks?) do
    with {:ok, org} <- owned(account, slug),
         {:ok, asks?} <- said_setting(asks?) do
      org |> turn(account, asks?) |> logged(org, account, asks?)
    end
  end

  defp said_setting(nil), do: {:error, :refused}
  defp said_setting(asks?), do: {:ok, asks?}

  defp turn(org, account, asks?) do
    with {:ok, body} <-
           Direct.change(account, "apr", %{
             method: if(asks?, do: :put, else: :delete),
             path: "/networks/#{org.id}/device-approval"
           }) do
      if body["device_approval"] == asks?, do: {:ok, org}, else: {:error, :unsure}
    end
  end

  # The control API records who turned it. This has the tries it did not answer too.
  defp logged(result, org, account, asks?) do
    what = "device approval of organisation #{org.id} turned #{if asks?, do: "on", else: "off"}"

    case result do
      {:ok, _org} ->
        Logger.info("#{what} by account #{account.id}")

      {:error, :unsure} ->
        Logger.info("#{what} by account #{account.id}: no answer says whether it was done")

      {:error, _not_done} ->
        :ok
    end

    result
  end

  @doc """
  Lets a member's device in. Owners only. `claim` is the `enrollment_id` it was
  listed with, as the page's form gives it back: empty where that was null. If
  the device has been signed in anew since, it is not let in on that word.
  """
  @spec let_in(Account.t(), String.t(), term(), term()) ::
          {:ok, Org.t()} | {:error, error() | refusal()}
  def let_in(%Account{} = account, slug, node_id, claim) do
    with {:ok, org} <- owned(account, slug),
         {:ok, node_id} <- members_device(org, node_id),
         {:ok, claim} <- said_claim(claim),
         {:ok, body} <-
           Direct.change(account, "plc", %{
             method: :put,
             path: "/networks/#{org.id}/nodes/#{node_id}/place",
             body: %{"enrollment_id" => claim}
           }) do
      if body["status"] in ["active", "absent"], do: {:ok, org}, else: {:error, :unsure}
    end
  end

  defp members_device(org, node_id) do
    with {:ok, id} <- Ecto.UUID.cast(node_id),
         true <-
           Repo.exists?(
             from(d in Device,
               join: m in subquery(Orgs.live()),
               on: m.account_id == d.account_id and m.org_id == ^org.id,
               where: d.node_id == ^id and is_nil(d.removed_at)
             )
           ) do
      {:ok, id}
    else
      _none -> {:error, :no_such_device}
    end
  end

  defp said_claim(""), do: {:ok, nil}

  defp said_claim(text) when is_binary(text),
    do: with(:error <- claim(text), do: {:error, :refused})

  defp said_claim(_other), do: {:error, :refused}

  defp claim(nil), do: {:ok, nil}
  defp claim(id), do: Ecto.UUID.cast(id)

  ## Who asks

  defp owned(account, slug) do
    with {:ok, org, role} <- shared(account, slug),
         do: if(role == :owner, do: {:ok, org}, else: {:error, :forbidden})
  end

  defp shared(account, slug) do
    case Orgs.for_member(account, slug) do
      {:ok, %Org{personal: true}, _role} -> {:error, :personal}
      {:ok, %Org{prefix: nil}, _role} -> {:error, :org_not_ready}
      found_or_not -> found_or_not
    end
  end
end
