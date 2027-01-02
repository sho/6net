defmodule SixnetWeb.ApiHelpers do
  @moduledoc "Calling the control API as a tenant, and the records its tests start from."

  import ExUnit.Assertions
  import Phoenix.ConnTest
  import Plug.Conn
  import Sixnet.OverlayFixtures

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.InternalToken
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias SixnetWeb.OverlayRouter

  @endpoint SixnetWeb.Endpoint

  @doc "A tenant's credential."
  def credential! do
    {:ok, _tenant, credential} = Tenants.create("tenant-#{System.unique_integer([:positive])}")
    credential
  end

  @doc "One call. `body` is sent as JSON and `headers` beside the credential."
  def call(credential, method, path, body \\ %{}, headers \\ %{}) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> credential)
    |> put_req_header("content-type", "application/json")
    |> then(
      &Enum.reduce(headers, &1, fn {name, value}, conn -> put_req_header(conn, name, value) end)
    )
    |> dispatch(@endpoint, method, "/api/v1" <> path, Jason.encode!(body))
  end

  @doc "One call that must answer `status`, as its decoded body."
  def call!(credential, method, path, status, body \\ %{}, headers \\ %{}) do
    credential |> call(method, path, body, headers) |> json_response(status)
  end

  @doc "The headers that name a person as the actor."
  def acting(person_id), do: %{"x-sixnet-actor-kind" => "user", "x-sixnet-actor-id" => person_id}

  def network!(credential) do
    id = UUIDv7.generate()
    slug = "net-#{System.unique_integer([:positive])}"
    call!(credential, :put, "/networks/#{id}", 201, %{name: "Network", slug: slug})
    id
  end

  def machine!(credential, network) do
    id = UUIDv7.generate()
    body = %{kind: "machine", label: "box"}
    call!(credential, :put, "/networks/#{network}/subjects/#{id}", 200, body)
    id
  end

  @doc "A member of the network."
  def member!(credential, network) do
    id = UUIDv7.generate()
    call!(credential, :put, "/people/#{id}", 200, %{label: "Person"})
    call!(credential, :put, "/networks/#{network}/members/#{id}", 200)
    id
  end

  @doc "A node of `owner`, such as `%{machine_id: id}`, with an address in the network."
  def node!(network, owner) do
    {node, _grant} = granted_node_fixture(Actor.system(:test, network_id: network), owner)
    node.id
  end

  def machine_node!(credential, network),
    do: node!(network, %{machine_id: machine!(credential, network)})

  @doc "Gives a node a credential, and answers the only copy of it."
  def node_credential!(node_id) do
    {credential, hash} = Credentials.mint()
    node = Repo.get!(Node, node_id)
    {:ok, _node} = Overlay.issue_node_credential(Actor.system(:test), node, hash)
    credential
  end

  @doc "A node's address in a network, as the gateway spells it."
  def address!(network, node) do
    NodeGrant |> Repo.get_by!(node_id: node, organization_id: network) |> grant_address_string()
  end

  @doc "One heartbeat from a node in a network, as the gateway forwards it."
  def beat(network, node, credential, body) do
    :post
    |> Plug.Test.conn("/overlay/self/presence", Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-overlay-peer", address!(network, node))
    |> put_req_header("x-node-capver", "2")
    |> put_req_header("authorization", "Bearer " <> credential)
    |> OverlayRouter.call(OverlayRouter.init([]))
  end

  @doc "An approved service on a node, through the API."
  def service!(credential, network, node, port, kind \\ "api") do
    path = "/networks/#{network}/nodes/#{node}/services/#{port}"
    %{"id" => id} = call!(credential, :put, path, 200, %{kind: kind})
    call!(credential, :put, "/networks/#{network}/services/#{id}/approval", 200)
    id
  end

  @doc """
  A network's dedicated Sites computer, the machine made for it and that
  machine's node, joined. `opts` spoil it: `:purpose` and `:runner` are the
  computer's, `:mark` the computer its enrolment names and `:state` how far that
  got.
  """
  def site_computer!(credential, network, opts \\ []) do
    [computer, machine] = [UUIDv7.generate(), UUIDv7.generate()]
    subjects = "/networks/#{network}/subjects"

    call!(credential, :put, "#{subjects}/#{computer}", 200, %{
      kind: "computer",
      label: "sites",
      runner: Keyword.get(opts, :runner, "test-runner"),
      purpose: Keyword.get(opts, :purpose, "site_runtime")
    })

    call!(credential, :put, "#{subjects}/#{machine}", 200, %{
      kind: "machine",
      label: "sites",
      computer_id: computer
    })

    mark = Keyword.get(opts, :mark, computer)
    joined = computer_node!(network, machine, mark, Keyword.get(opts, :state, :exchanged))
    Map.merge(joined, %{computer: computer, machine: machine})
  end

  @doc "A node of a machine, joined with an enrolment that names `computer`."
  def computer_node!(network, machine, computer, state \\ :exchanged) do
    actor = Actor.system(:test, network_id: network)

    enrollment =
      enrollment_fixture(actor, machine_id: machine, computer_id: computer, state: state)

    node = Repo.get!(Node, enrollment.node_id)
    {:ok, grant} = Overlay.grant_address(actor, node, Repo.get!(Network, network))
    %{node: node, grant: grant, enrollment: enrollment}
  end

  def in_an_hour, do: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

  @doc "The platform's gateway, and a head that mints a new key for every enrolment."
  def platform! do
    platform_head!()
    gateway_fixture(platform_scope(overlay_scope_fixture()))
  end

  @doc "A head that mints a new key for every enrolment."
  def platform_head! do
    Req.Test.stub(Client, fn
      %{request_path: "/api/v1/preauthkey"} = conn ->
        ordinal = System.unique_integer([:positive, :monotonic])
        key = %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
        Req.Test.json(conn, %{"preAuthKey" => key})

      conn ->
        send_resp(conn, 200, "{}")
    end)
  end

  @doc "One call from the head, which must answer 200, as its decoded body."
  def as_head(method, path, body \\ %{}) do
    secret = Application.get_env(:sixnet, Sixnet.Overlay)[:head_shared_secret]

    build_conn()
    |> put_req_header("authorization", "Bearer " <> secret)
    |> put_req_header("content-type", "application/json")
    |> dispatch(@endpoint, method, "/overlay/head" <> path, Jason.encode!(body))
    |> json_response(200)
  end

  @doc """
  The head of `platform_head!/0` reports the node that joined with this
  material. What the registration queued is left queued.
  """
  def register!(%{"preauth_key" => "hskey-auth-" <> ordinal}) do
    registration = %{
      preauth_key_id: "pak-" <> ordinal,
      node_key: "nodekey:#{ordinal}",
      machine_key: "mkey:#{ordinal}",
      head_node_id: "hn-#{ordinal}"
    }

    %{"node_id" => node} = as_head(:post, "/register", registration)
    %{id: node, head_node_id: registration.head_node_id}
  end

  @doc """
  What `fun` answers while the database refuses every query this process makes:
  inside a transaction that a failed query has ended.
  """
  def without_database(fun) do
    {:error, answer} =
      Sixnet.Repo.transaction(fn ->
        {:error, _ended} = Sixnet.Repo.query("SELECT no_such_column", [], mode: :transaction)
        Sixnet.Repo.rollback(fun.())
      end)

    answer
  end

  @doc """
  The gateway asks for its certificate, and is answered: the status, and the
  decoded body.
  """
  def gateway_certificate(addresses) do
    conn =
      :post
      |> Plug.Test.conn("/internal/gateway/cert", Jason.encode!(%{addresses: addresses}))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> InternalToken.mint())
      |> OverlayRouter.call(OverlayRouter.init([]))

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  @doc "Marks a subject removed, at `at`, and lets go of nothing that it holds."
  def mark_removed!(id, at \\ DateTime.utc_now(:microsecond)) do
    Sixnet.Subjects.Subject
    |> Sixnet.Repo.get!(id)
    |> Ecto.Changeset.change(removed_at: at)
    |> Sixnet.Repo.update!()
  end

  @doc "Places the gateway in the network, which its first enrolment does."
  def place_gateway!(credential, network) do
    machine = machine!(credential, network)
    path = "/networks/#{network}/subjects/#{machine}/enrollments"
    assert %{"enrollment" => _material} = call!(credential, :post, path, 201)
    :ok
  end
end
