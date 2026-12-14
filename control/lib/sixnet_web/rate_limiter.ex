defmodule SixnetWeb.RateLimiter do
  @moduledoc """
  A token bucket per caller key, for one public endpoint.

  One process per endpoint, named after the module that fronts it, and that
  name is also where its policy is read from — `capacity` tokens refilled over
  `refill_window_ms`. Two endpoints get two processes rather than two keys in
  one, because a bucket's capacity is a statement about one endpoint's traffic
  and a shared process would make a flood at either one starve the other.

  What a key means is the caller's business: a TCP peer where forwarding
  headers cannot be trusted, a resolved client address where they can. What
  this owns is only the arithmetic and the bound — state is process-owned and
  never grows past ten thousand buckets, the oldest going first, so a spray of
  unique keys cannot turn a rate limit into a memory leak.

  Callers front it with a module of their own (`SixnetWeb.OverlayHeadRateLimiter`,
  `SixnetWeb.EmailWebhookRateLimiter`) so that the config key, the process
  name and the thing a plug calls are all one name.
  """

  use GenServer

  @max_buckets 10_000
  @default_capacity 300
  @default_refill_window_ms 60_000

  @doc """
  Starts the bucket process for one endpoint. `:name` is the process name, the
  config key, and the id of the child spec.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)

    GenServer.start_link(__MODULE__, name, name: name)
  end

  # The id is the name, so two endpoints can be two children of one supervisor.
  @doc false
  def child_spec(opts) do
    %{id: Keyword.fetch!(opts, :name), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc "Spends one token for `key`, or refuses."
  @spec allow?(GenServer.name(), term()) :: :allow | :deny
  def allow?(name, key), do: GenServer.call(name, {:allow?, key})

  @doc "Forgets every bucket. For tests and for an operator who has fixed the cause."
  @spec reset(GenServer.name()) :: :ok
  def reset(name), do: GenServer.call(name, :reset)

  @impl GenServer
  def init(name), do: {:ok, %{name: name, buckets: %{}}}

  @impl GenServer
  def handle_call(:reset, _from, state), do: {:reply, :ok, %{state | buckets: %{}}}

  def handle_call({:allow?, key}, _from, state) do
    config = Application.get_env(:sixnet, state.name, [])
    now = now(config)
    capacity = Keyword.get(config, :capacity, @default_capacity)
    refill_window_ms = Keyword.get(config, :refill_window_ms, @default_refill_window_ms)
    {tokens, updated_at} = Map.get(state.buckets, key, {capacity * 1.0, now})
    elapsed = max(now - updated_at, 0)
    refilled = min(capacity * 1.0, tokens + elapsed * capacity / refill_window_ms)

    if refilled >= 1.0 do
      buckets = state.buckets |> Map.put(key, {refilled - 1.0, now}) |> bound_buckets()
      {:reply, :allow, %{state | buckets: buckets}}
    else
      {:reply, :deny, %{state | buckets: Map.put(state.buckets, key, {refilled, now})}}
    end
  end

  # Milliseconds on the monotonic clock, unless the endpoint's config names a
  # `:clock`: a zero-arity function returning milliseconds. A test names one to
  # hold time still, so that a burst is judged against the capacity alone
  # however slowly the machine sends it (T-589).
  defp now(config) do
    case Keyword.get(config, :clock) do
      nil -> System.monotonic_time(:millisecond)
      clock when is_function(clock, 0) -> clock.()
    end
  end

  defp bound_buckets(buckets) when map_size(buckets) <= @max_buckets, do: buckets

  defp bound_buckets(buckets) do
    {oldest_key, _bucket} =
      Enum.min_by(buckets, fn {_key, {_tokens, updated_at}} -> updated_at end)

    Map.delete(buckets, oldest_key)
  end
end
