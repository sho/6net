defmodule SixnetWeb.Api.Reply do
  @moduledoc """
  How a control API controller answers.

  An action returns `{status, body}` and does not touch the connection, so one
  place, here, decides when it is sent. That is what lets a changing call carry
  an `Idempotency-Key`: its answer is stored with the change it made
  (`Sixnet.Idempotency`) and only then sent. A repeat is answered from the
  store, marked `idempotency-replayed: true`.

      use SixnetWeb.Api.Reply

  `claimed:` names the actions that cannot share a transaction with their key:
  an enrolment calls the head part way through, and a revocation starts again
  when the networks it must lock have changed.

  `recorded:` names those of them that make their change in one last transaction
  and call `record/2` there, with the answer they will give: a policy's save,
  whose tests may take seconds that no transaction should be open for.

  `unkeyed:` names the actions that change nothing though they are not a `GET`.
  Their key is ignored and nothing is stored for it, not even a hash of what
  was sent.

  ## An actor that only reads

  Only an actor whose role is `:manage` (`SixnetWeb.Plugs.TenantAuth`) changes
  anything. For any other, every action that is not a `GET` is 403
  `read_only`, before the action or its key is looked at, so an action added
  later is refused without saying so. The `unkeyed:` ones change nothing and
  are answered. A connection with no actor at all raises, and no action is run.

  `manage:` names the `GET`s that are more than a reading, and are refused a
  reader too.

  ## Text the database does not hold

  Postgres holds no text with a NUL byte in it. A call that has a text turned
  down by the database is refused, 422 `invalid`, whichever text it was. The
  transaction that met it is rolled back. A call that works in several keeps
  what an earlier one committed, as with any other refusal of it, and can be
  sent again. Text that never gets there is answered as it is for its own sake.
  What names the actor is not left to the database: `SixnetWeb.Plugs.TenantAuth`
  refuses it before any action is run or its key looked at.
  """

  import Plug.Conn

  alias Sixnet.Idempotency

  # What Postgres says of text it does not hold: as text, and within JSON.
  @not_held [:character_not_in_repertoire, :untranslatable_character]

  # Where a recorded call's connection keeps its `t:Sixnet.Idempotency.recorder/0`.
  @record :sixnet_record_answer

  @type t :: {status :: pos_integer(), body :: map()}

  # What a call was refused for, as `Sixnet.Api` says it, and what is answered.
  @refusals %{
    not_found: {404, "not_found"},
    unknown_service: {404, "not_found"},
    unknown_node: {404, "not_found"},
    invalid: {422, "invalid"},
    invalid_host: {422, "invalid_host"},
    invalid_choice: {422, "invalid"},
    invalid_window: {422, "invalid_window"},
    invalid_top: {422, "invalid_top"},
    machine_required: {422, "machine_required"},
    expiry_required: {422, "expiry_required"},
    basis_ref_required: {422, "basis_ref_required"},
    person_required: {422, "person_required"},
    kind_not_allowed: {422, "kind_not_allowed"},
    # A tenant's own kinds of service (`Sixnet.Overlay.ServiceKinds`).
    kind_name_invalid: {422, "kind_name_invalid"},
    kind_name_reserved: {422, "kind_name_reserved"},
    carry_needs_gateway: {422, "carry_needs_gateway"},
    kind_port: {422, "kind_port"},
    kind_defined: {409, "kind_defined"},
    kind_retired: {409, "kind_retired"},
    kind_limit: {409, "kind_limit"},
    claim_expiry_not_allowed: {422, "claim_expiry_not_allowed"},
    not_a_persons_device: {409, "not_a_persons_device"},
    # A person's device's place in one network.
    claim_changed: {409, "claim_changed"},
    not_a_member: {409, "not_a_member"},
    absent: {409, "absent"},
    link_place: {409, "link_place"},
    node_not_claimed: {404, "not_found"},
    kind_not_allowed_for_owner: {422, "kind_not_allowed"},
    gateway_not_platform_owned: {422, "kind_not_allowed"},
    runner_not_registered: {422, "kind_not_allowed"},
    server_only: {422, "kind_not_allowed"},
    slug_fixed: {409, "slug_fixed"},
    purpose_fixed: {409, "purpose_fixed"},
    starting: {409, "starting"},
    gateway_only: {409, "gateway_only"},
    network_limit: {409, "network_limit"},
    organization_closed: {409, "network_closed"},
    computer_machine: {409, "computer_machine"},
    no_gateway: {409, "no_gateway"},
    node_not_active: {409, "node_not_active"},
    service_removed: {409, "service_removed"},
    service_not_selectable: {409, "service_not_selectable"},
    not_leasable: {409, "not_leasable"},
    platform_path: {409, "platform_path"},
    machine_gone: {409, "machine_gone"},
    kind_mismatch: {409, "kind_mismatch"},
    not_allowable: {409, "not_allowable"},
    not_for_gateway: {409, "not_allowable"},
    not_same_owner: {409, "not_same_owner"},
    etag_mismatch: {409, "etag_mismatch"},
    # Another call has taken this one's key over (`Sixnet.Idempotency`).
    claim_lost: {409, "idempotency_key_in_use"},
    no_prefix: {409, "no_prefix"},
    invalid_tag: {422, "invalid_tag"},
    tag_not_allowed: {403, "tag_not_allowed"},
    # An actor that only reads, asking for more.
    read_only: {403, "read_only"},
    self_link: {422, "self_link"},
    already_linked: {409, "already_linked"},
    unknown_cursor: {410, "unknown_cursor"},
    invalid_credential: {401, "invalid_credential"},
    machine_access_changed: {503, "retry"},
    head_unavailable: {503, "head_unavailable"},
    gateway_not_configured: {503, "gateway_not_configured"},
    prefix_space_exhausted: {503, "prefix_space_exhausted"}
  }

  defmacro __using__(opts) do
    quote do
      use SixnetWeb, :controller

      import SixnetWeb.Api.Reply, only: [answer: 2, created: 2, refuse: 1]

      def action(conn, _opts) do
        SixnetWeb.Api.Reply.run(conn, unquote(opts), fn conn ->
          apply(__MODULE__, action_name(conn), [conn, conn.params])
        end)
      end
    end
  end

  @doc "200 with the view of what was found or changed, or its refusal."
  @spec answer({:ok, record} | {:error, term()}, (record -> map())) :: t() when record: term()
  def answer({:ok, record}, view), do: {200, view.(record)}
  def answer({:error, reason}, _view), do: refuse(reason)

  @doc "`answer/2` with 201."
  @spec created({:ok, record} | {:error, term()}, (record -> map())) :: t() when record: term()
  def created({:ok, record}, view), do: {201, view.(record)}
  def created({:error, reason}, _view), do: refuse(reason)

  @spec refuse(term()) :: t()
  def refuse(reason) when is_map_key(@refusals, reason) do
    {status, error} = Map.fetch!(@refusals, reason)
    {status, %{error: error}}
  end

  def refuse({:machine_has_live_node, %{node_ids: node_ids}}),
    do: {409, %{error: "machine_has_live_node", node_ids: node_ids}}

  def refuse({:invalid_policy, diagnostics}),
    do: {422, %{error: "invalid_policy", diagnostics: diagnostics}}

  def refuse({:port_taken, held}),
    do:
      {409, held |> Map.take([:kind, :destination, :withdrawn]) |> Map.put(:error, "port_taken")}

  def refuse(%Ecto.Changeset{} = changeset) do
    fields = Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)
    {if(taken?(changeset), do: 409, else: 422), %{error: "invalid", fields: fields}}
  end

  def refuse(_other), do: {503, %{error: "unavailable"}}

  defp taken?(changeset) do
    Enum.any?(changeset.errors, fn {_field, {_message, opts}} -> opts[:constraint] == :unique end)
  end

  @doc """
  Keeps the answer an action is about to give with the change it is making. For
  an action named in `recorded:`, in the transaction of its change and as the
  last thing in it. Anything but `:ok` must roll that transaction back, and is
  what the action then refuses with. It is `:ok` where the call has no key.
  """
  @spec record(Plug.Conn.t(), t()) :: :ok | {:error, :claim_lost}
  def record(%Plug.Conn{private: %{@record => record}}, answer), do: record.(encode(answer))
  def record(%Plug.Conn{}, _answer), do: :ok

  @doc false
  @spec run(Plug.Conn.t(), keyword([atom()]), (Plug.Conn.t() -> t())) :: Plug.Conn.t()
  def run(conn, opts, fun) do
    if conn.assigns.actor.role == :manage or reading?(conn, opts),
      do: carry_out(conn, opts, &held(fun, &1)),
      else: reply(conn, encode(refuse(:read_only)))
  end

  # The service writes no such text of its own, so it is the caller's.
  defp held(fun, conn) do
    fun.(conn)
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] in @not_held,
        do: refuse(:invalid),
        else: reraise(error, __STACKTRACE__)
  end

  defp reading?(conn, opts) do
    action = Phoenix.Controller.action_name(conn)

    if conn.method == "GET",
      do: action not in Keyword.get(opts, :manage, []),
      else: action in Keyword.get(opts, :unkeyed, [])
  end

  defp carry_out(%Plug.Conn{method: "GET"} = conn, _opts, fun),
    do: reply(conn, encode(fun.(conn)))

  defp carry_out(conn, opts, fun) do
    action = Phoenix.Controller.action_name(conn)

    case {action in Keyword.get(opts, :unkeyed, []), get_req_header(conn, "idempotency-key")} do
      {true, _any} -> reply(conn, encode(fun.(conn)))
      {false, []} -> reply(conn, encode(fun.(conn)))
      {false, [key]} -> keyed(conn, key, mode(action, opts), fun)
      {false, _several} -> reply(conn, encode({422, %{error: "invalid_idempotency_key"}}))
    end
  end

  defp mode(action, opts),
    do: Enum.find([:claimed, :recorded], :atomic, &(action in Keyword.get(opts, &1, [])))

  defp keyed(conn, key, mode, fun) do
    if key =~ ~r/\A[\x21-\x7e]{1,255}\z/ do
      took_effect = fn conn ->
        {status, _body} = reply = encode(fun.(conn))
        {if(status in 200..299, do: :ok, else: :error), reply}
      end

      call =
        case mode do
          :recorded -> fn record -> took_effect.(put_private(conn, @record, record)) end
          _atomic_or_claimed -> fn -> took_effect.(conn) end
        end

      case Idempotency.run(conn.assigns.tenant, key, fingerprint(conn), mode, call) do
        {:ok, reply} ->
          reply(conn, reply)

        {:replayed, reply} ->
          conn |> put_resp_header("idempotency-replayed", "true") |> reply(reply)

        {:error, :key_reused} ->
          reply(conn, encode({422, %{error: "idempotency_key_reused"}}))

        {:error, :in_progress} ->
          reply(conn, encode({409, %{error: "idempotency_key_in_use"}}))
      end
    else
      reply(conn, encode({422, %{error: "invalid_idempotency_key"}}))
    end
  end

  # What makes two calls the same call: what was asked, and for whom.
  defp fingerprint(conn) do
    %{actor: actor} = conn.assigns

    asked = [
      conn.method,
      conn.request_path,
      conn.query_string,
      actor.kind,
      actor.id,
      sorted(conn.body_params)
    ]

    :crypto.hash(:sha256, Jason.encode!(asked))
  end

  # A JSON object's keys come in any order.
  defp sorted(%{} = object),
    do: [
      "object" | object |> Enum.sort() |> Enum.map(fn {key, value} -> [key, sorted(value)] end)
    ]

  defp sorted(list) when is_list(list), do: ["list" | Enum.map(list, &sorted/1)]
  defp sorted(value), do: value

  defp encode({status, body}), do: {status, Jason.encode!(body)}

  # Some answers hold a credential, and none is worth a cache keeping.
  defp reply(conn, {status, body}) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
  end
end
