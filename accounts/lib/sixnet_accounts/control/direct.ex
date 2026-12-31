defmodule SixnetAccounts.Control.Direct do
  @moduledoc """
  Calls to the control API made while a person waits for the answer, and that
  are no command in an organisation's lane: a refusal is theirs to read, and it
  holds up nothing else, pauses nothing and is not sent again later.

  Each names the person who is signed in, and says whether it only reads or may
  change something.
  """

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Commands

  # A change may take two tries of this.
  @call_ms 5_000

  @typedoc """
  Why a change was not made, or `:unsure`: there was no answer that says, and it
  may have been made. `:nothing_there` is the control API's own word that it has
  nothing by that path.
  """
  @type refusal ::
          :not_ready
          | :claim_changed
          | :not_a_member
          | :not_a_persons_device
          | :network_closed
          | :no_gateway
          | :link_place
          | :nothing_there
          | :refused
          | :unsure

  @refusals %{
    "claim_changed" => :claim_changed,
    "not_a_member" => :not_a_member,
    "not_a_persons_device" => :not_a_persons_device,
    "network_closed" => :network_closed,
    "no_gateway" => :no_gateway,
    "link_place" => :link_place
  }

  @doc "The longest that one try of a call is waited for."
  @spec call_ms() :: pos_integer()
  def call_ms, do: @call_ms

  @doc """
  Reads, in the account's name. `:not_found` is the control API's own word for
  it. Everything else that is not the answer is `:unknown`, a route it does not
  have among them.
  """
  @spec read(Account.t(), String.t()) :: {:ok, map()} | :not_found | :unknown
  def read(%Account{} = account, path) do
    call = %{method: :get, path: path, actor: Commands.actor(account), role: :read}

    case Client.call(call, timeout_ms: @call_ms) do
      {:ok, %Answer{status: 200, body: %{} = body}} -> {:ok, body}
      {:ok, %Answer{status: 404, error: "not_found"}} -> :not_found
      _no_answer_to_it -> :unknown
    end
  end

  @doc """
  Makes a change, in the account's name, under a key of its own that begins
  with `prefix`.

  It is sent once more, with its key, where the first had no answer or was told
  to try again. So only a call that may be repeated is made here. A repeat that
  finds the first done is given that one's answer.
  """
  @spec change(Account.t(), String.t(), map()) :: {:ok, map()} | {:error, refusal()}
  def change(%Account{} = account, prefix, call) do
    call =
      Map.merge(call, %{
        actor: Commands.actor(account),
        role: :manage,
        key: "#{prefix}:#{UUIDv7.generate()}"
      })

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
      {:ok, %Answer{status: 404, error: "not_found"}} -> {:error, :nothing_there}
      {:ok, %Answer{status: 422, error: "invalid"}} -> {:error, :refused}
      {:ok, %Answer{status: status}} when status in 400..499 -> {:error, unread(held_back)}
      {:error, {:paused, _reason}} -> {:error, held_back}
      _no_answer_to_it -> {:error, :unsure}
    end
  end

  defp unread(:unsure), do: :unsure
  defp unread(_nothing_sent_before), do: :refused
end
