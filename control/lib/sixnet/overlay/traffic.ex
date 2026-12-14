defmodule Sixnet.Overlay.Traffic do
  @moduledoc """
  6net traffic: per-peer bytes the connectors report, live and summarized
  (docs/superpowers/specs/2026-10-31-6net-traffic-design.md).

  Metrics, not facts (design decision 5): lossy by design, never billed, never
  a decision's input. `record/2` files a batch, `watch/2` and `subscribe/1`
  feed the live graph, `summary/3` answers the detail pane and the
  `net_traffic` tools. Authorization is `Sixnet.Overlay`'s, at its doors;
  the MCP tools authorize before calling `summary/3`.
  """

  import Ecto.Query

  require Logger

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Traffic.Attribution
  alias Sixnet.Overlay.Traffic.Coverage
  alias Sixnet.Overlay.Traffic.Live
  alias Sixnet.Overlay.Traffic.Read
  alias Sixnet.Overlay.Traffic.Store
  alias Sixnet.Repo

  # Design decision 2: every 10 s normally, every 2 s while somebody watches.
  @watched_interval_ms 2_000
  @default_interval_ms 10_000

  @type peer :: %{
          peer: String.t(),
          from: non_neg_integer(),
          rx: [non_neg_integer()],
          tx: [non_neg_integer()],
          last_handshake: non_neg_integer() | nil
        }

  @type batch :: %{
          peers: [peer()],
          covered: [{integer(), integer()}],
          dropped_from: integer() | nil,
          dropped_to: integer() | nil
        }

  @type recorded :: %{
          next_interval_ms: pos_integer(),
          accepted: non_neg_integer(),
          duplicate: non_neg_integer(),
          out_of_window: non_neg_integer(),
          covered: non_neg_integer(),
          coverage_out_of_window: non_neg_integer(),
          refused: non_neg_integer(),
          unresolved: non_neg_integer(),
          unplaced: non_neg_integer()
        }

  @doc """
  Files one node's batch: each peer row under the organization whose /64
  holds the peer, where the node holds a grant (A1) and the peer is a node
  with a grant there, deduped against that organization's ring (A2). The seconds the batch covers go to
  `Sixnet.Overlay.Traffic.Coverage` once — coverage is the node's, not an
  organization's, so a gateway writes one row a minute however many
  organizations it serves. A1 needs no check there: a batch only covers the
  node whose credential sent it.

  Counts what was new, a duplicate, outside the ring's window
  (`out_of_window`, peer seconds), newly covered, covered outside the window
  (`coverage_out_of_window`), refused (A1), unresolved and unplaced; logs
  both out-of-window counts, the refused, unresolved and unplaced, and any
  gap the node reported. `next_interval_ms` is the answer the node obeys.
  `opts[:coverage]` names another coverage server (tests).
  """
  @spec record(Node.t(), batch(), keyword()) :: {:ok, recorded()}
  def record(%Node{} = reporter, %{peers: peers, covered: covered} = batch, opts \\ []) do
    split = Attribution.split(reporter, peers)

    counts =
      Enum.reduce(split.by_org, %{accepted: 0, duplicate: 0, out_of_window: 0}, fn
        {org_id, rows}, sums ->
          {:ok, counts} = Live.ingest(org_id, reporter.id, rows)
          Map.merge(sums, counts, fn _field, one, other -> one + other end)
      end)

    {:ok, coverage} = cover(reporter.id, covered, Keyword.get(opts, :coverage, Coverage))

    counts =
      Map.merge(counts, %{
        covered: coverage.covered,
        coverage_out_of_window: coverage.out_of_window
      })

    log(reporter, batch, split, counts)

    {:ok,
     Map.merge(counts, %{
       next_interval_ms: next_interval_ms(split.places),
       refused: split.refused |> Map.values() |> Enum.sum(),
       unresolved: split.unresolved |> Map.values() |> Enum.sum(),
       unplaced: split.unplaced
     })}
  end

  defp cover(_reporter_id, [], _server), do: {:ok, %{covered: 0, out_of_window: 0}}
  defp cover(reporter_id, covered, server), do: Coverage.cover(reporter_id, covered, server)

  @doc """
  How soon a node serving `org_ids` should send again: 2 s while anybody
  watches any of those organizations' Network pages, 10 s otherwise. Reads
  the registry value only — no call into any process.
  """
  @spec next_interval_ms([Ecto.UUID.t()]) :: pos_integer()
  def next_interval_ms(org_ids) do
    if Enum.any?(org_ids, &Live.watched?/1),
      do: @watched_interval_ms,
      else: @default_interval_ms
  end

  @doc """
  Registers `pid` as watching the organization; answers the organization's
  process, which the caller monitors and watches again on its DOWN, and the
  fifteen-minute ring (`Sixnet.Overlay.Traffic.Live.watch/2`).
  """
  @spec watch(Ecto.UUID.t(), pid()) :: {:ok, pid(), Live.ring()}
  defdelegate watch(org_id, pid), to: Live

  @doc """
  Subscribes the caller to the organization's link rates, once however often
  it asks. Authorize first: this checks nothing; `Sixnet.Overlay.watch_traffic/1`
  is the door.
  """
  @spec subscribe(Ecto.UUID.t()) :: :ok | {:error, term()}
  defdelegate subscribe(org_id), to: Live

  @doc """
  One machine's traffic — or, with `"peer"`, one link's, read from the
  machine's side — over a window: totals, at most sixty points, the top
  peers named, and, for a link, where its two ends disagree.

  `args` are string-keyed as a tool or a query string gives them: `"machine"`
  (a node id or this organization's DNS label), `"peer"`, `"window"` (`15m`,
  `1h` — the default —, `24h`, `7d`, `30d`) and `"top"` (1..50, default 5).
  `15m` reads the live ring once it has run the whole window, minute rows
  until then (after a deploy, say) and while there is none; `1h`/`24h` read
  minute rows; `7d`/`30d` read hour rows up to the newest rolled hour and
  minute rows after it. Only rows naming the machine or the peer are read.

  `opts`: `:now` (default `DateTime.utc_now/0`) and `:coverage`, the coverage
  server a `15m` read asks (default the application's; tests name their own).
  """
  @spec summary(Network.ref(), map(), keyword()) :: {:ok, map()} | {:error, atom()}
  def summary(%{id: _} = org, args, opts \\ []) do
    with {:ok, window} <- Read.window(Map.get(args, "window", "1h")),
         {:ok, top} <- top(Map.get(args, "top", 5)),
         {:ok, subject, measuring} <- subject(org, args) do
      unix = opts |> Keyword.get_lazy(:now, &DateTime.utc_now/0) |> DateTime.to_unix()
      source = source(org.id, window, unix)
      frame = Read.frame(window, seconds_of(source), unix)

      reading = %{
        org_id: org.id,
        nodes: nodes(subject),
        measuring: measuring,
        coverage: Keyword.get(opts, :coverage, Coverage)
      }

      {rows, coverage} = fetch(reading, source, frame)
      summary = Read.summarize(rows, coverage, subject, frame, top)

      {:ok,
       Map.merge(summary, %{
         window: window.name,
         machine: machine_of(subject),
         peer: peer_of(subject),
         top_peers: named(summary.top_peers)
       })}
    end
  end

  # A query string gives "10"; a tool gives 10.
  defp top(count) when is_integer(count) and count in 1..50, do: {:ok, count}

  defp top(count) when is_binary(count) do
    case Integer.parse(count) do
      {parsed, ""} -> top(parsed)
      _not_an_integer -> {:error, :invalid_top}
    end
  end

  defp top(_count), do: {:error, :invalid_top}

  # The subject, and the ends whose coverage speaks for it: those whose grant
  # HERE is active. Coverage has no organization — it is the node's wherever
  # it is measuring — so a node that left this organization and serves
  # another would otherwise read as measuring here. Its rows from its time
  # here still show; its bins without rows read nil.
  defp subject(org, args) do
    with {:ok, machine} <- machine_grant(org, Map.get(args, "machine")),
         {:ok, peer} <- peer_grant(org, Map.get(args, "peer")) do
      subject =
        if peer,
          do: {:link, machine.node_id, peer.node_id},
          else: {:machine, machine.node_id}

      measuring = for %NodeGrant{status: :active} = grant <- [machine, peer], do: grant.node_id
      {:ok, subject, measuring}
    end
  end

  defp machine_grant(_org, nil), do: {:error, :machine_required}
  defp machine_grant(org, ref), do: grant(org, ref)

  defp peer_grant(_org, none) when none in [nil, ""], do: {:ok, nil}
  defp peer_grant(org, ref), do: grant(org, ref)

  # A ref that is not a string — a JSON number, say — names no node.
  defp grant(org, ref) do
    case Inspection.resolve_grant(org, ref) do
      {:ok, grant} -> {:ok, grant}
      :not_found -> {:error, :unknown_node}
    end
  end

  defp nodes({:machine, me}), do: [me]
  defp nodes({:link, me, other}), do: [me, other]

  defp machine_of({:machine, me}), do: me
  defp machine_of({:link, me, _other}), do: me
  defp peer_of({:machine, _me}), do: nil
  defp peer_of({:link, _me, other}), do: other

  # A ring younger than the window — the process started after a deploy or a
  # crash, or not at all — misses what the minute rows already hold.
  defp source(org_id, %{source: :ring, seconds: seconds}, unix) do
    case Live.started_at(org_id) do
      started when is_integer(started) and started <= unix - seconds -> :ring
      _young_or_none -> :minutes
    end
  end

  defp source(_org_id, window, _unix), do: window.source

  defp seconds_of(:ring), do: 1
  defp seconds_of(:minutes), do: 60
  defp seconds_of(:hours), do: 3_600

  # `{rows, coverage}` for the frame, from wherever the window reads. The ring
  # can stop between `source/3` and here; its rows are then none, and the
  # covered seconds still tell an idle bin from a silent one.
  defp fetch(reading, :ring, frame) do
    rows =
      case Live.rows(reading.org_id, frame.start) do
        {:ok, rows} -> Enum.filter(rows, &naming?(&1, reading.nodes))
        :not_running -> []
      end

    covered = Coverage.covered_seconds(reporting(reading, rows), frame.start, reading.coverage)

    coverage =
      for {reporter_id, seconds} <- covered, second <- seconds do
        %{bucket_start: Store.at(second), reporter_node_id: reporter_id, seconds_seen: 1}
      end

    {rows, coverage}
  end

  defp fetch(reading, :minutes, frame) do
    start = Store.at(frame.start)
    finish = Store.at(finish(frame))
    rows = Store.rows(reading.org_id, reading.nodes, 60, start, finish)
    {rows, Store.coverage(reporting(reading, rows), 60, start, finish)}
  end

  # Hour rows up to the newest rolled hour, minute rows after it: the hours the
  # rollup has not reached yet (A3's grace) are still drawn. Coverage the same.
  defp fetch(reading, :hours, frame) do
    start = Store.at(frame.start)
    finish = Store.at(finish(frame))

    frontier =
      case Store.hour_frontier(reading.org_id, reading.measuring) do
        nil -> start
        rolled -> Enum.max([start, Enum.min([rolled, finish], DateTime)], DateTime)
      end

    rows =
      Store.rows(reading.org_id, reading.nodes, 3_600, start, frontier) ++
        Store.rows(reading.org_id, reading.nodes, 60, frontier, finish)

    reporting = reporting(reading, rows)

    {rows,
     Store.coverage(reporting, 3_600, start, frontier) ++
       Store.coverage(reporting, 60, frontier, finish)}
  end

  defp naming?(row, nodes), do: row.reporter_node_id in nodes or row.peer_node_id in nodes

  # The nodes whose coverage the read needs: the subject's ends, and every
  # other node in the rows whose grant here is active — a flow takes its
  # sender's figure wherever the sender was measuring, and the receiver's only
  # where it was not (`Sixnet.Overlay.Traffic.Flows`). Only the subject's
  # ends decide a gap (`Sixnet.Overlay.Traffic.Read`).
  defp reporting(reading, rows) do
    others =
      rows
      |> Enum.flat_map(&[&1.reporter_node_id, &1.peer_node_id])
      |> Enum.reject(&(is_nil(&1) or &1 in reading.measuring))
      |> Enum.uniq()

    active =
      Repo.all(
        from(grant in NodeGrant,
          where:
            grant.organization_id == ^reading.org_id and grant.status == :active and
              grant.node_id in ^others,
          select: grant.node_id
        )
      )

    reading.measuring ++ active
  end

  defp finish(frame), do: frame.start + frame.bins * frame.bin_seconds

  defp named(peers) do
    ids = for %{key: key} <- peers, not String.starts_with?(key, "address:"), do: key

    names =
      Repo.all(from(node in Node, where: node.id in ^ids, select: {node.id, node.name}))
      |> Map.new()

    Enum.map(peers, fn peer ->
      case peer.key do
        "address:" <> address ->
          %{
            node_id: nil,
            address: address,
            name: address,
            in_bytes: peer.in_bytes,
            out_bytes: peer.out_bytes
          }

        node_id ->
          %{
            node_id: node_id,
            address: nil,
            name: Map.get(names, node_id, node_id),
            in_bytes: peer.in_bytes,
            out_bytes: peer.out_bytes
          }
      end
    end)
  end

  defp log(reporter, batch, split, counts) do
    Enum.each(split.refused, fn {org_id, count} ->
      Logger.warning(
        "traffic: node #{reporter.id} named #{count} peer row(s) in organization #{org_id}, " <>
          "where it holds no grant; not stored"
      )
    end)

    Enum.each(split.unresolved, fn {org_id, count} ->
      Logger.warning(
        "traffic: node #{reporter.id} named #{count} peer row(s) in organization #{org_id} " <>
          "that no node with a grant there holds; not stored"
      )
    end)

    # A warning, not info: a peer outside every organization's /64 means a
    # connector and this deploy disagree about the address space.
    if split.unplaced > 0 do
      Logger.warning(
        "traffic: node #{reporter.id} named #{split.unplaced} peer(s) outside every " <>
          "organization's /64; not stored"
      )
    end

    if counts.out_of_window > 0 do
      Logger.warning(
        "traffic: node #{reporter.id} sent #{counts.out_of_window} second(s) outside the " <>
          "last fifteen minutes by our clock; not stored"
      )
    end

    if counts.coverage_out_of_window > 0 do
      Logger.warning(
        "traffic: node #{reporter.id} covered #{counts.coverage_out_of_window} second(s) " <>
          "outside the last fifteen minutes by our clock; not counted as measured"
      )
    end

    case batch do
      %{dropped_from: first, dropped_to: last} when is_integer(first) and is_integer(last) ->
        Logger.info("traffic: node #{reporter.id} lost seconds #{first}..#{last} to its buffer")

      _no_gap ->
        :ok
    end
  end
end
