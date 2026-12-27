defmodule SixnetWeb.Overlay.DerpController do
  @moduledoc """
  The DERP relay's admission plane (T-642 closure 1), behind
  `SixnetWeb.Plugs.OverlayDerpAuth` and
  `SixnetWeb.Plugs.OverlayDerpRateLimit`. DERPEX's HTTP adapter
  (`Derpex.Admission.Sixnet.HTTP`) is the one caller. Three routes and no
  logic: who is admitted is `Sixnet.Overlay.DerpAdmission`'s, the feed is
  `Sixnet.Overlay.DerpRevocations`'s, and the bytes are
  `Sixnet.Overlay.DerpContract`'s.

  ## The wire

  Every call carries `x-derp-instance: <the relay's instance id>` and
  `authorization: Bearer <that instance's secret>` (`OVERLAY_DERP_SECRET`).
  The plugs answer before any route:

  - 404 `not_found`: the plane is off (no secret configured), for every call.
  - 401 `unauthorized`: no bearer, a wrong one, or another instance's.
  - 403 `wrong_region`: the call names a region, as `region_id` in the body or
    the query, that is not the one this instance's credential is bound to
    (`Sixnet.Overlay.DerpRegions`). Any route. A call that names none is
    answered for the credential's region. It may name it once in the query and
    once in the body, as a number or its decimal text. Naming it twice in
    either, as a list or an object, or as two different values, is refused
    too, whichever value a parser would have kept.
  - 429 `rate_limited`: refusals have emptied the refusals bucket for this TCP
    peer (`retry-after: 60`), or this instance has spent its own bucket
    (`retry-after: 1`).

  - 415 `unsupported_body`: a body this cannot read all of, so cannot check
    for a region. A body is taken only as JSON or an urlencoded form, on
    `authorize`. Any other content type with a body, any multipart call, and
    a body on either `GET`, is refused before anything is answered.

  On the relay's side, any answer but 200 or 204 means "could not answer",
  never a denial (ADR 0002). After one on the revocation feed, the relay drops
  its cursor and reconciles from the start.

  A signed record is the body of a 200, `application/octet-stream`. DERPEX
  tells a lease (`DXAL`) from a revocation (`DXRV`) by its magic, and trusts
  only its signature. A refusal is JSON, `{"error": word}`.

  A cursor is a `derp_revocations.seq`, in decimal, in the `x-derp-cursor`
  header both ways. An empty or absent cursor is the start of the feed. A
  fresh relay reconciles before it streams, but it carries no cursor out of
  the reconcile when the reconcile found nothing. So `""` has to replay the
  window rather than skip to the tail, or a revocation committed between the
  two would be lost. A replayed revocation changes nothing in DERPEX.

  - `POST /overlay/derp/authorize`, JSON `{"node_key": <64 hex>}`.
    - 200: a `DXAL`, or a `DXRV` when the key's interval is closed.
    - 404 `unknown_node`: no such key, or its node is not active. DERPEX reads
      this as "could not answer", never as a denial, so a made-up key cannot
      fill the relay's revocation table.
    - 422 `invalid_request`: a body with no 32-byte key.
    The adapter also sends `renewal`, which is not read: the answer is the
    same for a renewal. The lease carries the region the calling instance's
    credential is bound to, whether or not the map nodes are given names it,
    and DERPEX refuses a lease that is not for its own region (`wrong_region`).
  - `GET /overlay/derp/revocations?cursor=&wait_ms=`
    - 200: the next live `DXRV` after the cursor, with its `seq` as the next
      cursor.
    - 204: `wait_ms` passed. The cursor has stepped over every row outside
      the window (R2).
    - 409 `cursor_not_held`: a cursor above the table's highest `seq`, after
      a rebuild or a restore. DERPEX reconnects and reconciles.
    - 422 `invalid_request`.
    `wait_ms` is at most 25,000 and defaults to it, under every proxy
    timeout between the relay and the app. A longer one is held to it.
  - `GET /overlay/derp/reconcile?cursor=`
    - 200: up to 500 live `DXRV`s, each behind its byte length as an unsigned
      16-bit big-endian integer, with the cursor after the last. A page with
      none has no cursor and ends the pass. That is DERPEX's rule: the last
      page of records still carries its end position.
    - 409 `cursor_not_held`.
    - 422 `invalid_request`.

  Phoenix reads no source address here, and logs none.
  """

  use SixnetWeb, :controller

  require Logger

  alias Sixnet.Overlay
  alias SixnetWeb.OverlayDerpRefusalRateLimiter
  alias SixnetWeb.RateLimiter

  plug :readable_body
  plug :own_region

  @max_wait_ms 25_000
  @cursor_header "x-derp-cursor"

  @doc "Answers one node key with a signed lease or revocation."
  def authorize(conn, %{"node_key" => hex}) when is_binary(hex) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, <<_::256>> = node_key} ->
        admitted(conn, Overlay.derp_authorize(node_key, conn.assigns.derp_region))

      _other ->
        refuse(conn, 422, "invalid_request")
    end
  end

  def authorize(conn, _params), do: refuse(conn, 422, "invalid_request")

  @doc "Waits for the next live revocation after the cursor."
  def revocations(conn, params) do
    with {:ok, cursor} <- cursor(params),
         {:ok, wait_ms} <- wait_ms(params) do
      streamed(conn, Overlay.derp_next_revocation(cursor, wait_ms))
    else
      :error -> refuse(conn, 422, "invalid_request")
    end
  end

  @doc "One page of the reconcile pass."
  def reconcile(conn, params) do
    case cursor(params) do
      {:ok, cursor} -> paged(conn, Overlay.derp_reconcile(cursor))
      :error -> refuse(conn, 422, "invalid_request")
    end
  end

  defp admitted(conn, {:ok, signed}), do: send_octets(conn, signed)
  defp admitted(conn, {:error, :unknown_node}), do: refuse(conn, 404, "unknown_node")

  defp streamed(conn, {:ok, signed, seq}), do: conn |> put_cursor(seq) |> send_octets(signed)

  defp streamed(conn, {:timeout, cursor}), do: conn |> put_cursor(cursor) |> send_resp(204, "")

  defp streamed(conn, {:error, :cursor_not_held}), do: refuse(conn, 409, "cursor_not_held")

  defp paged(conn, {:ok, [], nil}), do: send_octets(conn, "")

  defp paged(conn, {:ok, records, after_last}) do
    body = Enum.map(records, &[<<byte_size(&1)::16>>, &1])

    conn
    |> put_cursor(after_last)
    |> send_octets(body)
  end

  defp paged(conn, {:error, :cursor_not_held}), do: refuse(conn, 409, "cursor_not_held")

  defp send_octets(conn, body) do
    conn
    |> put_resp_content_type("application/octet-stream", nil)
    |> send_resp(200, body)
  end

  defp put_cursor(conn, seq), do: put_resp_header(conn, @cursor_header, Integer.to_string(seq))

  # An empty or absent cursor is the start of the feed (moduledoc). Anything
  # else is a non-negative decimal integer, or a bug in the relay.
  defp cursor(params) do
    case Map.get(params, "cursor", "") do
      "" -> {:ok, 0}
      text when is_binary(text) -> non_negative(text)
      _other -> :error
    end
  end

  defp wait_ms(params) do
    case Map.get(params, "wait_ms") do
      nil ->
        {:ok, @max_wait_ms}

      text when is_binary(text) ->
        with {:ok, wait_ms} <- non_negative(text), do: {:ok, min(wait_ms, @max_wait_ms)}

      _other ->
        :error
    end
  end

  # `seq` is an int8, so a cursor past its ceiling is refused here rather
  # than handed to Postgres.
  defp non_negative(text) do
    case Integer.parse(text) do
      {value, ""} when value >= 0 and value <= 9_223_372_036_854_775_807 -> {:ok, value}
      _other -> :error
    end
  end

  # A body is taken only where `own_region` can read all of it: JSON or a form
  # on a POST, which `SixnetWeb.RelayBody` kept the bytes of. Anything else is
  # a body no parser read, or one the multipart parser read without it, and
  # what such a body names cannot be checked. A correct relay sends neither.
  defp readable_body(conn, _opts) do
    cond do
      multipart?(conn) -> unsupported_body(conn)
      is_list(conn.private[:relay_body]) -> conn
      true -> no_body(conn)
    end
  end

  defp multipart?(conn) do
    conn
    |> get_req_header("content-type")
    |> Enum.any?(
      &(&1
        |> String.trim_leading()
        |> String.downcase()
        |> String.starts_with?("multipart/"))
    )
  end

  # No parser read this call's body, so it is still to be read: it must be empty.
  defp no_body(conn) do
    case read_body(conn, length: 1, read_length: 1) do
      {:ok, "", conn} -> conn
      _some -> unsupported_body(conn)
    end
  end

  defp unsupported_body(conn), do: conn |> refuse(415, "unsupported_body") |> halt()

  # The region is the credential's (`OverlayDerpAuth`). A call may name it too,
  # once in the query and once in the body, and every time it does it must
  # name that region. What is checked is what was sent, not the one value the
  # parsers keep of several: a call that says two things is refused, whichever
  # of them the parser kept.
  defp own_region(%{assigns: %{derp_region: region_id}} = conn, _opts) do
    text = Integer.to_string(region_id)

    with {:ok, in_query} <- sent_once(region_values(conn.query_string)),
         {:ok, in_body} <- sent_once(body_region_values(conn)),
         true <- Enum.all?(in_query ++ in_body, &(&1 === region_id or &1 === text)) do
      conn
    else
      _refused -> wrong_region(conn)
    end
  end

  defp sent_once([]), do: {:ok, []}
  defp sent_once([{:scalar, value}]), do: {:ok, [value]}
  defp sent_once(_repeated_or_nested), do: :error

  # Every `region_id` in an urlencoded string. `region_id[]` and
  # `region_id[x]` are the same parameter as a list or a map.
  defp region_values(encoded) do
    for {key, value} <- URI.query_decoder(encoded),
        key == "region_id" or String.starts_with?(key, "region_id["),
        do: if(key == "region_id", do: {:scalar, value}, else: :nested)
  rescue
    # Not urlencoded at all, so it names nothing this can read.
    ArgumentError -> []
  end

  defp body_region_values(conn) do
    raw = IO.iodata_to_binary(conn.private[:relay_body] || [])

    case Jason.decode(raw, objects: :ordered_objects) do
      {:ok, %Jason.OrderedObject{values: pairs}} ->
        for {"region_id", value} <- pairs, do: scalar(value)

      {:ok, _not_an_object} ->
        unread(conn)

      {:error, _not_json} ->
        case region_values(raw) do
          [] -> unread(conn)
          values -> values
        end
    end
  end

  defp scalar(value) when is_integer(value) or is_binary(value), do: {:scalar, value}
  defp scalar(_other), do: :nested

  # A body this could not read the region out of, in which a parser found one.
  defp unread(%{body_params: %{"region_id" => _parsed}}), do: [:nested]
  defp unread(_conn), do: []

  # Logged while a bucket of the relay's own holds, so a relay bound to the
  # wrong region cannot fill the log. It is in the refusals limiter and is not
  # the bucket an unauthorized call spends: a stranger's refusals and a
  # relay's do not use each other up.
  defp wrong_region(conn) do
    instance = conn.assigns.derp_instance

    if RateLimiter.allow?(OverlayDerpRefusalRateLimiter, {:wrong_region, instance}) == :allow do
      Logger.warning(
        "overlay derp plane refused a call - relay instance #{instance} " <>
          "serves region #{conn.assigns.derp_region} and named another, or named one twice, " <>
          "path: #{conn.request_path}"
      )
    end

    conn |> refuse(403, "wrong_region") |> halt()
  end

  defp refuse(conn, status, word) do
    conn
    |> put_status(status)
    |> json(%{error: word})
  end
end
