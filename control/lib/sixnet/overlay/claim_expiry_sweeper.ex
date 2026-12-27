defmodule Sixnet.Overlay.ClaimExpirySweeper do
  @moduledoc """
  Every minute: records the claims whose expiry has passed, and has the
  documents they change rendered again.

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

  At most 500 claims, oldest id first. What a pass does not reach is still due
  on the next one, a minute later.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
    unique: [period: 60, states: [:available, :scheduled, :executing]]

  alias Sixnet.Actor
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.Nodes

  require Logger

  # The most one pass will record. See the moduledoc.
  @batch 500

  @doc """
  Sweeps at `now`, and reports how many lapses it recorded:
  `{:ok, %{lapsed: n}}`, zero for a pass with nothing to do.

  `now` is a parameter, as `Sixnet.Overlay.ReachGrantSweeper.sweep/1`'s is:
  a test that pins an expiry asserts against an instant.
  """
  @spec sweep() :: {:ok, %{lapsed: non_neg_integer()}}
  @spec sweep(DateTime.t()) :: {:ok, %{lapsed: non_neg_integer()}}
  def sweep(now \\ DateTime.utc_now()) do
    lapsed = now |> ClaimExpiry.due(@batch) |> Enum.count(&lapse(&1, now))
    {:ok, %{lapsed: lapsed}}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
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
