defmodule SixnetAccounts.Control.Client do
  @moduledoc """
  The only place that calls the control API.

  It sends this service's tenant credential, and with every call that changes
  something an `Idempotency-Key`. Who acted goes in the `x-sixnet-actor-*`
  headers. It retries nothing and follows no redirect: what to do about an
  answer is the caller's decision (`SixnetAccounts.Control.Verdict`).

  Before each call `SixnetAccounts.Control.State` says whether one may be made
  at all, so nothing is sent while the service is paused or with a credential
  that names another tenant.
  """

  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.State

  @type call :: %{
          required(:method) => :get | :put | :post | :delete,
          required(:path) => String.t(),
          optional(:body) => map() | nil,
          optional(:key) => String.t(),
          optional(:headers) => [{String.t(), String.t()}],
          optional(:actor) => map() | nil
        }

  @doc """
  Makes one call, under `/api/v1`.

  `{:error, :no_answer}` means that it may or may not have taken effect: it
  took longer than 15 seconds, or the connection failed. `while_paused: true`
  is for an operator's report, which only reads. `timeout_ms` gives a read
  that waits for news, such as the events feed's, longer.
  """
  @spec call(call(), keyword()) :: {:ok, Answer.t()} | {:error, :no_answer} | State.refusal()
  def call(call, opts \\ [])

  def call(%{method: :get} = call, opts) do
    with :ok <- admit(opts[:while_paused] == true), do: send_call(call, opts[:timeout_ms])
  end

  def call(%{method: :post} = call, opts) do
    cond do
      is_binary(call[:key]) ->
        with :ok <- State.admit(), do: send_call(call, opts[:timeout_ms])

      opts[:unkeyed] == true ->
        with :ok <- State.admit(), do: send_call(call, opts[:timeout_ms])

      true ->
        raise ArgumentError, "POST call requires :key or unkeyed: true"
    end
  end

  def call(%{method: _changing, key: key} = call, opts) when is_binary(key) do
    with :ok <- State.admit(), do: send_call(call, opts[:timeout_ms])
  end

  defp admit(false), do: State.admit()

  defp admit(true) do
    with {:error, reason} <- State.check_tenant(), do: {:error, {:paused, reason}}
  end

  @doc """
  The tenant our credential names. A credential is
  `sixnet_<tenant id>_<secret>`, and nothing else reads its form.
  """
  @spec tenant_id() :: {:ok, Ecto.UUID.t()} | :error
  def tenant_id do
    with "sixnet_" <> rest <- config()[:credential],
         [id, secret] when secret != "" <- String.split(rest, "_", parts: 2) do
      Ecto.UUID.cast(id)
    else
      _malformed -> :error
    end
  end

  # The limit is on the whole call, and the HTTP client's own limits are each
  # on a part of it. So the call is made in a process that is ended when its
  # time is up.
  defp send_call(call, timeout_ms) do
    config = Keyword.update!(config(), :timeout_ms, &(timeout_ms || &1))

    task =
      Task.async(fn ->
        # A mistake in the call is raised in the caller, and does not end it.
        try do
          {:answered, request(call, config)}
        rescue
          error -> {:raised, error, __STACKTRACE__}
        end
      end)

    case Task.yield(task, config[:timeout_ms]) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:answered, result}} -> result
      {:ok, {:raised, error, stacktrace}} -> reraise error, stacktrace
      _out_of_time -> {:error, :no_answer}
    end
  end

  defp request(call, config) do
    options = [
      method: call.method,
      url: String.trim_trailing(config[:base_url], "/") <> "/api/v1" <> call.path,
      headers: headers(call, config),
      retry: false,
      redirect: false,
      decode_body: false,
      receive_timeout: config[:timeout_ms],
      connect_options: [timeout: config[:timeout_ms]]
    ]

    options = if body = call[:body], do: [json: body] ++ options, else: options
    options = if plug = config[:plug], do: [plug: plug] ++ options, else: options

    case Req.request(options) do
      {:ok, response} -> {:ok, Answer.read(response.status, response.body)}
      {:error, _reason} -> {:error, :no_answer}
    end
  end

  defp headers(call, config) do
    [{"authorization", "Bearer " <> config[:credential]}, {"accept", "application/json"}] ++
      if(key = call[:key], do: [{"idempotency-key", key}], else: []) ++
      (call[:headers] || []) ++
      actor_headers(call[:actor])
  end

  defp actor_headers(nil), do: []

  defp actor_headers(%{"kind" => kind, "id" => id} = actor) do
    [{"x-sixnet-actor-kind", kind}, {"x-sixnet-actor-id", id}] ++
      case actor["display"] do
        nil -> []
        display -> [{"x-sixnet-actor-display", display}]
      end
  end

  defp config, do: Application.fetch_env!(:sixnet_accounts, __MODULE__)
end
