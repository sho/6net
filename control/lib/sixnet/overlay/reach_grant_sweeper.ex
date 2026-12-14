defmodule Sixnet.Overlay.ReachGrantSweeper do
  @moduledoc """
  Every minute: ends the reach grants whose `expires_at` has passed.

  A lapsed path is a real risk and not only a display detail.
  `Sixnet.Overlay.ReachGrants.active_for_org/2` and `active_for_node/2` both
  read the clock, so a filter rendered *now* already excludes an expired path —
  but a path stays `:active` in the projection, and its row keeps saying
  `:active` in the console and to anything that reads the status rather than
  re-checking the clock, until something appends `expired`. This is that
  something. Design §8 invariant 3: a grant has an expiry, and an expiry that
  nothing acts on is a comment.

  It is the seam `Sixnet.Overlay.ReachGrants.expire/3`'s own moduledoc names:
  *"the expiry sweeper appends through, and the sweeper is S5's."* Appending
  `expired` (rather than `revoked`) keeps the two terminals distinct — an
  operator reading the row gets "it lapsed", not "somebody withdrew it".

  ## Every decision is taken twice, on the same predicate both times

  The pass reads its candidates without a lock and then, for each, takes the
  reach grant's own ledger org lock and reads it again, asserting the whole of
  the arm that selected it: still `:active`, and still past `expires_at` at
  `now`. Between the two reads a `withdraw_for_runtime_end` may have revoked the
  path, or a re-derive may have re-opened it with a later expiry
  (`Sixnet.Overlay.ReachGrants.grant_egress_selection/4` reopens on the same
  stream). Re-asserting the arm keeps a path that moved on and expires only one
  that is still due — the same shape `Sixnet.Overlay.EnrollmentSweeper` uses,
  and for the same reason.

  ## A pass is bounded

  At most 500 grants, oldest id first: what a pass does not reach is still due
  on the next one, a minute later.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
    unique: [period: 60, states: [:available, :scheduled, :executing]]

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  require Logger

  # The reason stamped on an `expired` event. A lapse, not a withdrawal.
  @expiry_reason "the grant reached its expiry"

  # The most one pass will end. See the moduledoc.
  @batch 500

  @doc """
  Sweeps at `now`, and reports how many paths it expired.

  `{:ok, %{expired: n}}`, a count of events actually appended, so a pass with
  nothing to do answers zero rather than a failure.

  `now` is a parameter rather than a clock this reads for itself, exactly as
  `Sixnet.Overlay.EnrollmentSweeper.sweep/1` takes one: a test that pins an
  expiry is asserting against an instant, not a wall clock nobody can move.
  """
  @spec sweep() :: {:ok, %{expired: non_neg_integer()}}
  @spec sweep(DateTime.t()) :: {:ok, %{expired: non_neg_integer()}}
  def sweep(now \\ DateTime.utc_now()) do
    expired = now |> due() |> Enum.count(&expire(&1, now))
    {:ok, %{expired: expired}}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {:ok, _counts} = sweep()
    :ok
  end

  defp due(now) do
    Repo.all(
      from(reach in ReachGrant,
        where: reach.status == :active,
        where: not is_nil(reach.expires_at) and reach.expires_at <= ^now,
        order_by: [asc: reach.id],
        limit: @batch
      )
    )
  end

  # The second read, under the grant's own ledger lock, against the same arm
  # that selected it. Anything that moved on in between is kept.
  defp expire(%ReachGrant{id: id, organization_id: org_id}, now) do
    AfterCommit.transact(fn ->
      with :ok <-
             Ledger.lock_now(ReachGrantEvent.ledger_spec(), id, Repo, organization_id: org_id),
           {:ok, reach} <- still_due(Repo.get(ReachGrant, id), now) do
        ReachGrants.expire(actor(), reach, @expiry_reason)
      end
    end)
    |> case do
      {:ok, %ReachGrant{}} ->
        true

      {:error, reason} when reason in [:moved_on, :gone] ->
        false

      {:error, reason} ->
        refusal(id, reason)
    end
  end

  # `Repo.get/2`, because an organization deleted between the select and this
  # read takes its reach grants with it. A row that is gone is not a failure.
  defp still_due(nil, _now), do: {:error, :gone}

  defp still_due(%ReachGrant{status: :active, expires_at: expires_at} = reach, now)
       when not is_nil(expires_at) do
    if DateTime.after?(expires_at, now), do: {:error, :moved_on}, else: {:ok, reach}
  end

  # Revoked, expired already, or re-opened with no expiry — none of them this
  # worker's to touch.
  defp still_due(%ReachGrant{}, _now), do: {:error, :moved_on}

  defp refusal(id, reason) do
    Logger.warning(
      "overlay reach grant could not be expired - reach_grant_id: #{id}, reason: #{inspect(reason)}"
    )

    false
  end

  # No human and no organization: the sweep acts on every tenant's grants and
  # each grant's own `organization_id` is what the append is scoped by.
  defp actor, do: Actor.new("worker", display: inspect(__MODULE__))
end
