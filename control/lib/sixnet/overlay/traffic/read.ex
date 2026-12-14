defmodule Sixnet.Overlay.Traffic.Read do
  @moduledoc """
  A machine's or a link's traffic over a window — totals, a series of at most
  sixty points, the top peers — the one answer the detail pane and the
  `net_traffic` tools both give.

  Pure: rows in, summary out. `Sixnet.Overlay.Traffic.summary/3` fetches the
  rows (the live ring, minute rows or hour rows, by window) and the coverage
  of the subject's ends and of every sender in the rows, and names the peers.

  Every node's coverage decides whose figure a flow takes
  (`Sixnet.Overlay.Traffic.Flows`). Only the subject's decides a bin
  without bytes: it is `0` when the subject's own reporters — the machine, or
  either end of a link — said they were measuring then, and `nil`, a gap,
  when neither was (design decision 6, and the coordinator's 2026-10-31
  amendment): an idle link is never drawn as a gap, nor a silent one as zero.
  """

  alias Sixnet.Overlay.Traffic.Flows

  @windows %{
    "15m" => {900, :ring},
    "1h" => {3_600, :minutes},
    "24h" => {86_400, :minutes},
    "7d" => {604_800, :hours},
    "30d" => {2_592_000, :hours}
  }

  @points 60
  # Design "Reading a link": both ends reported and differ by more than 20 %.
  @disagreement 0.2

  @type window :: %{name: String.t(), seconds: pos_integer(), source: :ring | :minutes | :hours}
  @type frame :: %{start: integer(), bin_seconds: pos_integer(), bins: pos_integer()}
  @type subject :: {:machine, String.t()} | {:link, String.t(), String.t()}

  @spec window(term()) :: {:ok, window()} | {:error, :invalid_window}
  def window(name) when is_binary(name) do
    case Map.fetch(@windows, name) do
      {:ok, {seconds, source}} -> {:ok, %{name: name, seconds: seconds, source: source}}
      :error -> {:error, :invalid_window}
    end
  end

  def window(_name), do: {:error, :invalid_window}

  @doc """
  The bins `window` is drawn in from rows of `source_seconds`, ending with the
  bin that holds `now`. A bin is a whole number of source buckets — never
  finer than the rows it sums — so a seven-day window over hour rows is
  fifty-six three-hour bins rather than sixty that split hours.
  """
  @spec frame(window(), pos_integer(), integer()) :: frame()
  def frame(%{seconds: seconds}, source_seconds, now) do
    wanted = max(div(seconds, @points), source_seconds)
    bin_seconds = div(wanted + source_seconds - 1, source_seconds) * source_seconds
    bins = div(seconds, bin_seconds)
    finish = (div(now, bin_seconds) + 1) * bin_seconds

    %{start: finish - bins * bin_seconds, bin_seconds: bin_seconds, bins: bins}
  end

  @spec summarize([map()], [map()], subject(), frame(), pos_integer()) :: map()
  def summarize(rows, coverage, subject, frame, top) do
    finish = frame.start + frame.bins * frame.bin_seconds

    measured =
      rows
      |> Enum.map(&Flows.observation/1)
      |> Enum.filter(&(&1.at >= frame.start and &1.at < finish))
      |> Flows.measure(senders(coverage))

    {outs, ins} = directed(measured.flows, subject)
    covered = covered_bins(coverage, subject, frame, finish)

    %{
      bin_seconds: frame.bin_seconds,
      totals: %{out_bytes: total(outs), in_bytes: total(ins)},
      series: series(outs, ins, covered, frame),
      top_peers: top_peers(outs, ins, subject, top),
      disagreement: disagreement(measured, subject)
    }
  end

  # The flows leaving and entering the subject, each as `{at, peer, bytes}`.
  defp directed(flows, subject) do
    Enum.reduce(flows, {[], []}, fn {{at, from, to}, bytes}, {outs, ins} ->
      case side(subject, from, to) do
        :out -> {[{at, to, bytes} | outs], ins}
        :in -> {outs, [{at, from, bytes} | ins]}
        :neither -> {outs, ins}
      end
    end)
  end

  defp side({:machine, me}, me, _to), do: :out
  defp side({:machine, me}, _from, me), do: :in
  defp side({:link, a, b}, a, b), do: :out
  defp side({:link, a, b}, b, a), do: :in
  defp side(_subject, _from, _to), do: :neither

  defp total(flows), do: Enum.reduce(flows, 0, fn {_at, _peer, bytes}, sum -> sum + bytes end)

  # Every reporter's measured buckets, for whose figure each flow takes.
  defp senders(coverage) do
    for row <- coverage,
        row.seconds_seen > 0,
        into: MapSet.new(),
        do: {DateTime.to_unix(row.bucket_start), row.reporter_node_id}
  end

  # The bins the subject's own reporters were measuring in: the machine's, or
  # either end's of a link. A peer's coverage says nothing about a machine's
  # gaps, only about the flows it sent.
  defp covered_bins(coverage, subject, frame, finish) do
    reporters = reporters(subject)

    for row <- coverage,
        row.seconds_seen > 0,
        row.reporter_node_id in reporters,
        at = DateTime.to_unix(row.bucket_start),
        at >= frame.start,
        at < finish,
        into: MapSet.new(),
        do: div(at - frame.start, frame.bin_seconds)
  end

  # The nodes whose coverage speaks for `subject`'s gaps.
  defp reporters({:machine, me}), do: [me]
  defp reporters({:link, a, b}), do: [a, b]

  defp series(outs, ins, covered, frame) do
    out_bins = binned(outs, frame)
    in_bins = binned(ins, frame)

    for index <- 0..(frame.bins - 1)//1 do
      %{
        at:
          (frame.start + index * frame.bin_seconds)
          |> DateTime.from_unix!()
          |> DateTime.to_iso8601(),
        out_bytes: value(out_bins, covered, index),
        in_bytes: value(in_bins, covered, index)
      }
    end
  end

  # Bytes where any were observed; 0 where the subject was measured and none
  # moved; nil — a gap — where it was not. `Live`'s per-second ring keeps the
  # same rule.
  defp value(bins, covered, index) do
    case Map.fetch(bins, index) do
      {:ok, bytes} -> bytes
      :error -> if MapSet.member?(covered, index), do: 0
    end
  end

  defp binned(flows, frame) do
    Enum.reduce(flows, %{}, fn {at, _peer, bytes}, bins ->
      Map.update(bins, div(at - frame.start, frame.bin_seconds), bytes, &(&1 + bytes))
    end)
  end

  defp top_peers(_outs, _ins, {:link, _a, _b}, _top), do: []

  defp top_peers(outs, ins, {:machine, _me}, top) do
    by_peer =
      Enum.reduce(outs, %{}, fn {_at, peer, bytes}, acc -> bump(acc, peer, :out_bytes, bytes) end)

    by_peer =
      Enum.reduce(ins, by_peer, fn {_at, peer, bytes}, acc ->
        bump(acc, peer, :in_bytes, bytes)
      end)

    by_peer
    |> Enum.map(fn {peer, totals} -> Map.put(totals, :key, peer) end)
    |> Enum.sort_by(&{-(&1.in_bytes + &1.out_bytes), &1.key})
    |> Enum.take(top)
  end

  defp bump(acc, peer, field, bytes) do
    acc
    |> Map.put_new(peer, %{in_bytes: 0, out_bytes: 0})
    |> Map.update!(peer, fn totals -> Map.update!(totals, field, &(&1 + bytes)) end)
  end

  defp disagreement(_measured, {:machine, _me}), do: nil

  defp disagreement(measured, {:link, a, b}) do
    case {compare(measured, a, b), compare(measured, b, a)} do
      {nil, nil} -> nil
      {out, incoming} -> %{out: out, in: incoming}
    end
  end

  # Only buckets both ends reported are compared: a bucket one side alone saw
  # is a gap on the other, not a disagreement.
  defp compare(%{sent: sent, received: received}, from, to) do
    {sender, receiver} =
      for {{_at, ^from, ^to} = key, bytes} <- sent,
          Map.has_key?(received, key),
          reduce: {0, 0} do
        {sender, receiver} -> {sender + bytes, receiver + Map.fetch!(received, key)}
      end

    largest = max(sender, receiver)

    if largest > 0 and abs(sender - receiver) > @disagreement * largest,
      do: %{sender_bytes: sender, receiver_bytes: receiver}
  end
end
