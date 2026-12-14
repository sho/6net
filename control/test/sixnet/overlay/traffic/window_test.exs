defmodule Sixnet.Overlay.Traffic.WindowTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Traffic.Window

  # 2026-10-31 08:00:00 UTC, a minute boundary.
  @t0 1_793_433_600

  test "the window is the last fifteen minutes and a minute of slack past the clock" do
    now = @t0 + 30

    assert Window.seconds() == 900
    assert {Window.earliest(now), Window.latest(now)} == {now - 899, now + 60}

    assert Window.in_window?(now - 899, now)
    assert Window.in_window?(now + 60, now)
    refute Window.in_window?(now - 900, now)
    refute Window.in_window?(now + 61, now)
  end

  test "a second's minute is the minute it starts in" do
    assert Window.minute(@t0) == @t0
    assert Window.minute(@t0 + 59) == @t0
    assert Window.minute(@t0 + 60) == @t0 + 60
  end

  test "a minute is current while its last second is in the window" do
    # The window's earliest second is @t0 + 60 at @t0 + 959.
    assert Window.current_minute?(@t0, @t0 + 958)
    refute Window.current_minute?(@t0, @t0 + 959)
  end

  test "the minute flush writes finished minutes and keeps the rest" do
    pending = %{{:a, @t0} => 1, {:a, @t0 + 60} => 2, {:b, @t0 - 60} => 3}
    write = fn due -> send(self(), {:written, Enum.sort(due)}) end
    minute_of = fn {_reporter, minute} -> minute end

    assert Window.flush(pending, @t0 + 60, minute_of, write) == %{{:a, @t0 + 60} => 2}
    assert_received {:written, due}
    assert due == [{{:a, @t0}, 1}, {{:b, @t0 - 60}, 3}]

    assert Window.flush(pending, :all, minute_of, write) == %{}
    assert_received {:written, written}
    assert length(written) == 3
  end

  test "the next minute tick lands a second after the minute turns" do
    assert Window.next_minute_ms(@t0) == 61_000
    assert Window.next_minute_ms(@t0 + 30) == 31_000
    assert Window.next_minute_ms(@t0 + 59) == 2_000
  end
end
