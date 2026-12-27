defmodule SixnetAccounts.Cli.Enrolling do
  @moduledoc """
  `POST /cli/v1/devices`: enrolling the token's device, once, through the
  person's personal organisation.

  One enrolment covers every organisation a person is in: the control API
  gives a person's device an address in each of their networks, and adds or
  withdraws one as memberships change. A second enrolment of the same device
  would never be heard of, so a token that has a device answers
  `already_joined`. The personal organisation is the one nobody can be removed
  from, so leaving another never spoils an enrolment on its way.

  ## The steps

    1. **Record** (`record/4`). In one transaction: the account is `active`,
       the token live and without a device, the account's enrolling is not
       held, and the limits allow it. The try is written down under the CLI's
       idempotency key, and the personal network is asked for if this is the
       first device.
    2. **Settle.** For up to 10 seconds, every lane that has an unfinished
       command naming this person, or closing an organisation they are or
       were in, is delivered. Looking only at their organisations now would
       miss the one they have just been removed from.
       * If a removal or a closure among them is still undelivered, the answer
         is 503 `not_ready`, and nothing is minted.
       * The personal network and the person's membership of it must be in
         force too, or the answer is 503 `not_ready`.
       * An addition elsewhere that is still on its way does not stop it. Its
         organisation is marked `pending`, and the address follows.
    3. **Minting.** `POST /networks/N/members/P/enrollments`, under the key
       `enrol:<token id>:<attempt>`, with the `claim_expires_in` that makes
       the device's sign-in lapse (`SixnetAccounts.Cli.DeviceExpiry`). If the
       answer is lost it is sent once more with the same key, and then the
       answer is 503 `retry`.
    4. **Check again.** In one transaction that takes the account's row and
       then the token's, as ending a token does, the try's key and when it
       expires are written down, and then the account and the token are read.
       Ending the token either comes before, and the material is dropped, the
       answer is 401 and, if the account is still active, enrolling is held
       until the key expires; or it comes after, and finds the key, and holds
       enrolling itself. It cannot fall between.
    5. **Answer.** The control API's `enrollment` object, its eight fields and
       nothing else, is passed on as it came. It is never stored or logged
       here.

  The CLI repeats a lost answer with the same idempotency key, and is given
  the same material: the try, its attempt number and so its key to the
  control API are the same.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Alarm
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Repo

  require Logger

  @fields ~w(enrollment_id preauth_key nonce head_url expires_at gateway_addr gateway_port gateway_ca)
  @settle_ms 10_000
  # Once nothing stops the enrolment, how long additions elsewhere are given.
  @additions_ms 3_000
  @daily_limit 20
  @device_limit 25
  @key_minutes 10

  # Ten seconds; less in the tests, which wait for it to run out.
  defp settle_ms,
    do: Application.get_env(:sixnet_accounts, __MODULE__, [])[:settle_ms] || @settle_ms

  @doc "The fields of the join material, as every client product receives them."
  def fields, do: @fields

  @doc "How many enrolments one account may begin in a day."
  def daily_limit, do: @daily_limit

  @doc "How many devices one account may have."
  def device_limit, do: @device_limit

  @type error ::
          :invalid_idempotency_key
          | :invalid_label
          | :token_ended
          | :account_closed
          | :already_joined
          | {:held, DateTime.t()}
          | :too_many_enrolments
          | :too_many_devices
          | :no_networks_left_today
          | :not_ready
          | :retry

  @type answer :: %{String.t() => term()}

  @doc "Enrols the token's device. See the module's documentation for the steps."
  @spec enrol(Account.t(), CliToken.t(), term(), term()) :: {:ok, answer()} | {:error, error()}
  def enrol(%Account{} = account, %CliToken{} = token, label, key) do
    deadline = System.monotonic_time(:millisecond) + settle_ms()

    with {:ok, key} <- check_key(key),
         {:ok, label} <- check_label(label),
         {:ok, enrolment, personal} <- record(account.id, token.id, label, key),
         {:ok, pending} <- settle(account.id, personal, deadline, false),
         {:ok, material} <- mint(account, personal, enrolment),
         :ok <- minted(account.id, token.id, enrolment, material) do
      {:ok,
       %{
         "version" => 1,
         "enrollment" => material,
         "networks" => networks(account.id, pending)
       }}
    end
  end

  # What the control API accepts as a key, and no more.
  defp check_key(key) when is_binary(key) and byte_size(key) in 1..200 do
    if key =~ ~r/\A[\x21-\x7e]+\z/, do: {:ok, key}, else: {:error, :invalid_idempotency_key}
  end

  defp check_key(_other), do: {:error, :invalid_idempotency_key}

  defp check_label(label) do
    case DeviceAuth.label(label) do
      {:ok, label} -> {:ok, label}
      {:error, _reason} -> {:error, :invalid_label}
    end
  end

  ## 1. Record

  @doc false
  @spec record(Ecto.UUID.t(), Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, Enrolment.t(), Org.t()} | {:error, error()}
  def record(account_id, token_id, label, key) do
    Repo.transact(fn ->
      with {:ok, account} <- Accounts.lock_active(account_id),
           {:ok, token} <- Tokens.lock_live(token_id),
           :ok <- no_device(token),
           :ok <- not_held(account),
           {:ok, enrolment} <- attempt(account, token, label, key),
           {:ok, personal} <- Orgs.request_network(account) do
        {:ok, {enrolment, personal}}
      end
    end)
    |> case do
      {:ok, {enrolment, personal}} -> {:ok, enrolment, personal}
      error -> error
    end
  end

  defp no_device(%CliToken{node_id: nil}), do: :ok
  defp no_device(%CliToken{}), do: {:error, :already_joined}

  defp not_held(account) do
    case Tokens.held_until(account) do
      nil -> :ok
      until -> {:error, {:held, until}}
    end
  end

  # The same key is the same try, and is not counted again.
  defp attempt(account, token, label, key) do
    case Repo.one(from(e in Enrolment, where: e.cli_token_id == ^token.id and e.key == ^key)) do
      %Enrolment{} = enrolment ->
        {:ok, enrolment}

      nil ->
        with :ok <- room_today(account), :ok <- room_for_devices(account) do
          attempt =
            (Repo.one(
               from(e in Enrolment, where: e.cli_token_id == ^token.id, select: max(e.attempt))
             ) || 0) + 1

          {:ok,
           Repo.insert!(%Enrolment{
             account_id: account.id,
             cli_token_id: token.id,
             key: key,
             attempt: attempt,
             label: label,
             started_at: DateTime.utc_now()
           })}
        end
    end
  end

  # Counted under the account's row, which every enrolment holds `FOR SHARE`;
  # two at once may each take the last place, which is one over at most.
  defp room_today(account) do
    since = DateTime.add(DateTime.utc_now(), -1, :day)

    count =
      Repo.aggregate(
        from(e in Enrolment, where: e.account_id == ^account.id and e.started_at > ^since),
        :count
      )

    if count < @daily_limit, do: :ok, else: {:error, :too_many_enrolments}
  end

  defp room_for_devices(account) do
    count =
      Repo.aggregate(
        from(d in Device, where: d.account_id == ^account.id and is_nil(d.removed_at)),
        :count
      )

    if count < @device_limit, do: :ok, else: {:error, :too_many_devices}
  end

  ## 2. Settle

  @typedoc """
  What stands between the person and an enrolment:

    * `blocking` - lanes with a removal or a closure, or the personal lane,
      that are not in force;
    * `pending` - organisations whose addition is still on its way;
    * `lanes` - every lane that has something for the person.
  """
  @type readiness :: %{
          blocking: [Ecto.UUID.t()],
          pending: [Ecto.UUID.t()],
          lanes: [Ecto.UUID.t()]
        }

  @doc false
  @spec readiness(Ecto.UUID.t(), Org.t()) :: readiness()
  def readiness(account_id, %Org{id: personal}) do
    ever_in = from(m in Membership, where: m.account_id == ^account_id, select: m.org_id)

    commands =
      Repo.all(
        from(c in Command,
          where: c.state in ^Command.unfinished() and c.kind != :remove_person,
          where:
            c.account_id == ^account_id or c.lane == ^personal or
              (c.kind == :close_network and c.org_id in subquery(ever_in)),
          select: %{lane: c.lane, kind: c.kind}
        )
      )

    removals = Command.removals()

    blocking =
      for c <- commands, c.lane == personal or c.kind in removals, uniq: true, do: c.lane

    %{
      blocking: blocking,
      pending: commands |> Enum.map(& &1.lane) |> Enum.uniq() |> Kernel.--(blocking),
      lanes: commands |> Enum.map(& &1.lane) |> Enum.uniq()
    }
  end

  defp settle(account_id, personal, deadline, additions_given?) do
    status = readiness(account_id, personal)
    left = deadline - System.monotonic_time(:millisecond)

    cond do
      State.paused?() ->
        {:error, :not_ready}

      status.blocking == [] and (status.pending == [] or additions_given?) ->
        {:ok, status.pending}

      left <= 0 ->
        if status.blocking == [], do: {:ok, status.pending}, else: {:error, :not_ready}

      status.blocking == [] ->
        Control.deliver(status.lanes, min(left, @additions_ms))
        settle(account_id, personal, deadline, true)

      true ->
        wait = min(left, @additions_ms)

        if Control.deliver(status.lanes, wait) == :taking_effect do
          # A lane another worker holds, or one waiting to be tried again.
          Process.sleep(min(200, max(deadline - System.monotonic_time(:millisecond), 0)))
        end

        settle(account_id, personal, deadline, false)
    end
  end

  ## 3. Mint

  defp mint(account, personal, enrolment, tries \\ 2) do
    call = %{
      method: :post,
      path: "/networks/#{personal.id}/members/#{account.id}/enrollments",
      body: %{"label" => enrolment.label, "claim_expires_in" => DeviceExpiry.claim_expires_in()},
      key: "enrol:#{enrolment.cli_token_id}:#{enrolment.attempt}",
      actor: Commands.actor(account)
    }

    case Client.call(call) do
      {:ok, %Answer{status: 201, body: %{"enrollment" => %{} = material}}} ->
        if Enum.all?(@fields, &Map.has_key?(material, &1)),
          do: {:ok, Map.take(material, @fields)},
          else: unrecognised(201, nil)

      # A lost answer, or one that may be: the same key once more.
      {:error, :no_answer} when tries > 1 ->
        mint(account, personal, enrolment, tries - 1)

      {:ok, %Answer{status: status}} when status >= 500 and tries > 1 ->
        mint(account, personal, enrolment, tries - 1)

      {:error, :no_answer} ->
        {:error, :retry}

      {:ok, %Answer{status: status}} when status >= 500 ->
        {:error, :retry}

      # The first try is still being made there.
      {:ok, %Answer{status: 409, error: "idempotency_key_in_use"}} ->
        {:error, :retry}

      {:ok, %Answer{status: 409, error: "no_gateway"}} ->
        Alarm.sound(:no_gateway, network: personal.id)
        {:error, :not_ready}

      {:ok, %Answer{status: status}} when status in [401, 429] ->
        State.pause("the credential was refused (#{status}) while enrolling")
        {:error, :not_ready}

      # The membership is not there yet, or not any more.
      {:ok, %Answer{status: 404, error: "not_found"}} ->
        {:error, :not_ready}

      {:ok, %Answer{status: status, error: error}} ->
        unrecognised(status, error)

      {:error, {:paused, _reason}} ->
        {:error, :not_ready}
    end
  end

  # Only the status and the error's name: never the body.
  defp unrecognised(status, error) do
    Logger.error("an enrolment was not made: #{status} #{error || "unnamed"}")
    {:error, :not_ready}
  end

  ## 4. Check again

  # Under the account's row and the token's, taken in the order everything
  # that ends a token takes them (`Tokens.revoke/2`, `Tokens.revoke_all/1`),
  # so an ending is wholly before this or wholly after it. One after reads
  # the key written here and holds enrolling. For one before, the key is
  # written and enrolling held here, and the material dropped. A repeat
  # keeps the first key's times.
  defp minted(account_id, token_id, enrolment, material) do
    now = DateTime.utc_now()

    expires_at =
      case DateTime.from_iso8601(to_string(material["expires_at"])) do
        {:ok, at, _offset} -> at
        _other -> DateTime.add(now, @key_minutes, :minute)
      end

    {:ok, result} =
      Repo.transact(fn ->
        :ok = Tokens.lock_account(account_id)
        token = Repo.one!(from(t in CliToken, where: t.id == ^token_id, lock: "FOR UPDATE"))

        Repo.update_all(
          from(e in Enrolment, where: e.id == ^enrolment.id and is_nil(e.minted_at)),
          set: [minted_at: now, expires_at: expires_at]
        )

        active? =
          Repo.exists?(from(a in Account, where: a.id == ^account_id and a.state == :active))

        cond do
          active? and Tokens.live?(token_id) ->
            {:ok, :ok}

          # A closing account's keys are refused by the control API itself.
          active? ->
            Tokens.hold_outstanding(token, now)
            {:ok, {:error, :token_ended}}

          true ->
            {:ok, {:error, :token_ended}}
        end
      end)

    result
  end

  ## 5. Answer

  defp networks(account_id, pending) do
    account = Repo.get!(Account, account_id)

    for {org, _role} <- Orgs.list(account), org.network_requested_at != nil do
      %{
        "id" => org.id,
        "slug" => org.slug,
        "name" => org.name,
        "prefix" => org.prefix,
        "pending" => org.id in pending or org.prefix == nil
      }
    end
  end
end
