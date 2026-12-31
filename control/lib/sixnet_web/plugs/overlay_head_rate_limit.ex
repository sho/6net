defmodule SixnetWeb.Plugs.OverlayHeadRateLimit do
  @moduledoc """
  Spends one token of the head's own bucket
  (`SixnetWeb.OverlayHeadRateLimiter`), after
  `SixnetWeb.Plugs.OverlayHeadAuth` has shown that the caller is the head. A
  call that plug refuses is counted in a bucket of its own
  (`SixnetWeb.OverlayHeadRefusalRateLimiter`) and never reaches this one.

  ## A refusal is logged

  The bucket holds more than a head asks by its own settings, so a refusal
  here means a head at fault, or settings that have to be put right. It is
  logged as a warning, once a minute at most, with how many calls were refused
  since it was last said.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias SixnetWeb.OverlayHeadRateLimiter

  @say_every_ms 60_000

  # The two counters: when the refusal was last said, in monotonic
  # milliseconds, and how many calls have been refused since.
  @said_at 1
  @refused 2

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case OverlayHeadRateLimiter.allow?() do
      :allow ->
        conn

      :deny ->
        say_refused(conn)

        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("retry-after", "1")
        |> send_resp(429, Jason.encode!(%{error: "rate_limited"}))
        |> halt()
    end
  end

  @doc "Forgets when a refusal was last said. For tests."
  @spec forget() :: :ok
  def forget do
    :persistent_term.erase(__MODULE__)
    :ok
  end

  @doc "Sets when a refusal was last said, in monotonic milliseconds. For tests."
  @spec said(integer()) :: :ok
  def said(at), do: :atomics.put(counters(), @said_at, at)

  defp say_refused(conn) do
    counters = counters()
    refused = :atomics.add_get(counters, @refused, 1)
    now = System.monotonic_time(:millisecond)
    said_at = :atomics.get(counters, @said_at)

    # Whoever moves `said_at` says it; a call refused in the same instant on
    # another process finds it moved and only counts.
    if now - said_at >= @say_every_ms and
         :atomics.compare_exchange(counters, @said_at, said_at, now) == :ok do
      :atomics.sub(counters, @refused, refused)

      Logger.warning(
        "overlay head channel refused the head - it asked more often than it is allowed; " <>
          "refused: #{refused} since this was last said, path: #{conn.request_path}"
      )
    end
  end

  # Made by the first refusal. Two first refusals in the same instant, on two
  # processes, can each make a pair, and the line is then written twice. Every
  # refusal after finds the pair that was stored last.
  defp counters do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        counters = :atomics.new(2, signed: true)
        :atomics.put(counters, @said_at, System.monotonic_time(:millisecond) - @say_every_ms)
        :persistent_term.put(__MODULE__, counters)
        counters

      counters ->
        counters
    end
  end
end
