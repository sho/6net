defmodule SixnetAccounts.Control.Client do
  @moduledoc """
  The only place that calls the control API.

  It sends this service's tenant credential, and with every call that changes
  something an `Idempotency-Key`. Who acted goes in the `x-sixnet-actor-*`
  headers, and with `role`, where a call says it, whether they only read or may
  change things. It retries nothing and follows no redirect: what to do about an
  answer is the caller's decision (`SixnetAccounts.Control.Verdict`).

  Before each call `SixnetAccounts.Control.State` says whether one may be made
  at all, so nothing is sent while the service is paused or with a credential
  that names another tenant.

  One request is not a call of this service's, and none of that holds for it:
  a node's own withdrawal, passed on as it came (`withdraw_node/2`).
  """

  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.State

  require Logger

  @type call :: %{
          required(:method) => :get | :put | :post | :delete,
          required(:path) => String.t(),
          optional(:body) => map() | nil,
          optional(:key) => String.t(),
          optional(:headers) => [{String.t(), String.t()}],
          optional(:actor) => map() | nil,
          optional(:role) => :read | :manage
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

  # A report reads. It does not make the state row or record the tenant.
  defp admit(true) do
    with {:error, reason} <- State.compare_tenant(), do: {:error, {:paused, reason}}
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

  # A device waits five seconds for the answer to its withdrawal. Ours is
  # given up before that, so the device hears from us that there was none.
  @withdrawal_ms 4_000
  # Every answer the control plane gives to a withdrawal is a line of JSON.
  @withdrawal_answer_bytes 4_096

  @doc """
  Passes a node's own withdrawal on to the control plane, at the route a node
  would call itself, and returns the status and the body it answered with, as
  they came.

  This is not a call of ours. It is sent without this service's credential and
  outside `/api/v1`, and nothing here changes because of it: the node proves
  itself to the control plane with its own credential, which this service has
  no way to check. The credential is given to nothing but the request.

  It is held back by a pause, whatever the pause is for, as every call of
  this service's is (`{:error, :paused}`). A pause says that what answers at
  the control API's address is not known to be the control API as we left it:
  an answer was not recognised, our credential was refused, something we know
  of was not found. A host that is not the control plane can answer in any of
  those ways, and a node's credential is not sent to it. The device is told
  to try again later, and leaves once the service has been resumed.

  `{:error, :no_answer}` is anything else that is not an answer to the node:
  no reply within four seconds, a failed connection, a redirect, which is not
  followed, an answer that is not JSON or is compressed, or a body longer
  than any answer is. No more of a body is read than that length, and
  compression is not asked for, so an answer cannot be made to take more room
  here than it has on the wire.
  """
  @spec withdraw_node(String.t(), String.t()) ::
          {:ok, {status :: 200..599, body :: binary()}} | {:error, :no_answer | :paused}
  def withdraw_node(node_id, credential) when is_binary(node_id) and is_binary(credential) do
    if State.paused?(),
      do: {:error, :paused},
      else: send_withdrawal(node_id, credential)
  end

  defp send_withdrawal(node_id, credential) do
    config = config()

    options =
      [
        method: :post,
        url: String.trim_trailing(config[:base_url], "/") <> "/overlay/self/revoke",
        headers: [{"accept", "application/json"}, {"accept-encoding", "identity"}],
        json: %{node_id: node_id, credential: credential},
        retry: false,
        redirect: false,
        compressed: false,
        decode_body: false,
        # Read as it arrives, and no further than an answer goes. A body
        # taken this way is not decompressed.
        into: &withdrawal_answer/2,
        receive_timeout: @withdrawal_ms,
        connect_options: [timeout: @withdrawal_ms]
      ] ++ if(plug = config[:plug], do: [plug: plug], else: [])

    # Whatever goes wrong in the request is caught where it happens and
    # reduced to its name. A failure reported with what it was given would
    # put the node's credential in a log.
    task =
      Task.async(fn ->
        try do
          Req.request(options)
        rescue
          error -> {:raised, error.__struct__}
        catch
          kind, _reason -> {:raised, kind}
        end
      end)

    case Task.yield(task, @withdrawal_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, %Req.Response{status: status, body: body} = response}}
      when (status in 200..299 or status in 400..599) and is_binary(body) and
             byte_size(body) <= @withdrawal_answer_bytes ->
        if json?(response) and not encoded?(response),
          do: {:ok, {status, body}},
          else: {:error, :no_answer}

      {:ok, {:raised, what}} ->
        Logger.warning("a node's withdrawal could not be passed on: #{inspect(what)}")
        {:error, :no_answer}

      _no_answer ->
        {:error, :no_answer}
    end
  end

  # One piece of the answer's body. The first that takes it past the length of
  # an answer ends the reading, and leaves a body that is not one.
  defp withdrawal_answer({:data, data}, {request, response}) do
    so_far = if is_binary(response.body), do: response.body, else: ""

    if byte_size(so_far) + byte_size(data) > @withdrawal_answer_bytes,
      do: {:halt, {request, %{response | body: :too_long}}},
      else: {:cont, {request, %{response | body: so_far <> data}}}
  end

  defp json?(response) do
    case Req.Response.get_header(response, "content-type") do
      [type] ->
        [media | _parameters] = String.split(type, ";", parts: 2)
        media |> String.trim() |> String.downcase() == "application/json"

      _none_or_several ->
        false
    end
  end

  # Compression was not asked for. A body that came compressed all the same is
  # not unpacked here, and is not an answer a node could read.
  defp encoded?(response) do
    response
    |> Req.Response.get_header("content-encoding")
    |> Enum.any?(&(String.downcase(String.trim(&1)) != "identity"))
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
      actor_headers(call[:actor]) ++
      role_header(call[:role])
  end

  # Where it is not said the control API takes the actor for one who may change
  # things.
  defp role_header(nil), do: []
  defp role_header(role) when role in [:read, :manage], do: [{"x-sixnet-actor-role", "#{role}"}]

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
