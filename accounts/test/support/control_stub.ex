defmodule SixnetAccounts.ControlStub do
  @moduledoc """
  Stands in for the control API.

  It tells the test of every call as `{:control, call}`, and answers with what
  `answer_with/1` was given: a function of the call that returns
  `{status, body}`, `{:text, status, body}` for something that is not the
  control API, `:no_answer` for a lost reply, or `:ok` for the usual success.
  """

  import ExUnit.Assertions
  import Plug.Conn

  alias SixnetAccounts.Control.Client

  @tenant_id "0193a000-0000-7000-8000-000000000001"

  @doc "The tenant that the credential in config/test.exs names."
  def tenant_id, do: @tenant_id

  def answer_with(fun) when is_function(fun, 1) do
    test = self()

    Req.Test.stub(Client, fn conn ->
      call = read(conn)
      send(test, {:control, call})

      case fun.(call) do
        :ok -> json(conn, success(call))
        :no_answer -> Req.Test.transport_error(conn, :timeout)
        {:text, status, body} -> send_resp(conn, status, body)
        {status, body} -> json(conn, {status, body})
      end
    end)
  end

  @doc "Answers the calls in turn, and fails the test on one too many."
  def answer_in_turn(answers) do
    {:ok, left} = Agent.start_link(fn -> answers end)

    answer_with(fn call ->
      case Agent.get_and_update(left, &{List.first(&1), Enum.drop(&1, 1)}) do
        nil -> flunk("an unexpected call: #{inspect(call)}")
        answer -> answer
      end
    end)
  end

  @doc "Fails the test if anything is sent."
  def expect_silence, do: answer_in_turn([])

  @doc "Every call so far, oldest first, as `{method, path}`."
  def calls, do: Enum.map(full_calls(), &{&1.method, &1.path})

  def full_calls do
    receive do
      {:control, call} -> [call | full_calls()]
    after
      0 -> []
    end
  end

  @doc "Puts other settings in force for this test."
  def configure(changes) do
    was = Application.fetch_env!(:sixnet_accounts, Client)
    Application.put_env(:sixnet_accounts, Client, Keyword.merge(was, changes))
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:sixnet_accounts, Client, was) end)
  end

  defp read(conn) do
    {:ok, body, conn} = read_body(conn)

    %{
      method: conn.method,
      path: String.replace_prefix(conn.request_path, "/api/v1", ""),
      query: conn.query_string,
      body: if(body == "", do: nil, else: Jason.decode!(body)),
      key: header(conn, "idempotency-key"),
      if_match: header(conn, "if-match"),
      authorization: header(conn, "authorization"),
      actor: %{
        kind: header(conn, "x-sixnet-actor-kind"),
        id: header(conn, "x-sixnet-actor-id"),
        display: header(conn, "x-sixnet-actor-display")
      },
      role: header(conn, "x-sixnet-actor-role")
    }
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp json(conn, {status, body}) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end

  @doc "What the control API answers when it does as it is asked."
  def success(%{method: method, path: path} = call) do
    case {method, String.split(path, "/", trim: true)} do
      {"PUT", ["networks", id]} ->
        {201, %{id: id, name: call.body["name"], slug: call.body["slug"], prefix: prefix(id)}}

      {"GET", ["networks", id]} ->
        {200, %{id: id, prefix: prefix(id), device_approval: false}}

      {"PUT", ["networks", id, "device-approval"]} ->
        {200, %{id: id, prefix: prefix(id), device_approval: true}}

      {"DELETE", ["networks", id, "device-approval"]} ->
        {200, %{id: id, prefix: prefix(id), device_approval: false}}

      {"GET", ["networks", _id, "waiting"]} ->
        {200, %{waiting: []}}

      {"GET", ["networks", _id, "removed"]} ->
        {200, %{removed: []}}

      {"PUT", ["networks", id, "nodes", node, "place"]} ->
        {200, %{network_id: id, node_id: node, status: "active"}}

      {"DELETE", ["networks", id, "nodes", node, "place"]} ->
        {200, %{network_id: id, node_id: node, status: "removed"}}

      {"GET", ["people", _id, "absences"]} ->
        {200, %{absences: []}}

      {change, ["networks", id, "nodes", node, "absence"]} ->
        {200, %{network_id: id, node_id: node, absent: change == "PUT"}}

      {"PUT", ["networks", id, "closure"]} ->
        {200, %{id: id, closed_at: DateTime.utc_now()}}

      {"PUT", ["people", id]} ->
        {200, %{id: id, label: call.body["label"], removed_at: nil}}

      {"DELETE", ["people", id]} ->
        {200, %{id: id, removed_at: DateTime.utc_now()}}

      {"POST", ["networks", _id, "members", _person, "enrollments"]} ->
        {201, %{enrollment: material(call.key), replaced: []}}

      {"GET", ["networks", _id, "nodes", _node]} ->
        {404, %{error: "not_found"}}

      # A node the tenant has never had.
      {"GET", ["nodes", _node]} ->
        {404, %{error: "not_found"}}

      {_change, ["networks", id, "members", person]} ->
        {200, %{network_id: id, person_id: person}}

      {"GET", ["networks", _id, "policy"]} ->
        {200, %{policy: nil, revision: 0, etag: "empty", updated_at: nil}}

      {"PUT", ["networks", _id, "policy"]} ->
        raw = call.body["policy"]
        etag = :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)

        {200,
         %{
           policy: raw,
           revision: 1,
           etag: etag,
           tests_passed: 0,
           warnings: [],
           updated_at: DateTime.utc_now()
         }}

      {"DELETE", ["networks", _id, "policy"]} ->
        {200, %{policy: nil, revision: 2, etag: "empty", updated_at: DateTime.utc_now()}}

      {"POST", ["networks", _id, "policy", "validate"]} ->
        {200, %{valid: true, tests_passed: 0, compiled_rules: 0, warnings: []}}

      {"PUT", ["networks", id, "nodes", node_id, "tags"]} ->
        {200, %{node_id: node_id, network_id: id, tags: call.body["tags"]}}

      {"GET", ["networks", _id, "check"]} ->
        {200, %{allowed: false, reason: "no_grant"}}

      {"GET", ["networks", _id, "refusals"]} ->
        {200, %{refusals: []}}

      {"GET", ["networks", _id, "timeline"]} ->
        {200, %{events: []}}

      {"GET", ["networks", _id, "links"]} ->
        {200, %{outgoing: [], incoming: []}}

      {"POST", ["networks", id, "links"]} ->
        link = %{
          id: UUIDv7.generate(),
          status: "pending",
          provider: %{id: id, slug: "provider", name: "Provider"},
          consumer: %{id: UUIDv7.generate(), slug: call.body["consumer_slug"], name: "Consumer"}
        }

        {201, %{link: link, token: "6nl_stub_token"}}

      {"POST", ["networks", id, "links", "accept"]} ->
        {200,
         %{
           id: UUIDv7.generate(),
           status: "active",
           provider: %{id: UUIDv7.generate(), slug: "provider", name: "Provider"},
           consumer: %{id: id, slug: "consumer", name: "Consumer"}
         }}

      {"DELETE", ["networks", id, "links", link_id]} ->
        {200,
         %{
           id: link_id,
           status: "revoked",
           provider: %{id: id, slug: "provider", name: "Provider"},
           consumer: %{id: UUIDv7.generate(), slug: "consumer", name: "Consumer"}
         }}

      {"GET", ["networks", _id, "nodes"]} ->
        {200, %{nodes: []}}

      {"DELETE", ["networks", _id, "nodes", node]} ->
        {200, %{id: node, status: "revoked"}}

      {"PUT", ["nodes", node, "claim-expiry"]} ->
        {200, %{id: node, claim_expires_at: call.body["expires_at"], claim_lapsed: false}}

      {"DELETE", ["enrollments", id]} ->
        {200, %{id: id, status: "revoked", node_id: nil}}

      {"PUT", ["networks", _id, "nodes", node, "services", port]} ->
        {200, %{id: service_id(), node_id: node, port: String.to_integer(port)}}

      {"PUT", ["networks", _id, "services", service, "approval"]} ->
        {200, %{id: service, state: "approved"}}

      {"GET", ["networks", _id, "services"]} ->
        {200, %{services: []}}

      {"DELETE", ["networks", _id, "services", service]} ->
        {200, %{id: service, state: "removed"}}
    end
  end

  @doc """
  Join material as the control API mints it, the same for the same key. Each
  secret in it names the key, so a test can look for it in a log.
  """
  def material(key) do
    tag = Base.url_encode64(:crypto.hash(:sha256, key || ""), padding: false)

    %{
      enrollment_id: UUIDv7.generate(),
      preauth_key: "preauth-secret-" <> tag,
      nonce: "nonce-secret-" <> tag,
      head_url: "https://head.6net.test",
      expires_at: DateTime.utc_now() |> DateTime.add(600) |> DateTime.to_iso8601(),
      gateway_addr: "fd06:6e7::1",
      gateway_port: 443,
      gateway_ca: "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"
    }
  end

  @doc """
  A node id as the control API mints one, a UUIDv7, whose time is `at`, to
  the millisecond.
  """
  def node_id_at(%DateTime{} = at) do
    {:ok, <<_ms::48, rest::bits>>} = Ecto.UUID.dump(UUIDv7.generate())
    Ecto.UUID.load!(<<DateTime.to_unix(at, :millisecond)::48, rest::bits>>)
  end

  @doc """
  A node of a person's, as `GET /networks/N/nodes` lists it: ours by the
  enrolment `claim_of/1` names, since the time in its id, as a device that
  joined through us and has been nobody else's is. `fields` says otherwise.
  """
  def node(node_id, owner, address, fields \\ %{}) do
    {:ok, <<ms::48, _rest::bits>>} = Ecto.UUID.dump(node_id)

    Map.merge(
      %{
        "node_id" => node_id,
        "name" => "laptop.ada",
        "owner" => %{"kind" => "user", "id" => owner, "name" => "ada"},
        "registered_at" => ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
        "enrollment_id" => claim_of(node_id),
        "address" => address,
        "tags" => [],
        "status" => "active",
        "presence" => %{"path" => "direct", "last_seen_at" => nil}
      },
      fields
    )
  end

  @doc """
  A node as `GET /nodes/N` answers for it: the tenant's own claim on it, in
  whatever networks, here in none. `fields` says otherwise.
  """
  def claimed(node_id, owner, fields \\ %{}) do
    Map.merge(
      %{
        "id" => node_id,
        "name" => "laptop.ada",
        "status" => "active",
        "owner" => %{"kind" => "user", "id" => owner, "name" => "ada"},
        "network_ids" => [],
        "control_closed" => false,
        "claim_expires_at" => nil,
        "claim_lapsed" => false,
        "presence" => %{"path" => "direct", "last_seen_at" => nil}
      },
      fields
    )
  end

  @doc "The enrolment that `node/4` says made our claim on a node: one for each node."
  def claim_of(node_id),
    do: Ecto.UUID.load!(:crypto.hash(:md5, "the enrolment that claimed " <> node_id))

  def service_id, do: "0193a000-0000-7000-8000-00000000005e"
  def prefix(_network), do: "fd06:6e7:0:3::/80"
end
