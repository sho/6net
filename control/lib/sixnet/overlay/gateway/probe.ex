defmodule Sixnet.Overlay.Gateway.Probe do
  @moduledoc """
  The mothership's own measurement of whether a node answers over the overlay.

  It is the ONE Phase-1 caller of `Sixnet.Overlay.Gateway.Lease` (master
  §S4), and that is half of its purpose: a door nothing walks through is a
  door nobody finds out is nailed shut. The other half is the reading itself —
  a heartbeat is what a node says about itself, and this is what we can see
  from here, which is the pair of facts an operator needs to tell "the node is
  gone" from "the path to it is".

  ## A reading, never an exception

  `probe/2` answers a map whatever happened. A gateway that refused the lease,
  a gateway that did not answer at all, a socket that would not open, a dial
  that ran out of budget — every one of them is a reason on an unreachable
  reading, and none of them is raised. That is what makes the caller an Oban
  job that never fails: a probe that crashed would be retried, and a retry of
  a measurement is a second measurement, not a repair.

  There is no `{:ok, reading}`. The function has one outcome, so a tuple would
  have a branch nobody can reach; the two-tuple rule is for functions that can
  fail.

  ## What a successful dial proves

  A successful TCP connect proves the gateway leased a listener and that listener
  accepted a TCP connection. The gateway then dials the service's overlay address
  — and **this probe performs a recv after connecting** to distinguish "the gateway
  bound its listener" from "the far node answered". If the socket closes
  immediately (`:closed` or a fast close), the far node was unreachable and the
  gateway closed the lease socket within its dial timeout. If the recv times out
  (`:timeout`) with the socket still open, the connection made it through to the
  far node.

  A reachable reading therefore means "the lease path works and the node answered".
  It is still the cheap check: the probe sends no payload and expects none, so it
  proves the socket opened, not that the node's handler is healthy. S9's
  `net_health` is where a stronger check belongs.

  ## The scope

  `due/1` answers approved `api` services on active nodes, and an `api`
  service is the node's own overlay listener — the one kind every owner may
  declare (`Sixnet.Overlay.Services`), so it is the one kind that means the
  same thing about a laptop, a server and a case runtime. A `gateway` service
  is deliberately not in it: the gateway is what every probe travels through,
  so leasing a connection to it would be the app asking the gateway about
  itself, which no reading about the fleet depends on.

  Oldest measurement first, and a node never measured before either of them,
  so a bounded pass rotates through the fleet rather than re-probing the same
  prefix of it forever.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Gateway.Lease
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Repo

  # Long enough for a lease to be accepted and a docker-network socket to open,
  # short enough that a pass of unreachable nodes finishes. The lease request
  # has its own separate 5s budget (`Lease`), so the worst case for one probe
  # is lease connect_timeout (5s) + receive_timeout (5s) + this dial (2s) ≈ 12s,
  # not 7s.
  @default_timeout_ms 2_000

  @typedoc """
  What the mothership saw.

  `latency_ms` is the dial alone — the lease request is not in it, because a
  slow gateway is a fact about the gateway and not about the node being
  measured. `reason` is the lease's own refusal vocabulary
  (`t:Sixnet.Overlay.Gateway.Lease.refusal/0`) or the socket's, unchanged:
  a `:econnrefused` means what `:gen_tcp` means by it.
  """
  @type reading ::
          %{reachable: true, latency_ms: non_neg_integer()}
          | %{reachable: false, reason: term()}

  @doc """
  Leases one connection to `service` and reports whether it opened.

  `:timeout_ms` bounds the dial, and defaults to #{@default_timeout_ms}.
  """
  @spec probe(NodeService.t(), keyword()) :: reading()
  def probe(%NodeService{id: id}, opts \\ []) do
    case Lease.acquire(id) do
      {:ok, lease} -> dial(lease, Keyword.get(opts, :timeout_ms, @default_timeout_ms))
      {:error, reason} -> %{reachable: false, reason: reason}
    end
  end

  @doc """
  At most `limit` services owed a probe, the longest unmeasured first.

  A node with no presence row has never been heard from and has never been
  measured, so it sorts with the never-probed — which is where an operator
  wants it.
  """
  @spec due(pos_integer()) :: [NodeService.t()]
  def due(limit) when is_integer(limit) and limit > 0 do
    NodeService
    |> join(:inner, [service], node in Node, on: node.id == service.node_id)
    |> join(:left, [service], presence in NodePresence, on: presence.node_id == service.node_id)
    |> where([service], service.kind == :api and service.status == :approved)
    |> where([service, node], node.status == :active)
    |> order_by([service, _node, presence],
      asc_nulls_first: presence.last_probe_at,
      asc: service.id
    )
    |> limit(^limit)
    |> Repo.all()
  end

  # The lease's `host` is on the kamal docker network and never on the overlay:
  # the overlay hop is the gateway's side of it. The connection is closed after
  # the recv check — a lease is one connection, and holding it would be holding
  # a listener the design gave up on purpose.
  defp dial(%{host: host, port: port}, timeout_ms) do
    started = System.monotonic_time(:millisecond)

    with {:ok, socket} <-
           :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false], timeout_ms),
         # A successful TCP connect only proves the gateway BOUND its listener,
         # not that the far node answered. The gateway closes the socket within
         # its dial timeout if the onward overlay dial fails, so do a recv:
         # {:error, :closed} or a fast close => node unreachable;
         # {:error, :timeout} (still open) => reachable.
         reading <- check_reachability(socket, timeout_ms) do
      :ok = :gen_tcp.close(socket)
      Map.put(reading, :latency_ms, System.monotonic_time(:millisecond) - started)
    else
      {:error, reason} -> %{reachable: false, reason: reason}
    end
  end

  # Perform a zero-byte recv to check if the far node answered. An immediate
  # close means the gateway's onward overlay dial failed; a timeout with the
  # socket still open means the connection made it through.
  defp check_reachability(socket, timeout_ms) do
    case :gen_tcp.recv(socket, 0, timeout_ms) do
      {:error, :timeout} ->
        # The socket is still open after the timeout, which means the connection
        # made it to the far node. This is a reachable reading.
        %{reachable: true}

      {:error, :closed} ->
        # The socket closed immediately, which means the gateway's onward dial
        # failed. The node is unreachable.
        %{reachable: false, reason: :closed}

      {:ok, _data} ->
        # Unexpected: a node's API listener should not send data unsolicited.
        # But if it does, the socket is open and the node answered, so reachable.
        %{reachable: true}
    end
  end
end
