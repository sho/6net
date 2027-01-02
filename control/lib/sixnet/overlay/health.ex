defmodule Sixnet.Overlay.Health do
  @moduledoc """
  The overlay liveness signals design §18 names, per organization.

  `report/1` answers head reachability, fan-out lag, nodes below the capability
  floor, config revisions a node has not come back for, recent enrollment
  refusals, a count of registered enrollments stalled short of exchange,
  whether the network has its gateway, and whether its slug is one DNS label.
  The last is read off the network it is given.
  Every read but one is a projection; the single live call is
  `Sixnet.Overlay.Head.Client.ping/0` (a 2 s probe through the one net door),
  whose timeout answers `reachable: false` with the elapsed time rather than
  crashing the report — `{:error, _}` is matched on, never rescued.

  Fan-out lag is `max(overlay_changes.seq) - overlay_head_cursors.acked_seq`,
  which is **global** rather than per-organization because there is one head; the
  same number appears in every org's report.

  ## `stale_config_revisions` is what the data can answer

  Phase 1 has no node-side config acknowledgement channel — a node long-polls
  its config and reports no revision back — so the plan's `acknowledged` revision
  cannot be read. The real, available signal is a config **rendered after the
  node's last heartbeat**: a node whose newest `node_config_revisions` row is
  younger than its `node_presence.last_seen_at` has not yet come back to pull it.
  The entry carries `last_seen_at` and `rendered_at` in place of an
  acknowledgement number that does not exist yet.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Capver
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Head.Cursor
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Repo

  # A liveness probe on someone's health check is not worth a long wait.
  @ping_timeout_ms 2_000

  # The window enrollment refusals are counted over (master §4.4, design §18).
  @refusals_window_seconds 86_400

  # A small, representative slice of the refusals, not the whole list.
  @refusals_sample 10

  # A registered enrollment idling this long without reaching `exchanged` is
  # surfaced for an operator — a generous bound, not a start-exchange deadline
  # (there is none; `trade_bound/2` accepts a registered node without one). The
  # number is a threshold for a human-facing count, never a trigger: Part B is
  # observability only, so nothing here revokes, sweeps, expires, or mutates.
  @stalled_after_seconds 3_600

  @doc "The overlay health signals for one organization."
  @spec report(%{
          required(:id) => Ecto.UUID.t(),
          required(:slug) => String.t(),
          optional(atom()) => term()
        }) :: map()
  def report(%{id: _, slug: slug} = org) do
    %{
      head: head_report(),
      fan_out: fan_out_report(),
      below_capver_floor: below_capver_floor(org),
      stale_config_revisions: stale_config_revisions(org),
      enrollment_refusals_24h: enrollment_refusals(org),
      stalled_enrollments: stalled_enrollments(org),
      gateway: %{status: gateway_status(org)},
      slug: %{status: if(Network.one_label?(slug), do: :ok, else: :not_one_label)}
    }
  end

  # `:approved` is `Sixnet.Overlay.Grants.gateway_service/1`, the question a
  # render asks, and no other reading of the rows: a network a render treats as
  # having its gateway says so here, and one it waits for never does.
  #
  # Past that it is the network's gateway listeners as they stand. One that is
  # not removed is at most one (`node_services_one_gateway_per_org`). A removed
  # one counts only on a node that still holds its place: that is the network
  # `Sixnet.Overlay.GatewayPlacementWorker` leaves alone.
  defp gateway_status(org) do
    if Grants.gateway_service(org.id), do: :approved, else: unserved(org)
  end

  defp unserved(org) do
    listeners =
      NodeService
      |> join(:inner, [service], grant in NodeGrant,
        on:
          grant.node_id == service.node_id and
            grant.organization_id == service.organization_id and grant.status == :active
      )
      |> where([service], service.organization_id == ^org.id and service.kind == :gateway)
      |> select([service], service.status)
      |> Repo.all()

    cond do
      Enum.any?(listeners, &(&1 != :removed)) -> :declared
      listeners != [] -> :removed
      true -> :none
    end
  end

  defp head_report do
    started = System.monotonic_time(:millisecond)
    result = Client.ping(receive_timeout: @ping_timeout_ms)
    elapsed = System.monotonic_time(:millisecond) - started

    %{reachable: result == :ok, latency_ms: elapsed, checked_at: DateTime.utc_now()}
  end

  defp fan_out_report do
    max_seq = Store.tail()
    cursor = Cursor.get()
    acked = if cursor, do: cursor.acked_seq, else: 0

    %{
      max_seq: max_seq,
      head_acked_seq: acked,
      lag: max(max_seq - acked, 0),
      served_at: cursor && cursor.served_at
    }
  end

  defp below_capver_floor(org) do
    floor = Capver.floor()

    NodePresence
    |> join(:inner, [presence], grant in NodeGrant,
      on: grant.node_id == presence.node_id and grant.organization_id == ^org.id
    )
    |> join(:inner, [presence, _grant], node in Node, on: node.id == presence.node_id)
    |> where([presence, grant, _node], grant.status == :active and presence.capver < ^floor)
    |> select([presence, _grant, node], %{
      node_id: node.id,
      name: node.name,
      capver: presence.capver
    })
    |> Repo.all()
    |> named_in(org)
    |> Enum.map(&Map.put(&1, :floor, floor))
  end

  defp stale_config_revisions(org) do
    latest =
      from(revision in NodeConfigRevision,
        group_by: revision.node_id,
        select: %{node_id: revision.node_id, revision: max(revision.revision)}
      )

    NodeConfigRevision
    |> join(:inner, [config], newest in subquery(latest),
      on: newest.node_id == config.node_id and newest.revision == config.revision
    )
    |> join(:inner, [config, _newest], grant in NodeGrant,
      on: grant.node_id == config.node_id and grant.organization_id == ^org.id
    )
    |> join(:inner, [config, _newest, _grant], node in Node, on: node.id == config.node_id)
    |> join(:inner, [config, _newest, _grant, _node], presence in NodePresence,
      on: presence.node_id == config.node_id
    )
    |> where(
      [config, _newest, grant, _node, presence],
      grant.status == :active and config.at > presence.last_seen_at
    )
    |> select([config, _newest, _grant, node, presence], %{
      node_id: node.id,
      name: node.name,
      latest: config.revision,
      rendered_at: config.at,
      last_seen_at: presence.last_seen_at
    })
    |> Repo.all()
    |> named_in(org)
  end

  # What the organization calls each node, which is not what another tenant
  # with the same device does.
  defp named_in(rows, org) do
    names = rows |> Enum.map(& &1.node_id) |> NodeClaims.names_in(org.id)
    Enum.map(rows, &%{&1 | name: Map.fetch!(names, &1.node_id)})
  end

  defp enrollment_refusals(org) do
    since = DateTime.add(DateTime.utc_now(), -@refusals_window_seconds, :second)

    refusals =
      Enrollment
      |> where([enrollment], enrollment.organization_id == ^org.id)
      |> where([enrollment], enrollment.state in [:refused, :compromised])
      |> where([enrollment], enrollment.updated_at >= ^since)
      |> select([enrollment], %{
        enrollment_id: enrollment.id,
        at: enrollment.updated_at,
        state: enrollment.state
      })
      |> Repo.all()

    %{
      refused: Enum.count(refusals, &(&1.state == :refused)),
      compromised: Enum.count(refusals, &(&1.state == :compromised)),
      sample: refusals |> Enum.sort_by(& &1.at, {:desc, DateTime}) |> Enum.take(@refusals_sample)
    }
  end

  # `registered` enrollments this org owns that never reached `exchanged` and
  # have sat past the bound. A count only — an operator sees it and decides;
  # nothing here acts. `registered` is a live, non-terminal state, so an
  # enrollment that did exchange, expire, refuse or was compromised has moved
  # off it and is excluded by the state filter alone.
  #
  # `inserted_at`, NOT `updated_at`: the age has to survive a projection rebuild.
  # `updated_at` is bumped every time the projection is (re)written — a supported
  # `mix ledger.rebuild` would reset it to now and hide every stalled enrollment
  # for another bound. `inserted_at` is set once, when the row is first projected
  # (the mint), and a rebuild's `insert_or_update` leaves it untouched. Mint and
  # registration are seconds apart against a generous bound, so it is the durable
  # "how long has this been stalled" clock.
  defp stalled_enrollments(org) do
    cutoff = DateTime.add(DateTime.utc_now(), -@stalled_after_seconds, :second)

    Enrollment
    |> where([enrollment], enrollment.organization_id == ^org.id)
    |> where([enrollment], enrollment.state == :registered)
    |> where([enrollment], enrollment.inserted_at < ^cutoff)
    |> select([enrollment], count(enrollment.id))
    |> Repo.one()
  end
end
