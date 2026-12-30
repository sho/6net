defmodule SixnetAccounts.Orgs.Approval do
  @moduledoc """
  An organisation that asks for approval: a member's new device waits until an
  owner lets it in. This reads and turns the setting, lists the devices that
  wait, and lets one in.

  The control API keeps all of it (`control/README.md`, "Devices that wait for
  approval"), and nothing is copied here. So each change is one call made while
  the owner waits, and not a command in the organisation's lane: a refusal is
  the owner's to read, and holds up nothing else.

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

  Who turned the setting is written to the log, and nowhere else.
  """

  import Ecto.Query

  require Logger

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Repo

  # A change may take two tries of this.
  @call_ms 5_000

  @typedoc "A device that waits. `owner` is its person's label here."
  @type waiting :: %{
          node_id: Ecto.UUID.t(),
          name: String.t() | nil,
          owner: String.t(),
          enrollment_id: Ecto.UUID.t() | nil
        }

  @type error :: :not_found | :forbidden | :personal | :org_not_ready

  @typedoc """
  Why a change was not made, or `:unsure`: there was no answer, and it may have
  been made.
  """
  @type refusal ::
          :not_ready
          | :no_such_device
          | :claim_changed
          | :not_a_member
          | :not_a_persons_device
          | :network_closed
          | :no_gateway
          | :refused
          | :unsure

  @refusals %{
    "claim_changed" => :claim_changed,
    "not_a_member" => :not_a_member,
    "not_a_persons_device" => :not_a_persons_device,
    "network_closed" => :network_closed,
    "no_gateway" => :no_gateway
  }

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
    case ask(account, "/networks/#{org.id}") do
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
    with {:ok, %{"waiting" => rows}} when is_list(rows) <-
           ask(account, "/networks/#{org.id}/waiting"),
         {:ok, rows} <- readable(rows) do
      labels = Map.new(Orgs.members(org), &{&1.account_id, &1.label})
      shown(role, account, Enum.filter(rows, &is_map_key(labels, &1.owner)), labels)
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
    holders = holders(said)

    # One that no row here knows yet has just joined, and is not theirs to be
    # shown until one does. Nor is it to be told as not waiting.
    if Enum.all?(said, &is_map_key(holders, &1.node_id)),
      do: said |> Enum.filter(&(holders[&1.node_id] == id)) |> labelled(labels),
      else: :unknown
  end

  defp labelled(rows, labels), do: Enum.map(rows, &%{&1 | owner: labels[&1.owner]})

  defp holders(rows) do
    ids = Enum.map(rows, & &1.node_id)

    from(d in Device,
      where: d.node_id in ^ids and is_nil(d.removed_at),
      select: {d.node_id, d.account_id}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp ask(account, path) do
    call = %{method: :get, path: path, actor: Commands.actor(account), role: :read}

    case Client.call(call, timeout_ms: @call_ms) do
      {:ok, %Answer{status: 200, body: %{} = body}} -> {:ok, body}
      _no_answer_to_it -> :unknown
    end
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
           change(account, %{
             method: if(asks?, do: :put, else: :delete),
             path: "/networks/#{org.id}/device-approval",
             key: "apr:#{UUIDv7.generate()}"
           }) do
      if body["device_approval"] == asks?, do: {:ok, org}, else: {:error, :unsure}
    end
  end

  # No record is kept of who turned it, here or by the control API.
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
           change(account, %{
             method: :put,
             path: "/networks/#{org.id}/nodes/#{node_id}/place",
             body: %{"enrollment_id" => claim},
             key: "plc:#{UUIDv7.generate()}"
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

  # Sent once more, with its key, where the first had no answer or was told to
  # try again. Each of these calls may be repeated, and a repeat that finds the
  # first done is given that one's answer.
  defp change(account, call) do
    call = Map.merge(call, %{actor: Commands.actor(account), role: :manage})

    case Client.call(call, timeout_ms: @call_ms) do
      {:error, :no_answer} -> call |> again() |> decided(:unsure)
      {:ok, %Answer{status: 503, error: "retry"}} -> call |> again() |> decided(:not_ready)
      answer -> decided(answer, :not_ready)
    end
  end

  defp again(call), do: Client.call(call, timeout_ms: @call_ms)

  # `held_back` is what it is when the call was not taken up: it could not be
  # sent, or was refused by something before the route that would have read it.
  # Nothing was changed then, unless a try before this one may have changed it.
  defp decided(answer, held_back) do
    case answer do
      {:ok, %Answer{status: 200, body: %{} = body}} -> {:ok, body}
      {:ok, %Answer{status: 503, error: "retry"}} -> {:error, :refused}
      {:ok, %Answer{error: "idempotency_key_in_use"}} -> {:error, :unsure}
      {:ok, %Answer{status: 409, error: why}} -> {:error, Map.get(@refusals, why, :refused)}
      {:ok, %Answer{status: 404, error: "not_found"}} -> {:error, :refused}
      {:ok, %Answer{status: 422, error: "invalid"}} -> {:error, :refused}
      {:ok, %Answer{status: status}} when status in 400..499 -> {:error, unread(held_back)}
      {:error, {:paused, _reason}} -> {:error, held_back}
      _no_answer_to_it -> {:error, :unsure}
    end
  end

  defp unread(:unsure), do: :unsure
  defp unread(_nothing_sent_before), do: :refused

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
