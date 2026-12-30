defmodule Sixnet.Idempotency do
  @moduledoc """
  Runs a tenant's call once per key, and answers a repeat with the first
  answer.

  A key is spent by a call that took effect. One that was refused leaves
  nothing in force, so its key stays free and the same call may be sent again.

  ## `:atomic`

  The key, the change and the answer commit in one transaction. A process
  that dies part way leaves none of them, and the retry runs as if for the
  first time; a reply lost after the commit is answered from the key.

  ## `:claimed`

  Some calls cannot run inside a transaction. An enrolment asks the head for a
  key part way through; a node's revocation lets go of its locks and starts
  again when the networks it must lock have changed. They commit a claim on the
  key first, run, and then write the answer. If the process dies in between, or
  the call raises, whether it took effect is not known, so a retry is
  `:in_progress` until the claim is five minutes old, and then runs again. Text
  the database turns down is no raise here: `SixnetWeb.Api.Reply` answers it as
  a refusal, and the key is free at once.

  Use it only where running twice is safe, whether the first run died or was
  refused: an enrolment nobody received expires unused and one that failed ends
  what it began, and a revoked node is answered as it is.

  ## `:recorded`

  A claimed call that writes all it writes in one last transaction, and records
  its answer there with the `t:recorder/0` it is given. A policy's save does: its
  tests may take seconds, and are run with no transaction open. The change and
  its answer commit together, as an `:atomic` call's do, and once they have a
  repeat is answered from the key, whatever became of the process. If another
  call has taken the key since, nothing is recorded and the call must roll back
  what it wrote: `:claim_lost`. So of the calls with one key at most one writes.

  Such a call that raises or is refused with no answer recorded has written
  nothing, so its key is free at once. One that has recorded its answer keeps
  it, however the call then ends. The row says which it is, and not where the
  call ended: one whose commit is still under way holds the row until it is
  over. If the process dies, nothing is there to free the key, and it is a
  `:claimed` one's.

  The key's row is the last thing such a transaction takes, after every lock of
  the change. Whoever else takes that row holds nothing a change waits for: a
  call that takes over a stale claim holds that and the try-lock on the key,
  which nobody waits for, and pruning holds other keys' rows.

  Keys are kept for seven days (`Sixnet.Idempotency.PruneWorker`).
  """

  import Ecto.Query

  alias Sixnet.AfterCommit
  alias Sixnet.Idempotency.Key
  alias Sixnet.Repo
  alias Sixnet.Tenants.Tenant

  # Far longer than any call runs.
  @claim_seconds 300
  @retention_days 7

  @type reply :: {status :: pos_integer(), body :: binary()}

  @typedoc """
  Writes a `:recorded` call's answer down in the transaction that makes its change,
  and raises outside one. Anything but `:ok` must roll that transaction back.
  """
  @type recorder :: (reply() -> :ok | {:error, :claim_lost})

  @typep answer :: {:ok, reply()} | {:error, reply()}

  @doc """
  Runs `fun` under `key`, which is `{:ok, reply}` when it took effect and
  `{:error, reply}` when it was refused. A `:recorded` one takes a
  `t:recorder/0`. The reply it records is the reply it must then answer.

  Answers `{:ok, reply}`, or `{:replayed, reply}` for a repeat. The same key
  with another `fingerprint` is `{:error, :key_reused}`, and one whose first
  call is still running is `{:error, :in_progress}`.
  """
  @spec run(
          Tenant.t(),
          String.t(),
          binary(),
          :atomic | :claimed | :recorded,
          (-> answer()) | (recorder() -> answer())
        ) :: {:ok | :replayed, reply()} | {:error, :key_reused | :in_progress}
  def run(%Tenant{id: tenant_id}, key, fingerprint, :atomic, fun) do
    AfterCommit.transact(fn ->
      with {:ok, claim} <- claim(tenant_id, key, fingerprint),
           {:ok, reply} <- refusal(fun.()) do
        {:ok, _key} = store(claim, reply)
        {:ok, reply}
      end
    end)
    |> result()
  end

  def run(%Tenant{id: tenant_id}, key, fingerprint, mode, fun)
      when mode in [:claimed, :recorded] do
    with {:ok, claim} <- AfterCommit.transact(fn -> claim(tenant_id, key, fingerprint) end) do
      case if(mode == :recorded, do: recorded(claim, fun), else: fun.()) do
        {:ok, reply} ->
          store(claim, reply)
          {:ok, reply}

        {:error, reply} ->
          Repo.delete_all(unanswered(claim))
          {:error, {:refused, reply}}
      end
    end
    |> result()
  end

  @doc "Deletes keys first used more than #{@retention_days} days before `now`."
  @spec prune(DateTime.t()) :: non_neg_integer()
  def prune(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@retention_days, :day)
    {deleted, _rows} = Repo.delete_all(from(k in Key, where: k.inserted_at < ^cutoff))
    deleted
  end

  defp refusal({:ok, reply}), do: {:ok, reply}
  defp refusal({:error, reply}), do: {:error, {:refused, reply}}

  defp result({:error, {:refused, reply}}), do: {:ok, reply}
  defp result({:error, {:replayed, reply}}), do: {:replayed, reply}
  defp result(other), do: other

  # Held to the end of the transaction. Tried and not waited for, so a burst
  # of retries cannot each hold a database connection behind the first call.
  # Nothing else takes this lock, and it is taken before any other.
  defp claim(tenant_id, key, fingerprint) do
    %{rows: [[locked?]]} =
      Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1::text, 0))", [
        "idempotency:#{tenant_id}:#{key}"
      ])

    if locked?,
      do: take(tenant_id, key, fingerprint),
      else: {:error, :in_progress}
  end

  defp take(tenant_id, key, fingerprint),
    do: take(Repo.get_by(Key, tenant_id: tenant_id, key: key), tenant_id, key, fingerprint)

  defp take(nil, tenant_id, key, fingerprint) do
    Repo.insert(%Key{
      tenant_id: tenant_id,
      key: key,
      fingerprint: fingerprint,
      claimed_at: DateTime.utc_now()
    })
  end

  defp take(%Key{fingerprint: used}, _tenant_id, _key, fingerprint) when used != fingerprint,
    do: {:error, :key_reused}

  defp take(%Key{response_status: nil} = held, tenant_id, key, fingerprint) do
    now = DateTime.utc_now()

    if DateTime.diff(now, held.claimed_at) >= @claim_seconds,
      do: take_over(held, now) || take(tenant_id, key, fingerprint),
      else: {:error, :in_progress}
  end

  defp take(%Key{} = done, _tenant_id, _key, _fingerprint),
    do: {:error, {:replayed, {done.response_status, done.response_body}}}

  # A stale claim, unless its call has answered since it was read: that one is
  # not run again, and what is there now is looked at instead.
  defp take_over(held, now) do
    case Repo.update_all(unanswered(held), set: [claimed_at: now, updated_at: now]) do
      {1, _rows} -> {:ok, %{held | claimed_at: now}}
      {0, _rows} -> nil
    end
  end

  defp recorded(claim, fun) do
    fun.(&record(claim, &1))
  catch
    kind, reason ->
      free(claim)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # A key that could not be freed is in use until its claim is stale. What the
  # call raised is what its caller is told either way.
  defp free(claim) do
    Repo.delete_all(unanswered(claim))
  rescue
    _raised -> :ok
  end

  defp record(claim, reply) do
    if not Repo.in_transaction?(),
      do: raise(ArgumentError, "an answer is recorded in the transaction of its change")

    case store(claim, reply) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :claim_lost}
    end
  end

  # Only while the claim is still this call's: one that outlived its claim
  # must not write over the call that took the key after it.
  defp store(claim, {status, body}) do
    now = DateTime.utc_now()

    {count, _rows} =
      Repo.update_all(held(claim),
        set: [response_status: status, response_body: body, updated_at: now]
      )

    {:ok, count}
  end

  defp unanswered(claim), do: from(k in held(claim), where: is_nil(k.response_status))

  defp held(%Key{id: id, claimed_at: claimed_at}),
    do: from(k in Key, where: k.id == ^id and k.claimed_at == ^claimed_at)
end
