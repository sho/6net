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
  again when the networks it must lock have changed; a policy's tests may take
  seconds, and are run with no transaction open. They commit a claim on the
  key first, run, and then write the answer. If the process dies in between,
  whether the call took effect is not known, so a retry is `:in_progress` until
  the claim is five minutes old, and then runs again.

  Use it only where running twice is safe, whether the first run died or was
  refused: an enrolment nobody received expires unused and one that failed ends
  what it began, a revoked node is answered as it is, and a policy that is
  written again is the same policy as its network's next revision. A policy's
  second run is refused instead where its caller named the revision it was to
  replace (`If-Match`), whether another save replaced that one or its own first
  run did.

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

  @doc """
  Runs `fun` under `key`, which is `{:ok, reply}` when it took effect and
  `{:error, reply}` when it was refused.

  Answers `{:ok, reply}`, or `{:replayed, reply}` for a repeat. The same key
  with another `fingerprint` is `{:error, :key_reused}`, and one whose first
  call is still running is `{:error, :in_progress}`.
  """
  @spec run(
          Tenant.t(),
          String.t(),
          binary(),
          :atomic | :claimed,
          (-> {:ok, reply()} | {:error, reply()})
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

  def run(%Tenant{id: tenant_id}, key, fingerprint, :claimed, fun) do
    with {:ok, claim} <- AfterCommit.transact(fn -> claim(tenant_id, key, fingerprint) end) do
      case fun.() do
        {:ok, reply} ->
          store(claim, reply)
          {:ok, reply}

        {:error, reply} ->
          Repo.delete_all(held(claim))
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
      do: take(Repo.get_by(Key, tenant_id: tenant_id, key: key), tenant_id, key, fingerprint),
      else: {:error, :in_progress}
  end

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

  defp take(%Key{response_status: nil} = held, _tenant_id, _key, _fingerprint) do
    now = DateTime.utc_now()

    if DateTime.diff(now, held.claimed_at) >= @claim_seconds,
      do: held |> Ecto.Changeset.change(claimed_at: now) |> Repo.update(),
      else: {:error, :in_progress}
  end

  defp take(%Key{} = done, _tenant_id, _key, _fingerprint),
    do: {:error, {:replayed, {done.response_status, done.response_body}}}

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

  defp held(%Key{id: id, claimed_at: claimed_at}),
    do: from(k in Key, where: k.id == ^id and k.claimed_at == ^claimed_at)
end
