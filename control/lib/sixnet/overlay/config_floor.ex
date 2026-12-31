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
  restored and however often. It needs the clock to be right, so a clock that
  is behind the floor there is, or that is not within five minutes of this
  host's, is refused.

  One row for the installation, or none where it was never raised, which is a
  floor of 0. It is only ever raised. It is read and written under the
  `overlay:render` lock (`Sixnet.Overlay.Render.Store.lock!/1`), which every
  config is numbered under, so no config is numbered beside a raise.

  What each node said it trusts is about a document from before the restore,
  so a raise also has every node asked again
  (`Sixnet.Overlay.TrustReport.ask_again/1`).

  A World is numbered without it.
  """

  use Sixnet.Schema

  import Ecto.Query

  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.TrustReport

  @epoch ~U[2026-01-01 00:00:00Z]

  # The column that keeps a config's number is a signed 32-bit one, and the
  # number after the floor has to fit it too.
  @most 2_147_483_646

  # How far the database's clock and this host's may be apart, in seconds.
  @apart 300

  @primary_key {:id, :integer, autogenerate: false}

  schema "overlay_config_floor" do
    field :number, :integer
    field :raised_at, :utc_datetime_usec
  end

  @doc "The floor, 0 where there is none."
  @spec number(Ecto.Repo.t()) :: non_neg_integer()
  def number(repo), do: repo.one(from(floor in __MODULE__, select: floor.number)) || 0

  @typedoc "Why the floor was not raised. The numbers are in the floor's own seconds."
  @type refusal ::
          {:clocks_apart, DateTime.t(), DateTime.t()}
          | {:behind, pos_integer(), integer()}
          | {:out_of_range, integer()}

  @doc """
  Raises the floor to the time it is by the database's clock, and has every
  node asked again what it trusts.

  `{:ok, {:raised, number}}`, or `{:ok, {:kept, number}}` where the floor is
  what the clock says already. Otherwise nothing is written:

    * `{:error, {:clocks_apart, database, host}}` where the database's clock
      and this host's are more than five minutes apart;
    * `{:error, {:behind, number, clock}}` where the clock is behind the floor;
    * `{:error, {:out_of_range, clock}}` where the clock gives a number that is
      not one a config could be numbered after.

  `opts` give either clock another time: `:database` and `:host`.
  """
  @spec raise_to_clock(Ecto.Repo.t(), database: DateTime.t(), host: DateTime.t()) ::
          {:ok, {:raised | :kept, pos_integer()}} | {:error, refusal()}
  def raise_to_clock(repo, opts \\ []) do
    repo.transact(fn ->
      # The fleet's lock first, and then the render lock. Nothing else takes
      # both.
      :ok = CA.lock_fleet(:shared)
      :ok = Store.lock!(repo)
      at = opts[:database] || Store.clock(repo)
      host = opts[:host] || DateTime.utc_now()

      with :ok <- together(at, host),
           {:ok, floor} <- floor(number(repo), DateTime.diff(at, @epoch, :second)) do
        with {:raised, number} <- floor, do: store!(repo, number, at)
        :ok = TrustReport.ask_again(repo)
        {:ok, floor}
      end
    end)
  end

  defp together(at, host) do
    if abs(DateTime.diff(at, host, :second)) > @apart,
      do: {:error, {:clocks_apart, at, host}},
      else: :ok
  end

  defp floor(kept, clock) when kept > 0 and clock < kept, do: {:error, {:behind, kept, clock}}
  defp floor(_kept, clock) when clock not in 1..@most, do: {:error, {:out_of_range, clock}}
  defp floor(clock, clock), do: {:ok, {:kept, clock}}
  defp floor(_lower, clock), do: {:ok, {:raised, clock}}

  defp store!(repo, number, at) do
    repo.insert!(%__MODULE__{id: 1, number: number, raised_at: at},
      on_conflict: {:replace, [:number, :raised_at]},
      conflict_target: :id
    )
  end
end
