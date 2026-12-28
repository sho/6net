defmodule Sixnet.Overlay.ClaimLapseWorker do
  @moduledoc """
  Records one claim's lapse at the claim's own deadline.

  `Sixnet.Overlay.ClaimExpirySweeper` records lapses on the minute, so a
  claim's lapse was recorded, and the documents it changes rendered, up to a
  minute after the claim's `expires_at`. In that minute the device is refused
  (`:claim_expired`) and has no configuration that says why. This is a job
  for the deadline itself.

  ## Who schedules one

  A job is scheduled for a deadline that is near: no further off than
  `ahead/0` seconds, or already passed.

    * The sweeper, each minute, for every claim that falls due before its
      next pass and a little after (`look_ahead/3`).
    * `Sixnet.Overlay.Nodes`, when a claim is made with a deadline that near
      or is moved to one, which the sweeper's last pass did not see.

  A deadline further off has no job until the sweeper's pass before it. So
  the jobs waiting are the claims that lapse in the next minute or so,
  however many claims with an expiry there are.

  A pass gives jobs to the `most/0` claims that fall due soonest and to no
  more. When more than a thousand claims fall due inside the look ahead, the
  soonest thousand lapse at their deadline and the rest within the minute,
  by the sweep, as every lapse did before there was this job.

  ## One for a claim and a deadline

  A job is unique by the claim and the deadline while it waits or runs, so a
  pass that runs twice, or one that overlaps a writer, schedules one.

  A claim is in the sweeper's sight for more than one pass. A pass reads
  which of the claims it found have their job waiting, and inserts for the
  others only: a pass that finds nothing new costs its reads.

  ## What it does

  What a sweep does for the claim: `Sixnet.Overlay.Nodes.lapse_claim/3`,
  which reads the claim again under its node's lock and at the database's
  clock. A claim that was renewed, moved, ended, or whose lapse is recorded,
  is `:moved_on`, and the job writes nothing.

  A job is released by the clock of the machine that runs it, and a lapse is
  judged by the database's. Released before the database's clock has reached
  the deadline, the job waits out the difference and tries again, up to
  `tries/0` times in all. Then it says so in the log and leaves the claim to
  the sweeper.

  ## The sweeper is still the net

  Nothing depends on a job running. A job that is lost, late or given up on
  leaves a claim the next sweep finds due, as before.
  """

  # The states of a job that waits or runs: the ones another is unique among.
  @waiting [:available, :scheduled, :executing, :retryable]

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
    unique: [keys: [:claim_id, :expires_at], period: :infinity, states: @waiting]

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Repo

  require Logger

  # How far ahead a deadline is given a job, in seconds: the minute to the
  # sweeper's next pass, and a quarter more for a pass that starts late.
  @ahead 75

  # How many times a job released early is run before it is given up on.
  @tries 5

  # How many claims a look ahead reads at a time, and how many in all. A
  # pass that gave every claim its job would, for ten thousand on one
  # deadline, outlast the minute to the next pass and hold the queue's
  # workers ahead of the renders for about two more.
  @batch 500
  @most 1_000

  @doc "How many seconds ahead of its deadline a claim is given its job."
  @spec ahead() :: pos_integer()
  def ahead, do: @ahead

  @doc "How many claims one look ahead gives a job, the soonest due first."
  @spec most() :: pos_integer()
  def most, do: @most

  @doc "How many times a job released before its deadline is run."
  @spec tries() :: pos_integer()
  def tries, do: @tries

  @doc """
  Schedules the claim's job if its deadline is near at `now`, and answers
  whether it did. A claim with no expiry, one that has ended and one whose
  lapse is recorded have none. Nor has a claim whose job is already waiting.

  In the caller's transaction where there is one, so the job is there if and
  only if the deadline is.
  """
  @spec schedule(NodeClaim.t()) :: boolean()
  @spec schedule(NodeClaim.t(), DateTime.t()) :: boolean()
  def schedule(claim, now \\ nil)

  def schedule(
        %NodeClaim{ended_at: nil, lapsed_at: nil, expires_at: %DateTime{} = at} = claim,
        now
      ) do
    now = now || ClaimExpiry.clock()

    if DateTime.diff(at, now, :second) <= @ahead do
      {id, deadline} = key(claim)
      job = new(%{claim_id: id, expires_at: deadline}, scheduled_at: at)
      {:ok, %Oban.Job{conflict?: conflict?}} = Oban.insert(job)
      not conflict?
    else
      false
    end
  end

  def schedule(%NodeClaim{}, _now), do: false

  @doc """
  Schedules a job for every claim that falls due within `ahead/0` seconds of
  `now`, and reports how many it scheduled: `{:ok, %{scheduled: n}}`.

  `batch` claims at a time, soonest first, and `most/0` in all, those whose
  job is already waiting among them. What that does not reach is due at the
  sweep, as it was.
  """
  @spec look_ahead() :: {:ok, %{scheduled: non_neg_integer()}}
  @spec look_ahead(DateTime.t()) :: {:ok, %{scheduled: non_neg_integer()}}
  @spec look_ahead(DateTime.t(), pos_integer()) :: {:ok, %{scheduled: non_neg_integer()}}
  def look_ahead(now \\ ClaimExpiry.clock(), batch \\ @batch) do
    until = DateTime.add(now, @ahead, :second)
    {:ok, %{scheduled: look_ahead(now, until, nil, batch, @most, 0)}}
  end

  # `left` is how many more claims the pass may read.
  defp look_ahead(_now, _until, _last, _batch, 0, total), do: total

  defp look_ahead(now, until, last, batch, left, total) do
    limit = min(batch, left)
    claims = coming(now, until, last, limit)
    waiting = waiting(claims)
    total = total + Enum.count(claims, &(key(&1) not in waiting and schedule(&1, now)))

    if length(claims) == limit,
      do: look_ahead(now, until, List.last(claims), batch, left - limit, total),
      else: total
  end

  # The live claims that fall due after `now` and by `until`, soonest first,
  # after the last one read.
  defp coming(now, until, last, limit) do
    query =
      from(claim in NodeClaim,
        where: is_nil(claim.ended_at) and is_nil(claim.lapsed_at),
        where: claim.expires_at > ^now and claim.expires_at <= ^until,
        order_by: [asc: claim.expires_at, asc: claim.id],
        limit: ^limit
      )

    query =
      case last do
        nil ->
          query

        %NodeClaim{expires_at: at, id: id} ->
          where(
            query,
            [claim],
            claim.expires_at > ^at or (claim.expires_at == ^at and claim.id > ^id)
          )
      end

    Repo.all(query)
  end

  # Which of the claims have their job waiting, as `key/1` of each.
  defp waiting([]), do: MapSet.new()

  defp waiting(claims) do
    ids = Enum.map(claims, & &1.id)
    states = Enum.map(@waiting, &Atom.to_string/1)

    from(job in Oban.Job,
      where: job.worker == ^inspect(__MODULE__) and job.state in ^states,
      where: fragment("?->>'claim_id'", job.args) in ^ids,
      select: {fragment("?->>'claim_id'", job.args), fragment("?->>'expires_at'", job.args)}
    )
    |> Repo.all()
    |> MapSet.new()
  end

  # A claim and its deadline, as a job's arguments have them.
  defp key(%NodeClaim{id: id, expires_at: at}), do: {id, DateTime.to_iso8601(at)}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"claim_id" => id, "expires_at" => deadline}, attempt: attempt}) do
    now = ClaimExpiry.clock()

    case Nodes.lapse_claim(actor(), id, now) do
      {:ok, %NodeClaim{}} -> :ok
      {:error, :moved_on} -> not_due(Repo.get(NodeClaim, id), deadline, now, attempt)
      {:error, reason} -> {:error, reason}
    end
  end

  # The claim is not due. Either it moved on, and there is nothing to do, or
  # it is as it was when the job was scheduled and the database's clock has
  # not reached its deadline yet.
  defp not_due(
         %NodeClaim{ended_at: nil, lapsed_at: nil, expires_at: %DateTime{} = at} = claim,
         deadline,
         now,
         attempt
       ) do
    wait = DateTime.diff(at, now, :millisecond)

    cond do
      DateTime.to_iso8601(at) != deadline ->
        :ok

      attempt >= @tries ->
        Logger.warning(
          "overlay claim lapse was released before its deadline #{@tries} times and is left " <>
            "to the sweep - claim_id: #{claim.id}, expires_at: #{deadline}, early_ms: #{wait}"
        )

        :ok

      true ->
        {:snooze, max(div(wait + 999, 1000), 1)}
    end
  end

  defp not_due(_ended_lapsed_or_gone, _deadline, _now, _attempt), do: :ok

  # As the sweep's: no human and no network.
  defp actor, do: Actor.new("worker", display: inspect(__MODULE__))
end
