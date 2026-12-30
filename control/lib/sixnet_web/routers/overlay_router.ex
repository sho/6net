defmodule SixnetWeb.OverlayRouter do
  @moduledoc """
  The node-facing surface: the endpoints in master §2.2 that a Connector
  reaches over the overlay, through the gateway.

  A plain `Plug.Router` rather than a second Phoenix endpoint (master §0): it
  answers a handful of routes to one kind of caller, it is bound to its own port
  by `Sixnet.Overlay.Listener`, and none of the endpoint's session, CSRF or
  LiveView plumbing means anything to a program holding a bearer.

  | Route | Who it is | What it answers |
  |---|---|---|
  | `POST /overlay/enroll/exchange` | the nonce | the node's two secrets, once |
  | `POST /overlay/enroll/attach` | the node credential and the nonce | the network joined: a device already on 6net, given to a second tenant |
  | `POST /overlay/enroll/describe` | the node credential and the nonce | every network an enrolment would put the device in, which uses nothing |
  | `GET /overlay/self/config` | the node credential | the config document, long-polled; `trust` is the roots the node verifies the gateway with, and `trust_from` the revision it installed them from |
  | `POST /overlay/self/presence` | the node credential | 204 |
  | `POST /overlay/self/refusals` | the node credential | 204, refused attempts (≤256 edges, ≤1/min) |
  | `POST /overlay/self/traffic` | the node credential | 200 `{"next_interval_ms"}`, per-peer bytes (≤1024 peers, ≤512 KB decompressed, gzip, ≤1/900 ms) |
  | `POST /overlay/egress/admit` | the relay's credential | the CONNECT decision (S5) |
  | `POST /overlay/egress/close` | the relay's credential | 204, the byte report (S5) |

  One more path is served on this listener and belongs to nobody in that table:
  `/internal/*` is `SixnetWeb.OverlayInternalRouter`, the gateway's own door
  on the docker-network side, and it is branched to **before** the ingress plug
  because its caller has no overlay address at all. See that module.

  ## Where it lives, and why not `lib/gentility/overlay/`

  Master §1's layout names `lib/gentility/overlay/router.ex`. It is here
  instead, beside the two plugs it composes: Tasks 7–8 put those in
  `SixnetWeb.Plugs` because a plug is a surface, and a router made of them
  is the same kind of thing. A `Sixnet.*` module reaching into
  `SixnetWeb.Plugs` would be a domain module depending on a surface, which
  is the one direction this repo does not allow.

  It decides nothing. Every route reads a header or a body, calls one function
  on `Sixnet.Overlay`, and turns the answer into a status code.

  ## The pipeline, cheapest refusal first

  `OverlayIngress` before `Plug.Parsers`, and that is the whole pipeline: an
  unresolvable peer is refused before a body is read off it. Everything after
  it is the route's own, because the routes do not authenticate the same way.

  Master §2.1 puts `X-Node-Capver` on **every** node request, but the pipeline
  is the wrong place to spend it. All but one of the routes carry a credential,
  and a caller who cannot prove who it is must not learn which versions this
  deploy will talk to — so `OverlayNodeAuth` folds `OverlayCapver.admit/1`
  into its own `with`, credential first, and a bad bearer is a 401 whatever
  version it claims. The exchange is the one route with no credential to
  present (the nonce is its authentication), so it runs `OverlayCapver` on its
  own. Every route, one spelling of each refusal, and nothing tells a
  stranger about versions.

  ## Every answer is JSON with one key

  The caller is a program. It cannot be shown a page, so a refusal has to say
  on the wire what it means, and `handle_errors/2` is what keeps that true for
  the failures no route wrote a clause for — a malformed JSON body is a 400
  `invalid_request` and never a stack trace.
  """

  use Plug.Router
  use Plug.ErrorHandler

  alias Sixnet.Overlay
  alias SixnetWeb.OverlayInternalRouter
  alias SixnetWeb.OverlayRefusalsRateLimiter
  alias SixnetWeb.OverlayTrafficRateLimiter
  alias SixnetWeb.Plugs.OverlayBodyReader
  alias SixnetWeb.Plugs.OverlayCapver
  alias SixnetWeb.Plugs.OverlayIngress
  alias SixnetWeb.Plugs.OverlayNodeAuth

  require Logger

  # Master §2.2's ceiling. A node may ask for less and never for more: the
  # window is the mothership's to bound, because it is the mothership's
  # connection slot that is held open for it.
  @max_poll_ms 60_000

  @capver OverlayCapver.init([])
  @node_auth OverlayNodeAuth.init([])

  # Before `OverlayIngress`, and it has to be: `/internal/*` belongs to the
  # gateway on the docker network, which has no overlay address and would be
  # refused as `no_overlay_peer` by the very first plug. `Plug.Router`'s own
  # `forward` cannot do this — it runs at `:dispatch`, after every pipeline
  # plug — so the branch is a function plug that hands the request to the
  # other router and halts. `SixnetWeb.OverlayRouterTest` pins the ordering.
  plug :route_internal

  plug OverlayIngress

  # `Plug.Parsers`' default `:length` is 8 MB. `OverlayIngress` runs first, but
  # it only attributes the peer — it does not credential it — so an
  # unauthenticated caller the gateway merely forwarded from could still make
  # this listener buffer 8 MB before `OverlayNodeAuth` ever gets to say no.
  # Every route reads at most 64 KB but one: a traffic batch, which the body
  # reader lets reach 512 KB decompressed (6net traffic design) and inflates
  # with that cap held throughout. The reader is named through this module so
  # the router gains no compile-time edge for it.
  plug Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason,
    length: 65_536,
    body_reader: {__MODULE__, :read_overlay_body, []}

  plug :match
  plug :dispatch

  # The nonce IS the authentication (master §2.2): the node has no credential
  # yet, and the thing it cannot forge is the address the gateway attributed to
  # it, which `OverlayIngress` has already resolved.
  post "/overlay/enroll/exchange" do
    versioned(conn, fn conn ->
      case exchange_request(conn.body_params) do
        {:ok, request} ->
          exchanged(conn, Overlay.node_exchange(conn.assigns.overlay_node, request))

        :error ->
          json(conn, 422, %{error: :invalid_request})
      end
    end)
  end

  # The exchange's other half, for a device that has its credential already: the
  # nonce says the second tenant agreed and the credential says which device
  # this is. Both are needed. A nonce alone would let whoever read it give the
  # tenant's person somebody else's machine.
  post "/overlay/enroll/attach" do
    authenticated(conn, fn conn ->
      case exchange_request(conn.body_params) do
        {:ok, request} ->
          attached(conn, Overlay.attach_node(conn.assigns.overlay_node, request))

        :error ->
          json(conn, 422, %{error: :invalid_request})
      end
    end)
  end

  # What a device is told before its person agrees to `attach`: every network
  # the enrolment would put it in, in this control plane's words. The same two
  # proofs as the attach, and nothing is spent or written.
  post "/overlay/enroll/describe" do
    authenticated(conn, fn conn ->
      case exchange_request(conn.body_params) do
        {:ok, request} ->
          described(conn, Overlay.describe_enrollment(conn.assigns.overlay_node, request))

        :error ->
          json(conn, 422, %{error: :invalid_request})
      end
    end)
  end

  get "/overlay/self/config" do
    authenticated(conn, fn conn ->
      node = conn.assigns.overlay_node

      case Overlay.await_node_config(
             node,
             since(conn.params),
             poll_timeout_ms(conn.params),
             conn.params["trust"],
             conn.params["trust_from"]
           ) do
        {:ok, document} ->
          json(conn, 200, document)

        :unchanged ->
          send_resp(conn, 304, "")

        # Not a failure and not a 304: a node with no document at all is not
        # up to date. Master §2.3 spends 409 on exactly this shape for the
        # head's World — "not the state you asked about", without also meaning
        # "and never will be" — and the render is already queued.
        {:error, :not_rendered} ->
          json(conn, 409, %{error: :not_rendered})
      end
    end)
  end

  # Two acts, in order. The row is recorded first — verbatim, including a service
  # the mothership will go on to refuse, because a node advertising something we
  # do not accept is exactly what an operator needs to be able to see
  # (`Sixnet.Overlay.NodePresence`). Then the listeners it named become
  # `node_service_events.declared`, idempotently: a heartbeat re-advertises the
  # whole set every few seconds, so a listener already declared appends nothing.
  # A kind the node's owner may not declare (design §10) is a 422 `kind_refused`
  # — the row survives, the declaration does not.
  post "/overlay/self/presence" do
    authenticated(conn, fn conn ->
      node = conn.assigns.overlay_node

      with {:ok, services} <- advertised_services(conn.body_params),
           {:ok, _presence} <- Overlay.record_presence(node, heartbeat(conn)),
           {:ok, _declared} <- Overlay.declare_advertised_services(node, services) do
        send_resp(conn, 204, "")
      else
        {:error, {:kind_refused, detail}} ->
          json(conn, 422, %{error: :kind_refused, detail: detail})

        {:error, %Ecto.Changeset{} = changeset} ->
          Logger.warning(
            "presence: node #{node.id} sent an invalid heartbeat; 422: " <>
              inspect(Ecto.Changeset.traverse_errors(changeset, &elem(&1, 0)))
          )

          json(conn, 422, %{error: :invalid_request})

        _refused ->
          json(conn, 422, %{error: :invalid_request})
      end
    end)
  end

  # What this node's filter refused, or its engine had no path for, since its
  # last report: at most one batch a minute and 256 edges, keyed on the node
  # the credential names. The bucket is after authentication so a stranger
  # cannot spend a node's tokens. See `Sixnet.Overlay.record_refusals/2` for
  # what a node may say and how many edges; an edge it may not is dropped, not
  # refused.
  post "/overlay/self/refusals" do
    authenticated(conn, fn conn ->
      node = conn.assigns.overlay_node

      with :allow <- OverlayRefusalsRateLimiter.allow?(node.id),
           {:ok, batch} <- refusals_batch(conn.body_params),
           {:ok, _recorded} <- Overlay.record_refusals(node, batch) do
        send_resp(conn, 204, "")
      else
        :deny ->
          Logger.warning(
            "refusals: node #{node.id} reported again inside its window; 429 rate_limited"
          )

          conn
          |> put_resp_header("retry-after", "60")
          |> json(429, %{error: :rate_limited})

        {:error, :too_many_edges} ->
          refused_report(conn, node, :too_many_edges)

        {:error, %Ecto.Changeset{}} ->
          refused_report(conn, node, :invalid_request)

        :error ->
          refused_report(conn, node, :invalid_request)
      end
    end)
  end

  # Per-peer bytes, second by second, from a node's sampler (6net traffic
  # design). `Sixnet.Overlay.Traffic` files each peer row under the
  # organization whose /80 holds the peer, and only where this node holds a
  # grant (A1); a row it may not file is counted and logged, never refused.
  # Lenient: a field this deploy does not know is named in the log and read
  # past. The answer says how soon to send again — 2 s while somebody watches
  # an organization this node serves, 10 s otherwise. Bounded: at most 1024
  # peers a batch, at most 2^36 bytes a peer a second either way (a 422 past
  # it), and a floor of one batch per 900 ms a node, keyed on the
  # node the credential names as for refusals; the connector keeps a batch
  # answered 429 for its next send.
  post "/overlay/self/traffic" do
    authenticated(conn, fn conn ->
      node = conn.assigns.overlay_node

      with :allow <- OverlayTrafficRateLimiter.allow?(node.id),
           {:ok, batch, unknown} <- traffic_batch(conn.body_params) do
        log_unknown_traffic_fields(node, unknown)
        {:ok, recorded} = Overlay.record_traffic(node, batch)
        json(conn, 200, %{next_interval_ms: recorded.next_interval_ms})
      else
        :deny ->
          Logger.warning(
            "traffic: node #{node.id} sent again inside its window; 429 rate_limited"
          )

          conn
          |> put_resp_header("retry-after", "1")
          |> json(429, %{error: :rate_limited})

        :error ->
          Logger.warning(
            "traffic: node #{node.id} sent a batch this deploy cannot read; 422 invalid_request"
          )

          json(conn, 422, %{error: :invalid_request})
      end
    end)
  end

  # Design §6: the relay is authoritative and this route is what makes it so —
  # every CONNECT the relay forwards is a synchronous question here. The 2 s
  # budget lives on the *relay's* side (an admit that does not answer in time is
  # a refusal there), so this needs no timeout of its own; what it needs is to
  # write the fact before it answers, which `Overlay.admit_egress/2` does. A
  # refusal is a decision, not a failure: it is a 200 carrying `decision:
  # "refuse"` and its reason, the same status an admission gets.
  post "/overlay/egress/admit" do
    authenticated(conn, fn conn ->
      case egress_admit_request(conn.body_params) do
        {:ok, request} ->
          {:ok, decision} = Overlay.admit_egress(conn.assigns.overlay_node, request)
          json(conn, 200, decision)

        :error ->
          json(conn, 422, %{error: :invalid_request})
      end
    end)
  end

  # The byte report for a CONNECT the relay had earlier admitted. `:already_closed`
  # is a 204 like a first close: a duplicate is a retry the relay should drop,
  # not an error it should escalate. A `fact_id` the relay never wrote (or that
  # names no admit row) is a 404 — `Overlay.close_egress/2` refuses any fact but
  # this relay's own.
  post "/overlay/egress/close" do
    authenticated(conn, fn conn ->
      case egress_close_request(conn.body_params) do
        {:ok, report} ->
          case Overlay.close_egress(conn.assigns.overlay_node, report) do
            {:ok, _fact} -> send_resp(conn, 204, "")
            {:error, :already_closed} -> send_resp(conn, 204, "")
            {:error, :not_found} -> send_resp(conn, 404, "")
          end

        :error ->
          json(conn, 422, %{error: :invalid_request})
      end
    end)
  end

  match _ do
    json(conn, 404, %{error: :not_found})
  end

  @doc """
  How long this request may hold the connection open.

  `timeout_ms` clamped to `0..#{@max_poll_ms}`, defaulting to the ceiling. A
  node that asks for nonsense gets the default rather than a refusal: the
  parameter is a courtesy, and refusing a poll over it would cost the node its
  config document for a typo.

  Zero is allowed and means "answer now" — the plan wrote the floor as 1, but a
  Connector doing a one-shot read at startup is asking a real question and
  `Sixnet.Overlay.Config.await/3` answers it without a wait.

  Public because the ceiling is the contract and a contract wants a test.
  """
  @spec poll_timeout_ms(map()) :: non_neg_integer()
  def poll_timeout_ms(%{"timeout_ms" => value}) when is_binary(value) do
    case Integer.parse(value) do
      {milliseconds, ""} -> milliseconds |> max(0) |> min(@max_poll_ms)
      _malformed -> @max_poll_ms
    end
  end

  def poll_timeout_ms(_params), do: @max_poll_ms

  # `halt/1` after the call, not before: the internal router has already sent
  # its response, and halting is what stops this one's pipeline carrying on
  # into an ingress check the gateway could never pass.
  # `[]` rather than a hoisted `@internal OverlayInternalRouter.init([])`: a
  # `Plug.Builder` router's `init/1` is the identity function, so hoisting it
  # would buy a compile-time dependency on that module — one more edge on
  # `Sixnet.Architecture.CompileCouplingTest`'s ratchet — in exchange for
  # nothing at all at request time. The two `init/1`s above are hoisted because
  # those plugs do real setup in theirs.
  defp route_internal(%Plug.Conn{path_info: ["internal" | _rest]} = conn, _opts) do
    conn
    |> OverlayInternalRouter.call([])
    |> halt()
  end

  defp route_internal(conn, _opts), do: conn

  @doc false
  # `Plug.Parsers`' body reader. See `SixnetWeb.Plugs.OverlayBodyReader`.
  def read_overlay_body(conn, opts), do: OverlayBodyReader.read_body(conn, opts)

  @impl Plug.ErrorHandler
  def handle_errors(conn, %{reason: reason}) do
    json(conn, status_of(reason), %{error: error_of(reason)})
  end

  defp status_of(%{plug_status: status}), do: status
  # A traffic body that starts as gzip and is corrupt past its magic
  # (`SixnetWeb.Plugs.OverlayBodyReader`).
  defp status_of(%ErlangError{original: :data_error}), do: 400
  defp status_of(_reason), do: 500

  defp error_of(%Plug.Parsers.ParseError{}), do: :invalid_request
  defp error_of(%Plug.Parsers.UnsupportedMediaTypeError{}), do: :invalid_request
  defp error_of(%Plug.Parsers.RequestTooLargeError{}), do: :invalid_request
  defp error_of(%Plug.BadRequestError{}), do: :invalid_request
  defp error_of(%ErlangError{original: :data_error}), do: :invalid_request
  defp error_of(_reason), do: :internal_error

  # The credentialled routes. The plug is called here rather than in the
  # pipeline because the exchange must NOT run it — it has no credential, by
  # design — and a pipeline that ran it would be a pipeline the exchange had to
  # be carved out of. It admits the capver on its way through, after the
  # credential.
  defp authenticated(conn, answer) do
    conn = OverlayNodeAuth.call(conn, @node_auth)

    if conn.halted, do: conn, else: answer.(conn)
  end

  # The one route with no credential, which is why it is also the one route
  # that runs the capver plug. In the pipeline it would run ahead of
  # `OverlayNodeAuth` on the others and answer an unauthenticated caller a
  # 426 naming this deploy's floor; here the credential is always first.
  defp versioned(conn, answer) do
    conn = OverlayCapver.call(conn, @capver)

    if conn.halted, do: conn, else: answer.(conn)
  end

  # `Ecto.UUID.cast/1` before anything reads the row: `Repo.get/2` on a
  # malformed id raises `Ecto.Query.CastError`, and a 500 for a typo tells a
  # node to retry something that will never work. A 422 tells it not to.
  defp exchange_request(%{"enrollment_id" => enrollment_id, "nonce" => nonce})
       when is_binary(nonce) and nonce != "" do
    case Ecto.UUID.cast(enrollment_id) do
      {:ok, cast} -> {:ok, %{enrollment_id: cast, nonce: nonce}}
      :error -> :error
    end
  end

  defp exchange_request(_body), do: :error

  # A surface validates the shape of the body and nothing more — the decision is
  # `Sixnet.Overlay.Egress`'s. A field of the wrong type, one missing
  # altogether, or one outside its column's domain is a relay bug the relay must
  # fix, but a 500 tells it to retry what can never work: it is a 422
  # `invalid_request`, the same answer the exchange gives a malformed body. The
  # surface is the gate for the column bounds precisely so an out-of-domain
  # value never reaches the context (adding the check to the changeset instead
  # would make a bad value read as an unattributable refusal). `source_address`
  # is checked only for being a string here — a value that is not a well-formed
  # overlay address is a refusal the admission itself records (and the address
  # only ever lands in an `:inet` column, which the domain checks below do not
  # apply to), not a request the surface can reject.
  defp egress_admit_request(%{"source_address" => source_address, "host" => host, "port" => port})
       when is_binary(source_address) and is_binary(host) and is_integer(port) do
    if bounded_text?(host) and valid_port?(port) do
      {:ok, %{source_address: source_address, host: host, port: port}}
    else
      :error
    end
  end

  defp egress_admit_request(_body), do: :error

  # `Ecto.UUID.cast/1` before anything reads the row, for the reason
  # `exchange_request/1` gives: `Repo`'s query on a malformed id raises a
  # `CastError`, and a 500 for a typo tells the relay to retry a fact_id that
  # will never resolve. A 422 tells it not to.
  defp egress_close_request(%{
         "fact_id" => fact_id,
         "bytes_to_host" => bytes_to_host,
         "bytes_from_host" => bytes_from_host,
         "close_reason" => close_reason
       })
       when is_integer(bytes_to_host) and is_integer(bytes_from_host) and is_binary(close_reason) do
    with true <- valid_bytes?(bytes_to_host),
         true <- valid_bytes?(bytes_from_host),
         true <- bounded_text?(close_reason),
         {:ok, cast} <- Ecto.UUID.cast(fact_id) do
      {:ok,
       %{
         fact_id: cast,
         bytes_to_host: bytes_to_host,
         bytes_from_host: bytes_from_host,
         close_reason: close_reason
       }}
    else
      _out_of_domain -> :error
    end
  end

  defp egress_close_request(_body), do: :error

  # The egress body's numeric and text columns are narrower than `is_integer`
  # and `is_binary`, and Postgres raises on an insert outside them (a 500 the
  # relay would retry forever). The surface enforces the column domains so an
  # out-of-range value is a 422 before it reaches the context: `port` is
  # `1..65535`, byte counts are unsigned int64, and `host` / `close_reason` are
  # varchar(255) — 255 CODEPOINTS (Postgres counts codepoints; `String.length/1`
  # counts graphemes, so a base char plus combining marks would slip a
  # grapheme cap), with no NUL byte and valid UTF-8.
  @max_field_codepoints 255
  @int64_max 9_223_372_036_854_775_807

  defp valid_port?(port) when is_integer(port), do: port in 1..65_535

  defp valid_bytes?(count) when is_integer(count), do: count in 0..@int64_max

  defp bounded_text?(value) when is_binary(value) do
    String.valid?(value) and not String.contains?(value, <<0>>) and within_codepoints?(value)
  end

  # A byte can hold at most one codepoint, so a value no longer than the cap in
  # bytes is within it and needs no walk; only a longer one is counted, and the
  # 64 KB body limit bounds even that.
  defp within_codepoints?(value) do
    byte_size(value) <= @max_field_codepoints or
      length(String.codepoints(value)) <= @max_field_codepoints
  end

  defp exchanged(conn, {:ok, material}), do: json(conn, 200, material)

  defp exchanged(conn, {:error, reason}) when reason in [:refused, :compromised],
    do: json(conn, 403, %{error: reason})

  # As the ingress answers a device whose own address is in a closed network.
  defp exchanged(conn, {:error, :organization_closed}),
    do: json(conn, 401, %{error: :organization_closed})

  # The hour is up and there is nothing left to be idempotent with. 410 rather
  # than 403: the thing the node is asking for existed and is gone, and its
  # answer is to enrol again rather than to retry this.
  defp exchanged(conn, {:error, :material_purged}),
    do: json(conn, 410, %{error: :material_purged})

  defp described(conn, {:ok, described}), do: json(conn, 200, described)
  defp described(conn, {:error, :refused}), do: json(conn, 403, %{error: :refused})

  # As the attach answers it.
  defp described(conn, {:error, :organization_closed}),
    do: json(conn, 409, %{error: :organization_closed})

  defp attached(conn, {:ok, attached}), do: json(conn, 200, attached)

  defp attached(conn, {:error, reason}) when reason in [:refused, :compromised],
    do: json(conn, 403, %{error: reason})

  defp attached(conn, {:error, reason}) when reason in [:already_claimed, :organization_closed],
    do: json(conn, 409, %{error: reason})

  # The claim waited five seconds for the render lock and did not have it
  # (`Sixnet.Overlay.Nodes.claim/3`). Nothing was written and the enrolment
  # is unspent: the same attach is good again.
  defp attached(conn, {:error, :render_busy}), do: attach_again(conn)

  # The device was joining another network meanwhile. The same.
  defp attached(conn, {:error, {:revocation_orgs_changed, _node_id}}), do: attach_again(conn)

  defp attach_again(conn) do
    conn
    |> put_resp_header("retry-after", "1")
    |> json(503, %{error: :retry})
  end

  # The capver the request was ADMITTED under, not the one the body claims.
  # Both are the node speaking, but only one of them was checked against the
  # floor, and recording the other would put a version in the row that this
  # request was never allowed to use.
  defp heartbeat(conn), do: Map.put(conn.body_params, "capver", conn.assigns.node_capver)

  # The `services` a heartbeat named, shaped for `declare_advertised_services/2`
  # and nothing more: a surface validates the body's shape, never the kinds —
  # which owner may declare which kind is `Sixnet.Overlay.Services`' decision
  # and comes back as `kind_refused`. A `services` that is not a list of
  # `{kind, port}` objects is a relay bug the relay must fix, so it is `:error`
  # → 422, not a 500. Absent altogether is a node reporting no listeners, which
  # is the common beat and an empty list.
  #
  # An entry may say which one organization it is for, as `org_id`
  # (`Sixnet.Overlay.Services.declare_advertised/2`). That is an id or it is
  # the same bug: text of any other form, or what is no text, is `:error` too.
  # Absent or null it is not said, and the entry is as it always was.
  defp advertised_services(%{"services" => services}) when is_list(services) do
    Enum.reduce_while(services, {:ok, []}, fn
      %{"kind" => kind, "port" => port} = service, {:ok, acc}
      when is_binary(kind) and is_integer(port) ->
        case advertised_in(service) do
          {:ok, where} ->
            {:cont, {:ok, acc ++ [Map.merge(advertised_service(kind, port, service), where)]}}

          :error ->
            {:halt, :error}
        end

      _malformed, _acc ->
        {:halt, :error}
    end)
  end

  defp advertised_services(_params), do: {:ok, []}

  # A batch the connector will drop (ruling 11), so this line is the only trace
  # it ever existed.
  defp refused_report(conn, node, error) do
    Logger.warning(
      "refusals: node #{node.id} sent a batch of #{reported_edges(conn.body_params)} " <>
        "edge(s); 422 #{error}"
    )

    json(conn, 422, %{error: error})
  end

  defp reported_edges(%{"edges" => edges}) when is_list(edges), do: length(edges)
  defp reported_edges(_body), do: "unreadable"

  # A refusal report, field by field, shaped for `Overlay.record_refusals/2`.
  # The edge count is the door's to refuse (`too_many_edges`); the 64 KB body
  # cap already bounds how many edges this walks. Every field outside its
  # column's domain is `:error` → 422, for the reason `egress_admit_request/1`
  # gives: a 500 would tell the connector to retry what can never work.
  defp refusals_batch(%{"edges" => edges} = body) when is_list(edges) do
    case Map.get(body, "overflow", 0) do
      overflow when is_integer(overflow) and overflow >= 0 -> refused_edges(edges, overflow)
      _malformed -> :error
    end
  end

  defp refusals_batch(_body), do: :error

  defp refused_edges(edges, overflow) do
    edges
    |> Enum.reduce_while({:ok, []}, fn edge, {:ok, parsed} ->
      case refused_edge(edge) do
        {:ok, edge} -> {:cont, {:ok, [edge | parsed]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, %{edges: Enum.reverse(parsed), overflow: overflow}}
      :error -> :error
    end
  end

  defp refused_edge(%{
         "side" => side,
         "source" => source,
         "destination" => destination,
         "protocol" => "tcp",
         "port" => port,
         "count" => count,
         "first_seen_at" => first_seen_at,
         "last_seen_at" => last_seen_at
       })
       when is_binary(source) and is_binary(destination) and is_integer(port) and
              is_integer(count) and count in 1..2_147_483_647 and is_binary(first_seen_at) and
              is_binary(last_seen_at) do
    with {:ok, side} <- refused_side(side),
         true <- valid_port?(port),
         {:ok, first, _offset} <- DateTime.from_iso8601(first_seen_at),
         {:ok, last, _offset} <- DateTime.from_iso8601(last_seen_at),
         true <- DateTime.compare(first, last) != :gt do
      {:ok,
       %{
         side: side,
         source_address: source,
         destination_address: destination,
         protocol: :tcp,
         port: port,
         count: count,
         first_seen_at: first,
         last_seen_at: last
       }}
    else
      _malformed -> :error
    end
  end

  defp refused_edge(_edge), do: :error

  defp refused_side("destination"), do: {:ok, :destination}
  defp refused_side("source"), do: {:ok, :source}
  defp refused_side(_side), do: :error

  @traffic_fields ~w(traffic_report_version peers covered dropped_from dropped_to)
  @traffic_peer_fields ~w(peer from rx tx last_handshake)
  # A batch lands in a fifteen-minute ring; no peer row is longer than that.
  @traffic_max_seconds 900
  # A node has a WireGuard peer per node it can reach; this is far past any
  # organization's today, and bounds the work one batch can ask for.
  @traffic_max_peers 1_024
  # The most bytes a peer row may say moved in one second, either way: 2^36
  # (64 GiB, about 550 Gbit/s), past any link a node has. It is what keeps the
  # sums under `overlay_traffic`'s bigint (9.2e18). `Traffic.Live` counts each
  # (reporter, peer, second) once (A2), so a minute row holds at most
  # 60 × 2^36 ≈ 4.1e12 bytes a direction and an hour row 3_600 × 2^36 ≈
  # 2.5e14 — about 37_000 times under bigint, room for the resends a
  # restarted `Traffic.Live` adds again. `seconds_seen` is bounded by the same
  # dedupe — 60 a minute row, 3_600 an hour row, under integer's 2.1e9 — and
  # a batch by the seconds and peers above.
  @traffic_max_bytes_per_second 68_719_476_736

  # A traffic batch, field by field, shaped for `Overlay.record_traffic/2`, and
  # the names of any fields it carried that this deploy does not know. A known
  # field outside its domain is `:error` → 422, for the reason
  # `egress_admit_request/1` gives; an unknown one is only named.
  defp traffic_batch(%{"traffic_report_version" => 1, "peers" => peers} = body)
       when is_list(peers) and length(peers) <= @traffic_max_peers do
    with {:ok, dropped_from} <- optional_second(Map.get(body, "dropped_from")),
         {:ok, dropped_to} <- optional_second(Map.get(body, "dropped_to")),
         {:ok, covered} <- covered_ranges(Map.get(body, "covered")),
         {:ok, parsed, unknown} <- traffic_peers(peers) do
      {:ok,
       %{peers: parsed, covered: covered, dropped_from: dropped_from, dropped_to: dropped_to},
       Enum.uniq(unknown_fields(body, @traffic_fields) ++ unknown)}
    else
      _malformed -> :error
    end
  end

  defp traffic_batch(_body), do: :error

  defp traffic_peers(peers) do
    peers
    |> Enum.reduce_while({:ok, [], []}, fn peer, {:ok, parsed, unknown} ->
      case traffic_peer(peer) do
        {:ok, row} ->
          {:cont, {:ok, [row | parsed], unknown_fields(peer, @traffic_peer_fields) ++ unknown}}

        :error ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, parsed, unknown} -> {:ok, Enum.reverse(parsed), unknown}
      :error -> :error
    end
  end

  defp traffic_peer(%{"peer" => peer, "from" => first, "rx" => rx, "tx" => tx} = row)
       when is_binary(peer) and is_integer(first) and first >= 0 and is_list(rx) and
              is_list(tx) do
    with true <- bounded_text?(peer),
         true <- length(rx) == length(tx),
         true <- length(rx) in 1..@traffic_max_seconds,
         true <- Enum.all?(rx ++ tx, &(is_integer(&1) and &1 in 0..@traffic_max_bytes_per_second)),
         {:ok, handshake} <- optional_second(Map.get(row, "last_handshake")) do
      {:ok, %{peer: peer, from: first, rx: rx, tx: tx, last_handshake: handshake}}
    else
      _malformed -> :error
    end
  end

  defp traffic_peer(_row), do: :error

  # The seconds the batch says its sampler was measuring: inclusive
  # `[first, last]` ranges, together no longer than a ring. Absent is none —
  # nothing is claimed, so its quiet seconds read as gaps.
  defp covered_ranges(nil), do: {:ok, []}

  defp covered_ranges(ranges) when is_list(ranges) do
    parsed =
      Enum.map(ranges, fn
        [first, last]
        when is_integer(first) and is_integer(last) and first >= 0 and last >= first ->
          {first, last}

        _malformed ->
          :error
      end)

    cond do
      :error in parsed ->
        :error

      Enum.sum_by(parsed, fn {first, last} -> last - first + 1 end) > @traffic_max_seconds ->
        :error

      true ->
        {:ok, parsed}
    end
  end

  defp covered_ranges(_ranges), do: :error

  defp optional_second(nil), do: {:ok, nil}
  defp optional_second(second) when is_integer(second) and second >= 0, do: {:ok, second}
  defp optional_second(_second), do: :error

  defp unknown_fields(map, known) when is_map(map),
    do: map |> Map.keys() |> Enum.reject(&(&1 in known))

  defp log_unknown_traffic_fields(_node, []), do: :ok

  # The names are the node's to choose, so the line is bounded and quoted: the
  # first twenty, each inspected and cut at 64 characters, and how many there
  # were.
  defp log_unknown_traffic_fields(node, unknown) do
    Logger.info(
      "traffic: node #{node.id} sent #{length(unknown)} field(s) this deploy does not know, " <>
        "first #{inspect(Enum.take(unknown, 20), printable_limit: 64)}; read the rest"
    )
  end

  # `destination` is `db`/`preview`'s alone and optional here; a string when the
  # node sent one, absent otherwise. The writer validates it against the kind.
  defp advertised_service(kind, port, service) do
    case Map.get(service, "destination") do
      destination when is_binary(destination) ->
        %{kind: kind, port: port, destination: destination}

      _absent ->
        %{kind: kind, port: port}
    end
  end

  # The organization an entry says it is for, as the member to add to it. An
  # id as it is written, 36 characters, in either case; the 16 bytes
  # `Ecto.UUID.cast/1` would also take are not text a heartbeat carries.
  defp advertised_in(%{"org_id" => nil}), do: {:ok, %{}}

  defp advertised_in(%{"org_id" => id}) when is_binary(id) and byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, %{org_id: id}}
      :error -> :error
    end
  end

  defp advertised_in(%{"org_id" => _not_an_id}), do: :error
  defp advertised_in(_entry), do: {:ok, %{}}

  # `since` is a cursor for deciding, never for diffing (master §2.2), so
  # anything unreadable is simply no cursor — and no cursor gets the whole
  # document, which is the answer a node with a broken one needs anyway.
  defp since(%{"since" => value}) when is_binary(value) do
    case Integer.parse(value) do
      {revision, ""} when revision >= 0 -> revision
      _malformed -> nil
    end
  end

  defp since(_params), do: nil

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
