defmodule SixnetAccounts.Cli.Absences do
  @moduledoc """
  Keeping a device out of one organisation, and letting it back: its person's
  choice, and nobody else's.

  The control API keeps the choice (`control/README.md`, "A device its person
  keeps out"), and it is not copied here. So it is read when its person asks,
  and each change is one call made while they wait
  (`SixnetAccounts.Control.Direct`).

  ## Who

  Everything here is about the account's own device, by this service's row for
  it, in a shared organisation that the account is a member of. For any other
  device nothing is sent, and the answer is the same whoever has it. The control
  API is told who is signed in and holds them to be the device's person as well.

  No list of what somebody keeps out is given for anybody but themselves:
  `read/2` asks for the account's own, and there is no argument to ask for
  another's.

  ## Which claim

  A change names the enrolment that made the claim on the device, so that it is
  not made about a later one. It is the one in the row here. Where the row does
  not say, it is the one the control API names in the account's own network, if
  the same answer says that the device is the account's. Where that does not say
  either, nothing is sent: a change that names no enrolment would be about
  whichever claim has none. What the page's form gives back only tells whether
  the page is out of date, and is never sent.

  ## Not in a person's own network

  A personal organisation is where this service learns that a device is there at
  all (`SixnetAccounts.Control.Events`). So a device is never kept out of it, and
  is kept out of another only once it is listed there. Otherwise one that is in
  no network would be taken for one that is gone.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Shares
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.Direct
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Approval
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Repo

  @typedoc """
  How a device stands in an organisation, for its person:

    * `:kept_out` - they keep it out;
    * `{:in, address}` - it is in;
    * `:lapsed` - it has its place, and its sign-in has expired;
    * `:waiting` - it waits for an owner to let it in;
    * `:out` - none of these. It is on its way in, or the organisation has it out;
    * `:not_ready` - the organisation's network is not made yet;
    * `:unknown` - the control API did not say.
  """
  @type standing ::
          :kept_out | {:in, String.t()} | :lapsed | :waiting | :out | :not_ready | :unknown

  @typedoc """
  A device and its shared organisations. `claim` is what a form gives back.
  `orgs` is `:unknown` where the control API did not say what the person keeps
  out. `elsewhere` is how many open organisations it is kept out of that they are
  not in now. `changeable` is whether it may be kept out of any: one that is
  `:not_joined_yet` may only be let back, and one that is `:being_removed`
  neither.
  """
  @type shown :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          claim: String.t(),
          changeable: :yes | :being_removed | :not_joined_yet,
          orgs: [%{org: Org.t(), standing: standing()}] | :unknown,
          elsewhere: non_neg_integer()
        }

  @type refusal ::
          :no_such_device
          | :not_found
          | :personal
          | :org_not_ready
          | :being_removed
          | :not_joined_yet
          | :claim_unknown
          | Direct.refusal()

  ## Reading

  @doc "One of the account's devices, and how it stands in each shared organisation of theirs."
  @spec read(Account.t(), term()) :: {:ok, shown()} | {:error, :no_such_device}
  def read(%Account{} = account, node_id) do
    with {:ok, device} <- own(account, node_id) do
      orgs = for {org, _role} <- Orgs.list(account), not org.personal, do: org
      kept_out = kept_out(account, device)

      {:ok,
       %{
         node_id: device.node_id,
         name: device.name,
         claim: device.enrollment_id || "",
         changeable: changeable(account, device),
         orgs:
           if(kept_out == :unknown,
             do: :unknown,
             else: standings(account, orgs, device, kept_out)
           ),
         elsewhere: if(kept_out == :unknown, do: 0, else: elsewhere(orgs, kept_out))
       }}
    end
  end

  # A closed organisation is none to join again.
  defp elsewhere(orgs, kept_out) do
    others = MapSet.difference(kept_out, MapSet.new(orgs, & &1.id))
    ids = MapSet.to_list(others)
    closed = from(o in Org, where: o.id in ^ids and not is_nil(o.closed_at))
    MapSet.size(others) - Repo.aggregate(closed, :count)
  end

  # The networks the account keeps the device out of. One row that cannot be
  # read is a choice of theirs that would be missing.
  defp kept_out(%Account{id: id} = account, %Device{node_id: node_id}) do
    with {:ok, %{"absences" => rows}} when is_list(rows) <-
           Direct.read(account, "/people/#{id}/absences"),
         read = Enum.map(rows, &absence/1),
         false <- :unread in read do
      for {network, ^node_id} <- read, into: MapSet.new(), do: network
    else
      _not_said -> :unknown
    end
  end

  defp absence(%{"network_id" => network, "node_id" => node}) do
    with {:ok, network} <- Ecto.UUID.cast(network),
         {:ok, node} <- Ecto.UUID.cast(node) do
      {network, node}
    else
      :error -> :unread
    end
  end

  defp absence(_other), do: :unread

  defp standings(account, orgs, device, kept_out) do
    # Each takes two calls at most.
    limit = 2 * Direct.call_ms() + 1_000

    orgs
    |> Task.async_stream(&standing(account, &1, device, kept_out),
      timeout: limit,
      on_timeout: :kill_task
    )
    |> Enum.zip_with(orgs, fn
      {:ok, standing}, org -> %{org: org, standing: standing}
      {:exit, _reason}, org -> %{org: org, standing: :unknown}
    end)
  end

  defp standing(account, %Org{} = org, %Device{node_id: node_id}, kept_out) do
    cond do
      org.id in kept_out -> :kept_out
      is_nil(org.prefix) -> :not_ready
      true -> there(account, org, node_id)
    end
  end

  defp there(%Account{id: id} = account, org, node_id) do
    case Direct.read(account, "/networks/#{org.id}/nodes/#{node_id}") do
      # It is listed still, with the address it keeps.
      {:ok,
       %{
         "node_id" => ^node_id,
         "owner" => %{"kind" => "user", "id" => ^id},
         "claim_lapsed" => true
       }} ->
        :lapsed

      {:ok,
       %{
         "node_id" => ^node_id,
         "owner" => %{"kind" => "user", "id" => ^id},
         "address" => address
       }}
      when is_binary(address) ->
        {:in, address}

      :not_found ->
        case Approval.waits?(account, org, node_id) do
          true -> :waiting
          false -> :out
          :unknown -> :unknown
        end

      _not_said ->
        :unknown
    end
  end

  ## Changing

  @doc """
  Keeps the account's device out of an organisation, and withdraws what it
  shares there. `claim` is what the page's form gave back (`read/2`). Where no
  answer says whether it was done, what the account keeps out is read once.

  Returns the organisation, and the lanes that closing its shares was written
  to, to be delivered.
  """
  @spec keep_out(Account.t(), term(), term(), term()) ::
          {:ok, Org.t(), [Ecto.UUID.t()]} | {:error, refusal()}
  def keep_out(%Account{} = account, node_id, slug, claim) do
    with {:ok, org, device} <- put(account, node_id, slug, claim, true),
         do: {:ok, org, Shares.withdraw_kept_out(account, org.id, device.node_id)}
  end

  @doc """
  No longer keeps the account's device out of an organisation. It has there what
  it would have had: its place, or a wait for one. Nothing it shared there is
  shared again.
  """
  @spec let_back(Account.t(), term(), term(), term()) :: {:ok, Org.t()} | {:error, refusal()}
  def let_back(%Account{} = account, node_id, slug, claim) do
    with {:ok, org, _device} <- put(account, node_id, slug, claim, false), do: {:ok, org}
  end

  defp put(account, node_id, slug, said, absent?) do
    with {:ok, device} <- own(account, node_id),
         {:ok, org} <- shared(account, slug),
         :ok <- may(changeable(account, device), absent?),
         :ok <- up_to_date(device, said),
         {:ok, claim} <- claim(account, device),
         :ok <- set(account, device, org, claim, absent?) do
      {:ok, org, device}
    end
  end

  defp set(account, device, org, claim, absent?) do
    call = %{
      method: if(absent?, do: :put, else: :delete),
      path: "/networks/#{org.id}/nodes/#{device.node_id}/absence",
      body: %{"enrollment_id" => claim}
    }

    case Direct.change(account, "abs", call) do
      {:ok, %{"absent" => ^absent?}} -> :ok
      {:error, why} when why != :unsure -> {:error, why}
      _not_known when absent? -> read_back(account, device, org)
      _not_known -> {:error, :unsure}
    end
  end

  # No answer said whether the device is kept out now. If what the account keeps
  # out says that it is, it is, and what it shares is withdrawn as after any other.
  defp read_back(account, device, org) do
    case kept_out(account, device) do
      :unknown -> {:error, :unsure}
      kept_out -> if org.id in kept_out, do: :ok, else: {:error, :unsure}
    end
  end

  # One that is not listed in its person's own network may still be let back.
  defp may(:yes, _absent?), do: :ok
  defp may(:not_joined_yet, false), do: :ok
  defp may(why_not, _absent?), do: {:error, why_not}

  defp own(%Account{id: id}, node_id) do
    with {:ok, node_id} <- Ecto.UUID.cast(node_id),
         %Device{} = device <-
           Repo.one(
             from(d in Device,
               where: d.node_id == ^node_id and d.account_id == ^id and is_nil(d.removed_at)
             )
           ) do
      {:ok, device}
    else
      _none -> {:error, :no_such_device}
    end
  end

  defp shared(account, slug) do
    case Orgs.for_member(account, slug) do
      {:ok, %Org{personal: true}, _role} -> {:error, :personal}
      {:ok, %Org{prefix: nil}, _role} -> {:error, :org_not_ready}
      {:ok, org, _role} -> {:ok, org}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  defp changeable(account, device) do
    personal = Orgs.personal(account)

    listed? =
      from(a in DeviceAddress, where: a.org_id == ^personal.id and a.node_id == ^device.node_id)

    cond do
      Commands.removing_device?(personal, device) -> :being_removed
      not Repo.exists?(listed?) -> :not_joined_yet
      true -> :yes
    end
  end

  defp up_to_date(%Device{enrollment_id: claim}, said),
    do: if(said == (claim || ""), do: :ok, else: {:error, :claim_changed})

  defp claim(_account, %Device{enrollment_id: claim}) when is_binary(claim), do: {:ok, claim}

  defp claim(%Account{id: id} = account, %Device{node_id: node_id}) do
    path = "/networks/#{Orgs.personal(account).id}/nodes/#{node_id}"

    with {:ok, %{"node_id" => ^node_id, "owner" => %{"kind" => "user", "id" => ^id}} = node} <-
           Direct.read(account, path),
         %{enrollment_id: claim} when is_binary(claim) <- Devices.claim(node) do
      {:ok, claim}
    else
      _not_said -> {:error, :claim_unknown}
    end
  end
end
