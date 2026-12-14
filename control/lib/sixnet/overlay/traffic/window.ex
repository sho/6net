defmodule Sixnet.Overlay.Traffic.Window do
  @moduledoc """
  The fifteen-minute window both live 6net traffic processes keep, and the
  minute flush they share: `Sixnet.Overlay.Traffic.Live` holds an
  organization's bytes in it, `Sixnet.Overlay.Traffic.Coverage` every
  reporter's covered seconds.

  The window is also the dedupe (A2): a second inside it that is already held
  counts once. A second outside it — older than fifteen minutes, or further
  past our clock than a minute of slack — is one neither process files.

  Each process sums what it holds per minute and writes the finished minutes
  once a minute, a second after the minute turns (`next_minute_ms/1`), and
  every minute on a flush or on terminate (`:all`).
  """

  # Fifteen minutes at one-second resolution (design decision 4).
  @seconds 900
  # A second further than this past our clock is a clock we cannot file by.
  @future_slack 60

  @typedoc "Write minutes before this one (a unix second), or `:all` of them."
  @type before :: integer() | :all

  @doc "How many seconds the window holds."
  @spec seconds() :: pos_integer()
  def seconds, do: @seconds

  @doc "The window's oldest second at `now`."
  @spec earliest(integer()) :: integer()
  def earliest(now), do: now - @seconds + 1

  @doc "The window's newest second at `now`: a minute of slack past the clock."
  @spec latest(integer()) :: integer()
  def latest(now), do: now + @future_slack

  @doc "Whether a process files `second` at `now`."
  @spec in_window?(integer(), integer()) :: boolean()
  def in_window?(second, now), do: second >= earliest(now) and second <= latest(now)

  @doc "The unix second the minute holding `second` starts at."
  @spec minute(integer()) :: integer()
  def minute(second), do: second - Integer.mod(second, 60)

  @doc """
  Whether the minute starting at `minute` still has a second in the window at
  `now`. One that does not can no longer be resent into it.
  """
  @spec current_minute?(integer(), integer()) :: boolean()
  def current_minute?(minute, now), do: minute + 59 >= earliest(now)

  @doc """
  Hands `write` the entries of `pending` whose minute (`minute_of` its key)
  comes before `before` — every entry for `:all` — and answers the rest.
  """
  @spec flush(map(), before(), (term() -> integer()), ([{term(), term()}] -> term())) :: map()
  def flush(pending, before, minute_of, write) do
    {due, kept} = Enum.split_with(pending, fn {key, _value} -> due?(minute_of.(key), before) end)
    _written = write.(due)
    Map.new(kept)
  end

  defp due?(_minute, :all), do: true
  defp due?(minute, before), do: minute < before

  @doc "Milliseconds from `now` to a second after the next minute turns, when the minute that ended is complete."
  @spec next_minute_ms(integer()) :: pos_integer()
  def next_minute_ms(now), do: (60 - Integer.mod(now, 60)) * 1_000 + 1_000
end
