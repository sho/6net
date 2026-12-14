defmodule Sixnet.Overlay.Traffic.ReadTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Traffic.Read

  # A minute boundary.
  @start 1_793_433_600

  defp row(reporter, peer, offset, rx, tx) do
    %{
      bucket_start: DateTime.from_unix!(@start + offset),
      reporter_node_id: reporter,
      peer_node_id: peer,
      peer_address: "fd06:6e7:0:1::#{offset}",
      rx_bytes: rx,
      tx_bytes: tx
    }
  end

  defp hour do
    {:ok, window} = Read.window("1h")
    Read.frame(window, 60, @start + 3_599)
  end

  describe "a link" do
    test "the sender's figure is used, and the receiver's fills a bucket the sender did not cover" do
      rows = [
        # a reports what it sent b in the first minute; b reports both minutes.
        row("a", "b", 0, 10, 1_000),
        row("b", "a", 0, 950, 10),
        row("b", "a", 60, 700, 5)
      ]

      # a measured only the first minute: the second is b's to fill.
      summary = Read.summarize(rows, [covering("a", 0)], {:link, "a", "b"}, hour(), 5)

      assert [first, second, third | _rest] = summary.series
      assert {first.out_bytes, first.in_bytes} == {1_000, 10}
      assert {second.out_bytes, second.in_bytes} == {700, 5}
      assert {third.out_bytes, third.in_bytes} == {nil, nil}
      assert summary.totals == %{out_bytes: 1_700, in_bytes: 15}
      assert summary.top_peers == []
    end

    test "a burst straddling a second counts once: a covered sender that sent nothing sent nothing" do
      rows = [
        # a files its burst in the first minute, b its receipt in the second,
        # where a was measuring and reported nothing toward b.
        row("a", "b", 0, 0, 1_000),
        row("b", "a", 60, 1_000, 0)
      ]

      coverage = [covering("a", 0), covering("a", 60), covering("b", 60)]

      link = Read.summarize(rows, coverage, {:link, "a", "b"}, hour(), 5)
      assert link.totals == %{out_bytes: 1_000, in_bytes: 0}
      assert bin(link, 1) == %{out_bytes: 0, in_bytes: 0}

      # The receiver's chart: the sender's coverage is loaded with its rows.
      machine = Read.summarize(rows, coverage, {:machine, "b"}, hour(), 5)
      assert machine.totals == %{out_bytes: 0, in_bytes: 1_000}
      assert machine.top_peers == [%{key: "a", in_bytes: 1_000, out_bytes: 0}]
    end

    test "a sender with no coverage still falls back to the receiver" do
      rows = [row("b", "a", 60, 700, 0)]

      summary = Read.summarize(rows, [covering("b", 60)], {:machine, "b"}, hour(), 5)

      assert summary.totals == %{out_bytes: 0, in_bytes: 700}
    end

    test "both ends' figures differing by more than 20 % are flagged with both" do
      within = [row("a", "b", 0, 0, 1_000), row("b", "a", 0, 900, 0)]
      beyond = [row("a", "b", 0, 0, 1_000), row("b", "a", 0, 700, 0)]

      assert Read.summarize(within, [], {:link, "a", "b"}, hour(), 5).disagreement == nil

      assert Read.summarize(beyond, [], {:link, "a", "b"}, hour(), 5).disagreement == %{
               out: %{sender_bytes: 1_000, receiver_bytes: 700},
               in: nil
             }
    end
  end

  describe "a machine" do
    test "totals and top peers count both directions, busiest first" do
      rows = [
        row("a", "b", 0, 100, 1_000),
        row("a", "c", 0, 5, 5),
        row("c", "a", 60, 0, 40)
      ]

      summary = Read.summarize(rows, [], {:machine, "a"}, hour(), 5)

      assert summary.totals == %{out_bytes: 1_005, in_bytes: 145}

      assert summary.top_peers == [
               %{key: "b", in_bytes: 100, out_bytes: 1_000},
               %{key: "c", in_bytes: 45, out_bytes: 5}
             ]

      assert Read.summarize(rows, [], {:machine, "a"}, hour(), 1).top_peers |> length() == 1
    end

    test "a peer that resolved to no node is counted under its address" do
      rows = [Map.put(row("a", nil, 0, 1, 2), :peer_address, "fd06:6e7:0:1::99")]

      assert [%{key: "address:fd06:6e7:0:1::99"}] =
               Read.summarize(rows, [], {:machine, "a"}, hour(), 5).top_peers
    end

    test "a second reported with no bytes reads 0; a bin nothing touched is nil" do
      summary = Read.summarize([row("a", "b", 120, 0, 0)], [], {:machine, "a"}, hour(), 5)

      assert Enum.at(summary.series, 0) |> Map.take([:in_bytes, :out_bytes]) ==
               %{in_bytes: nil, out_bytes: nil}

      assert Enum.at(summary.series, 2) |> Map.take([:in_bytes, :out_bytes]) ==
               %{in_bytes: 0, out_bytes: 0}
    end

    test "rows outside the frame are not counted" do
      rows = [row("a", "b", -60, 1, 1), row("a", "b", 3_600, 1, 1)]

      assert Read.summarize(rows, [], {:machine, "a"}, hour(), 5).totals == %{
               in_bytes: 0,
               out_bytes: 0
             }
    end
  end

  describe "gaps and idleness" do
    defp covering(reporter, offset),
      do: %{
        bucket_start: DateTime.from_unix!(@start + offset),
        reporter_node_id: reporter,
        seconds_seen: 60
      }

    defp bin(summary, index),
      do: summary.series |> Enum.at(index) |> Map.take([:in_bytes, :out_bytes])

    test "a machine that was reporting and idle reads 0; a silent one reads nil" do
      summary = Read.summarize([], [covering("a", 60)], {:machine, "a"}, hour(), 5)

      assert bin(summary, 1) == %{in_bytes: 0, out_bytes: 0}
      assert bin(summary, 0) == %{in_bytes: nil, out_bytes: nil}
      assert bin(summary, 2) == %{in_bytes: nil, out_bytes: nil}
    end

    test "a peer's coverage says nothing about the machine" do
      summary = Read.summarize([], [covering("b", 60)], {:machine, "a"}, hour(), 5)

      assert bin(summary, 1) == %{in_bytes: nil, out_bytes: nil}
    end

    test "a link reads 0 when either end was measuring, nil when neither was" do
      by_b = Read.summarize([], [covering("b", 60)], {:link, "a", "b"}, hour(), 5)
      by_a = Read.summarize([], [covering("a", 120)], {:link, "a", "b"}, hour(), 5)

      assert bin(by_b, 1) == %{in_bytes: 0, out_bytes: 0}
      assert bin(by_a, 2) == %{in_bytes: 0, out_bytes: 0}
      assert bin(by_b, 0) == %{in_bytes: nil, out_bytes: nil}
    end

    test "coverage outside the frame or of zero seconds covers nothing" do
      coverage = [covering("a", -60), %{covering("a", 60) | seconds_seen: 0}]
      summary = Read.summarize([], coverage, {:machine, "a"}, hour(), 5)

      assert Enum.all?(summary.series, &(&1.in_bytes == nil and &1.out_bytes == nil))
    end

    test "bytes are bytes whether or not coverage came with them" do
      summary = Read.summarize([row("a", "b", 0, 5, 7)], [], {:machine, "a"}, hour(), 5)

      assert bin(summary, 0) == %{in_bytes: 5, out_bytes: 7}
    end
  end

  describe "windows and frames" do
    test "every window is at most sixty points, none finer than the rows it sums" do
      for {name, source} <- [
            {"15m", 1},
            {"15m", 60},
            {"1h", 60},
            {"24h", 60},
            {"7d", 3_600},
            {"30d", 3_600}
          ] do
        {:ok, window} = Read.window(name)
        frame = Read.frame(window, source, @start + 17)

        assert frame.bins <= 60, "#{name} at #{source}s drew #{frame.bins} points"
        assert rem(frame.bin_seconds, source) == 0
        assert frame.start + frame.bins * frame.bin_seconds > @start + 17
        assert frame.start <= @start + 17 - window.seconds + frame.bin_seconds
      end
    end

    test "a seven-day window is fifty-six three-hour bins" do
      {:ok, window} = Read.window("7d")
      assert %{bin_seconds: 10_800, bins: 56} = Read.frame(window, 3_600, @start)
    end

    test "an unknown window is refused" do
      assert Read.window("2h") == {:error, :invalid_window}
      assert Read.window(nil) == {:error, :invalid_window}
    end
  end
end
