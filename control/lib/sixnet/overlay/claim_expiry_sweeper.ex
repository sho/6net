defmodule Sixnet.Overlay.ClaimExpirySweeper do
  @moduledoc """
  Every minute: records the claims whose expiry has passed, and has the
  documents they change rendered again. And schedules the lapse of each
  claim that falls due in the minute to come, for its own deadline.

  A claim is lapsed from the instant its `expires_at` passes
  (`Sixnet.Overlay.ClaimExpiry`), and a document rendered after that
  already leaves the device's places out. But nothing renders because a clock
  moved: until something does, the head serves the World from before and the
  device's peers keep their paths to it. This appends `claim_lapsed`, and
  `Sixnet.Overlay.Nodes.lapse_claim/3` queues the renders with it.

  Nothing ends. The claim stays live, with every grant, service and path the
  device has, so a renewal finds them as they were.

  ## Every decision is taken twice

  The pass reads its candidates without a lock, and `lapse_claim/3` reads each
  again under its node's lock: still live, still past its expiry at `now`, its
  lapse not recorded. A claim the tenant renewed or ended in between is kept,
  as `Sixnet.Overlay.ReachGrantSweeper` keeps a path that moved on.

  ## A pass is bounded

  500 claims at a time, oldest id first, and another 500 while every one of
  the last was recorded, twenty times at most: 10,000 in a minute. What that
  does not reach is still due on the next pass, a minute later.

  ## The clock

  The database's (`Sixnet.Overlay.ClaimExpiry.clock/0`), which is the one a
  render is judged by.

  ## A lapse is recorded at its deadline, and here if it was not

  A minute is a long time for a device that is refused from the instant its
  claim lapses and has no configuration that says why. So each pass also
  looks ahead: every claim that falls due before the next pass is given a
  job for its own deadline (`Sixnet.Overlay.ClaimLapseWorker`), which
  records the lapse then. The pass is what finds a claim whose job was lost,
  late or never scheduled, and records that lapse as it always did.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
    unique: [period: 60, states: [:available, :scheduled, :executing]]

  alias Sixnet.Actor
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.ClaimLapseWorker
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.Nodes

  require Logger

  # How many are read at a time, and how many times. See the moduledoc.
  @batch 500
  @rounds 20

  @doc """
  Sweeps at `now`, and reports how many lapses it recorded:
  `{:ok, %{lapsed: n}}`, zero for a pass with nothing to do.

  `now` is a parameter, as `Sixnet.Overlay.ReachGrantSweeper.sweep/1`'s is:
  a test that pins an expiry asserts against an instant.
  """
  @spec sweep() :: {:ok, %{lapsed: non_neg_integer()}}
  @spec sweep(DateTime.t()) :: {:ok, %{lapsed: non_neg_integer()}}
  @spec sweep(DateTime.t(), pos_integer()) :: {:ok, %{lapsed: non_neg_integer()}}
  def sweep(now \\ ClaimExpiry.clock(), batch \\ @batch), do: sweep(now, batch, @rounds, 0)

  defp sweep(now, batch, rounds, total) do
    lapsed = now |> ClaimExpiry.due(batch) |> Enum.count(&lapse(&1, now))

    # A round that could not record all it read would read the same again.
    if lapsed == batch and rounds > 1,
      do: sweep(now, batch, rounds - 1, total + lapsed),
      else: {:ok, %{lapsed: total + lapsed}}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    # The look ahead first: a pass with a great many lapses to record takes
    # a while, and the claims that fall due meanwhile have their jobs by then.
    {:ok, _counts} = ClaimLapseWorker.look_ahead()
    {:ok, _counts} = sweep()
    :ok
  end

  defp lapse(%NodeClaim{id: id}, now) do
    case Nodes.lapse_claim(actor(), id, now) do
      {:ok, %NodeClaim{}} ->
        true

      {:error, :moved_on} ->
        false

      {:error, reason} ->
        Logger.warning(
          "overlay claim lapse could not be recorded - claim_id: #{id}, reason: #{inspect(reason)}"
        )

        false
    end
  end

  # No human and no network: the sweep acts on every tenant's claims, and each
  # is told to its own tenant alone.
  defp actor, do: Actor.new("worker", display: inspect(__MODULE__))
end
