defmodule Sixnet.Overlay.ConfigFloor do
  @moduledoc """
  The number that every config document stored from here on is numbered past.

  A node's configs are numbered one past its last, and the last is what the
  database holds. A database that was restored from a backup holds an earlier
  last, so after a restore the operator runs `Sixnet.Release.restored/0`, which
  raises this floor. Configuration numbers then continue past any that was
  given out before the restore.

  The floor is the time: the whole seconds since the start of 2026, by the
  database's clock. That is past every number given out so far while no node is
  given more configs than one for each second of its life, whatever backup was
  restored and however often. It needs the clock to be right.

  One row for the installation, or none where it was never raised, which is a
  floor of 0. It is only ever raised. It is read and written under the
  `overlay:render` lock (`Sixnet.Overlay.Render.Store.lock!/1`), which every
  config is numbered under, so no config is numbered beside a raise.

  A World is numbered without it.
  """

  use Sixnet.Schema

  import Ecto.Query

  alias Sixnet.Overlay.Render.Store

  @epoch ~U[2026-01-01 00:00:00Z]

  # The column that keeps a config's number is a signed 32-bit one, and the
  # number after the floor has to fit it too.
  @most 2_147_483_646

  @primary_key {:id, :integer, autogenerate: false}

  schema "overlay_config_floor" do
    field :number, :integer
    field :raised_at, :utc_datetime_usec
  end

  @doc "The floor, 0 where there is none."
  @spec number(Ecto.Repo.t()) :: non_neg_integer()
  def number(repo), do: repo.one(from(floor in __MODULE__, select: floor.number)) || 0

  @doc """
  Raises the floor to the time it is, by the database's clock or by `at`.

  `{:ok, {:raised, number}}`, or `{:ok, {:kept, number, clock}}` where the
  floor is at or past what the clock says and is left as it was.
  `{:error, {:out_of_range, clock}}` where the clock gives a number that is not
  one a config could be numbered after, and nothing is written.
  """
  @spec raise_to_clock(Ecto.Repo.t(), DateTime.t() | nil) ::
          {:ok, {:raised, pos_integer()}}
          | {:ok, {:kept, pos_integer(), integer()}}
          | {:error, {:out_of_range, integer()}}
  def raise_to_clock(repo, at \\ nil) do
    repo.transact(fn ->
      :ok = Store.lock!(repo)
      at = at || Store.clock(repo)
      clock = DateTime.diff(at, @epoch, :second)

      case number(repo) do
        kept when kept > 0 and clock <= kept -> {:ok, {:kept, kept, clock}}
        _lower when clock not in 1..@most -> {:error, {:out_of_range, clock}}
        _lower -> {:ok, {:raised, store!(repo, clock, at)}}
      end
    end)
  end

  defp store!(repo, number, at) do
    repo.insert!(%__MODULE__{id: 1, number: number, raised_at: at},
      on_conflict: {:replace, [:number, :raised_at]},
      conflict_target: :id
    )

    number
  end
end
