defmodule SixnetWeb.Plugs.OverlayBodyReader do
  @moduledoc """
  The overlay router's body reader (`Plug.Parsers`' `:body_reader`).

  Every route keeps the parser's 64 KB except `POST /overlay/self/traffic`,
  which reads up to 512 KB and may be gzip-encoded (6net traffic design,
  "Server ingest"). The cap is on the DECOMPRESSED body and is held while
  inflating, a chunk at a time, so a small gzip that would inflate to
  gigabytes is refused at 512 KB rather than held whole. Over the cap is
  `{:more, …}`, which `Plug.Parsers` turns into its own 413.

  `content-encoding` is read case-insensitively: `gzip` and `x-gzip` are
  gzip, `identity` or none is the body as sent. Any other encoding, or a body
  that says gzip and does not start with gzip's magic bytes, is
  `{:error, …}`, which the JSON parser raises as `Plug.BadRequestError`: a
  400. A stream that starts as gzip and is corrupt past its magic — a bad
  header, deflate data or CRC — raises out of `:zlib` (`data_error`), and
  `SixnetWeb.OverlayRouter.handle_errors/2` answers that 400 too.

  Inflating is lenient past the first member: a truncated trailer, bytes
  after the stream and a second gzip member are ignored, and what was
  inflated must still parse as JSON.
  """

  @traffic ["overlay", "self", "traffic"]
  @traffic_limit 524_288

  @spec read_body(Plug.Conn.t(), keyword()) ::
          {:ok, binary(), Plug.Conn.t()} | {:more, binary(), Plug.Conn.t()} | {:error, term()}
  def read_body(%Plug.Conn{method: "POST", path_info: @traffic} = conn, opts) do
    case Plug.Conn.read_body(conn, Keyword.put(opts, :length, @traffic_limit)) do
      {:ok, body, conn} -> decode(conn, body)
      {:more, _partial, conn} -> {:more, "", conn}
      {:error, reason} -> {:error, reason}
    end
  end

  def read_body(conn, opts), do: Plug.Conn.read_body(conn, opts)

  defp decode(conn, body) do
    encodings =
      for encoding <- Plug.Conn.get_req_header(conn, "content-encoding"),
          do: encoding |> String.trim() |> String.downcase()

    case encodings do
      none when none in [[], ["identity"]] -> {:ok, body, conn}
      [gzip] when gzip in ["gzip", "x-gzip"] -> gunzip(conn, body)
      encodings -> {:error, {:unsupported_encoding, encodings}}
    end
  end

  # Only a body that starts as gzip reaches `:zlib`: anything else would raise
  # `data_error`, which `Plug.ErrorHandler` re-raises and the server logs as a
  # crash, for a body any attributed peer can send before its credential is
  # checked.
  defp gunzip(conn, <<0x1F, 0x8B, _rest::binary>> = body) do
    z = :zlib.open()
    # 31: a gzip header and trailer around the deflate stream.
    :ok = :zlib.inflateInit(z, 31)
    inflated = inflate(z, :zlib.safeInflate(z, body), [], 0)
    :ok = :zlib.close(z)

    case inflated do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata), conn}
      :too_large -> {:more, "", conn}
    end
  end

  defp gunzip(_conn, _body), do: {:error, :not_gzip}

  defp inflate(z, {state, output}, acc, size) do
    size = size + IO.iodata_length(output)

    cond do
      size > @traffic_limit -> :too_large
      state == :finished -> {:ok, [acc, output]}
      true -> inflate(z, :zlib.safeInflate(z, []), [acc, output], size)
    end
  end
end
