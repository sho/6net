defmodule Sixnet.Overlay.DerpPlane do
  @moduledoc """
  The DERP relay's three questions, answered in signed records
  (`docs/plans/2026-11-24-derp-admission.md`). `Sixnet.Overlay` exposes
  them to `SixnetWeb.Overlay.DerpController`, which only turns each answer
  into a status.

  Who is admitted is `Sixnet.Overlay.DerpAdmission`'s, the feed is
  `Sixnet.Overlay.DerpRevocations`'s, and the bytes are
  `Sixnet.Overlay.DerpContract`'s. Records are signed here, as they are
  served, and never stored.
  """

  alias Sixnet.Overlay.DerpAdmission
  alias Sixnet.Overlay.DerpContract
  alias Sixnet.Overlay.DerpRevocations

  @doc """
  A signed lease or revocation for one 32-byte node key. The lease is for
  `region_id`, the region of the relay that asked.
  """
  @spec authorize(<<_::256>>, pos_integer()) :: {:ok, binary()} | {:error, :unknown_node}
  def authorize(<<_::256>> = node_key, region_id) do
    case DerpAdmission.authorize(node_key, region_id, DateTime.utc_now()) do
      {:lease, lease} -> {:ok, DerpContract.lease(lease)}
      {:revocation, row} -> {:ok, DerpContract.revocation(row)}
      {:error, :unknown_node} = unknown -> unknown
    end
  end

  @doc """
  The next live revocation after `cursor`, signed, with its `seq`, waiting up
  to `wait_ms`. See `Sixnet.Overlay.DerpRevocations.await/3`.
  """
  @spec next_revocation(non_neg_integer(), non_neg_integer()) ::
          {:ok, binary(), non_neg_integer()}
          | {:timeout, non_neg_integer()}
          | {:error, :cursor_not_held}
  def next_revocation(cursor, wait_ms) do
    case DerpRevocations.await(cursor, wait_ms) do
      {:ok, row} -> {:ok, DerpContract.revocation(row), row.seq}
      other -> other
    end
  end

  @doc """
  One reconcile page, signed, with the cursor after it, or `nil` to end the
  pass. See `Sixnet.Overlay.DerpRevocations.page/2`.
  """
  @spec reconcile(non_neg_integer()) ::
          {:ok, [binary()], non_neg_integer() | nil} | {:error, :cursor_not_held}
  def reconcile(cursor) do
    with {:ok, rows, after_last} <- DerpRevocations.page(cursor, DateTime.utc_now()) do
      {:ok, Enum.map(rows, &DerpContract.revocation/1), after_last}
    end
  end
end
