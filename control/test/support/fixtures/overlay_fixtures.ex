defmodule Sixnet.OverlayFixtures do
  @moduledoc """
  The shapes every overlay test needs before it can say anything: an
  organization holding a `/64`, nodes of each ownership holding grants in it,
  and the platform gateway as it appears inside one tenant.

  Every one of these drives the context's own doors — `enroll_node/2`,
  `grant_address/3`, `declare_service/3`, `approve_service/3`,
  `place_gateway/3` — rather than inserting rows. A fixture that inserts is a fixture that can be true of a
  database the application could never have produced, and these are the rows a
  ledger's projection wrote.

  ## Whose scope approves the gateway

  The gateway's NODE is the platform's — its machine belongs to
  `Sixnet.Overlay.Network.system_org_id/0`, which is the only thing
  that makes a machine the platform's — so it is enrolled by a scope bound
  there, on a **real membership** in the platform organization rather than a
  `%Actor{}` with the organization swapped underneath it. A fabricated scope
  passes the tenant check and fails the role rule, which makes it a fixture
  that is true of a database the application could never have produced — the
  one thing this module exists not to be.

  Its ADDRESS and its SERVICE both live in the customer's organization, which
  is the tenant those rows belong to — and both are admitted by that same
  platform scope, through `Sixnet.Overlay.place_gateway/3`. That door is
  S4's answer to what this fixture used to have to fake: the `:overlay` policy
  is a tenant role and refuses the platform in a customer's organization, so
  the gateway has an authority of its own, `:overlay_platform_manage`, checked
  against the platform organization. No customer admin is in the loop, because
  in a real deployment there is none.
  """

  import Ecto.Query, only: [from: 2]
  import Sixnet.AccountsFixtures
  import Sixnet.ActorHelpers

  alias Sixnet.Subjects
  alias Sixnet.Subjects.Subject

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Traffic.Coverage
  alias Sixnet.Overlay.Traffic.Live
  alias Sixnet.Repo

  @doc """
  An admin scope in a fresh organization that already holds its overlay `/64`.

  The platform organization is touched **first**, before anything takes the
  installation-wide `overlay:prefix` lock, and that ordering is the whole
  reason it happens here rather than in `gateway_fixture/1`. Both are global:
  the system organization is one row every test that needs a gateway inserts or
  reads, and the prefix lock is one lock every allocation takes. A suite where
  some tests reach them in one order and some in the other deadlocks under
  `async: true`, because a sandboxed test holds both for its whole duration.
  """
  @spec overlay_scope_fixture(map()) :: Actor.t()
  def overlay_scope_fixture(org_attrs \\ %{}) do
    _platform = system_org_fixture()

    %{}
    |> workos_user_org_scope_fixture(org_attrs)
    |> with_prefix()
  end

  @doc """
  The same person, bound to a second organization they administer.

  One node, two organizations, two addresses, both live (design §3) — and the
  second tenant needs an actor who may manage it, because every decision below
  is checked against the organization it acts on.
  """
  @spec bound_to(Actor.t(), Sixnet.Overlay.Network.t()) :: Actor.t()
  def bound_to(%Actor{} = scope, organization) do
    organization_membership_fixture(organization, person_of(scope), %{role: :admin})
    with_prefix(in_network(scope, organization))
  end

  @doc """
  An indifferent head: every call it is given answers `200`.

  Revoking a node tells the head to forget it — `Sixnet.Overlay.revoke_node/4`
  and `Sixnet.Overlay.revoke_runtime/1` both call
  `Sixnet.Overlay.Revocation.forget_on_head/1` once their transaction has
  committed — so a test that revokes anything reaches the client's `Req.Test`
  plug, and a name with no stub raises rather than refusing. This is for the
  tests that revoke in passing and have nothing to say about the head; one that
  asserts on WHAT the head was told installs its own stub instead.
  """
  @spec stub_head!() :: :ok
  def stub_head! do
    Req.Test.stub(Overlay.Head.Client, fn conn -> Plug.Conn.send_resp(conn, 200, "{}") end)
  end

  @doc "A node owned by a machine of the scope's organization, plus its grant."
  @spec machine_node_fixture(Actor.t(), keyword()) :: {Overlay.Node.t(), Overlay.NodeGrant.t()}
  def machine_node_fixture(%Actor{} = scope, opts \\ []) do
    machine = machine_fixture(%{organization: network_of(scope)})
    granted_node_fixture(scope, %{machine_id: machine.id}, opts)
  end

  @doc "A node owned by the scope's user, plus its grant."
  @spec user_node_fixture(Actor.t(), keyword()) :: {Overlay.Node.t(), Overlay.NodeGrant.t()}
  def user_node_fixture(%Actor{} = scope, opts \\ []),
    do: granted_node_fixture(scope, %{user_id: scope.id}, opts)

  @doc "A node owned by a case runtime in the scope's organization, plus its grant."
  @spec case_node_fixture(Actor.t(), keyword()) :: {Overlay.Node.t(), Overlay.NodeGrant.t()}
  def case_node_fixture(%Actor{} = scope, opts \\ []) do
    granted_node_fixture(scope, %{case_runtime_id: case_runtime_fixture(scope).id}, opts)
  end

  @doc """
  An `agent_runs` row in the scope's organization — what `case_runtime_id`
  points at (master §6: there is no `case_runtimes` table).
  """
  @spec case_runtime_fixture(Actor.t(), map()) :: Subject.t()
  def case_runtime_fixture(%Actor{} = scope, attrs \\ %{}) do
    attrs = Map.new(attrs)

    {:ok, run} =
      Subjects.put(%{
        id: UUIDv7.generate(),
        kind: "runtime",
        label: attrs[:sprite_name] || attrs[:label] || "sprite-#{unique()}",
        organization_id: attrs[:organization_id] || scope.network_id
      })

    run
  end

  @doc """
  An active node bound to a given runtime (`case_runtime_id == run.id`), plus
  its address grant — the shape `Overlay.node_with_presence/1` and the Builder's
  `await_overlay/2` look for. Returns the node alone; use `presence_fixture/1`
  to give it the heartbeat those two require.
  """
  @spec node_for_runtime_fixture(Actor.t(), Subject.t(), keyword()) :: Overlay.Node.t()
  def node_for_runtime_fixture(%Actor{} = scope, %Subject{kind: "runtime"} = run, opts \\ []) do
    {node, _grant} = granted_node_fixture(scope, %{case_runtime_id: run.id}, opts)
    node
  end

  @doc """
  Simulates a case sandbox's connector joining the overlay, keyed on its
  `sprite_name` — the one fact a mocked build's exec stub holds when it "sees"
  `connector proxy` launch. It finds the build's `AgentRun` by that name, enrols
  an active node for it, gives it the address grant a real registration writes,
  and records a presence heartbeat — which is what a real connector's
  registration + first heartbeat produce and what `await_overlay/2` then waits
  for. Returns the node.
  """
  @spec connector_joined_fixture!(String.t()) :: Overlay.Node.t()
  def connector_joined_fixture!(sprite_name) when is_binary(sprite_name) do
    # The NEWEST run for the sprite, not the only one: a question resume reuses
    # a retained sprite by name, so the paused attempt's row and its resume's
    # both carry it — and the connector joining now is the live (newest) run's.
    # The real binary matches this only because the Builder clears the stale
    # `overlay-state/` before relaunching (`reset_stale_connector/2`); with the
    # state kept, `LoadNode()` would skip the exchange and enrol nobody.
    run =
      Repo.one!(
        from(r in Subject,
          where: r.kind == "runtime" and r.label == ^sprite_name,
          order_by: [desc: r.inserted_at, desc: r.id],
          limit: 1
        )
      )

    organization = Repo.get!(Sixnet.Overlay.Network, run.organization_id)
    scope = Actor.system(:test, network_id: organization.id)

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "case-node-#{unique()}",
        head_node_id: "hn-#{unique()}",
        case_runtime_id: run.id
      })

    # The address grant a real join produces at REGISTRATION — the head's
    # `bind/2` writes it via the ungated `Grants.grant/3` (not the
    # `:overlay_manage`-gated `grant_address/3` door), with a userless
    # `:overlay_head` system actor. The fixture mirrors that line for line.
    # Without this `node_grants` row the case node holds no address in the org,
    # and `Grants.derive_for_runtime_start/3`'s reach grant would fail its
    # `(grantee_node_id, organization_id)` foreign key.
    actor = Actor.system(:overlay_head, network_id: organization.id)
    {:ok, _grant} = Grants.grant(actor, node, organization)

    :ok = presence_fixture(node)
    node
  end

  @doc """
  Records a heartbeat for `node`, giving it the `node_presence` row a fresh join
  reports. Nothing under `test/support` inserts `NodePresence` otherwise, so this
  goes through `Overlay.record_presence/2` — the same upsert a real heartbeat
  takes — rather than writing the row by hand.
  """
  @spec presence_fixture(Overlay.Node.t(), map()) :: :ok
  def presence_fixture(%Overlay.Node{} = node, attrs \\ %{}) do
    {:ok, _presence} = Overlay.record_presence(node, attrs)
    :ok
  end

  @doc """
  An enrollment walked to `:state` through the context's own doors.

  Nothing here inserts a row or moves a column: every state below is the fold
  of the events it took to get there, which is what makes a fixture in
  `:registered` a shape the application could actually have produced. The walk
  is the state machine's own order — mint, issue, register, then one of the
  four terminals — so asking for `:compromised` gets an enrollment that was
  genuinely bound before somebody else presented its key.

  `attrs` names the subject (`:machine_id`, `:user_id` or `:case_runtime_id`;
  the scope's user by default), and may pin `:nonce_hash`, `:preauth_key_id`,
  `:preauth_expires_at` and the bound node's `:node_key`. `:computer_id` is
  the mark a computer's join trade writes
  (`Sixnet.Overlay.EnrollmentFlow.begin_for_computer/3`). An enrollment issued with an expiry already in
  the past is the sweeper's whole subject, so that one is a parameter rather
  than a clock nobody can move.

  The four live states only. `:expired`, `:refused` and `:compromised` are
  reached by calling the door that ends an enrollment, and a test that wants
  one is a test about that door.
  """
  @spec enrollment_fixture(Actor.t(), map() | keyword()) :: Overlay.Enrollment.t()
  def enrollment_fixture(%Actor{} = scope, attrs \\ %{}) do
    attrs = Map.new(attrs)

    {:ok, enrollment} =
      Overlay.mint_enrollment(
        scope,
        scope
        |> subject_of(attrs)
        |> Map.merge(Map.take(attrs, [:computer_id]))
        |> Map.put(:nonce_hash, Map.get(attrs, :nonce_hash, "sha256:#{unique()}"))
      )

    walk(scope, enrollment, Map.get(attrs, :state, :minting), attrs)
  end

  defp subject_of(%Actor{} = scope, attrs) do
    case Map.take(attrs, [:machine_id, :user_id, :case_runtime_id]) do
      empty when map_size(empty) == 0 -> %{user_id: scope.id}
      subject -> subject
    end
  end

  defp walk(_scope, enrollment, :minting, _attrs), do: enrollment

  defp walk(scope, enrollment, state, attrs) do
    {:ok, issued} =
      Overlay.issue_enrollment(
        scope,
        enrollment,
        Map.get(attrs, :preauth_key_id, "pak-#{unique()}"),
        Map.get(attrs, :preauth_expires_at, DateTime.add(DateTime.utc_now(), 600, :second))
      )

    beyond_issued(scope, issued, state, attrs)
  end

  defp beyond_issued(_scope, enrollment, :issued, _attrs), do: enrollment

  defp beyond_issued(scope, enrollment, state, attrs) when state in [:registered, :exchanged] do
    # ONE node key, on the node and on the binding. A real registration passes
    # the head's `node_key` to both (`Sixnet.Overlay.EnrollmentFlow`), so a
    # fixture that gave the node none would leave a bound node with no open key
    # interval — a shape the application cannot produce, and the one thing an
    # incident reads to say which machine presented something.
    node_key = Map.get(attrs, :node_key, "nodekey:#{unique()}")

    {:ok, node} =
      Overlay.enroll_node(
        scope,
        Map.merge(subject_of(scope, attrs), %{
          name: "node-#{unique()}",
          head_node_id: "hn-#{unique()}",
          node_key: node_key
        })
      )

    {:ok, registered} =
      Overlay.register_enrollment(scope, enrollment, %{
        node_id: node.id,
        node_key: node_key,
        machine_key: "mkey:#{unique()}",
        head_node_id: node.head_node_id
      })

    beyond_registered(scope, registered, state, attrs)
  end

  defp beyond_registered(_scope, enrollment, :registered, _attrs), do: enrollment

  defp beyond_registered(scope, enrollment, :exchanged, _attrs) do
    {:ok, exchanged} = Overlay.exchange_enrollment(scope, enrollment)
    exchanged
  end

  @doc """
  A `registered` enrollment, the node it bound, and the nonce the sandbox holds.

  `%{enrollment:, node:, nonce:}`. The nonce is a real one rather than the
  placeholder `enrollment_fixture/2` writes, because the exchange compares
  against `nonce_hash` and a test that cannot present the nonce cannot reach
  any branch past the first.

  `attrs` is `enrollment_fixture/2`'s: name `:case_runtime_id` for the
  enrollment that gets a runtime token, and nothing for the user-owned one that
  gets a node credential alone.
  """
  @spec registered_enrollment_fixture(Actor.t(), map() | keyword()) :: %{
          enrollment: Overlay.Enrollment.t(),
          node: Overlay.Node.t(),
          nonce: String.t()
        }
  def registered_enrollment_fixture(%Actor{} = scope, attrs \\ %{}) do
    nonce = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

    enrollment =
      enrollment_fixture(
        scope,
        attrs
        |> Map.new()
        |> Map.merge(%{state: :registered, nonce_hash: EnrollmentFlow.hash(nonce)})
      )

    %{
      enrollment: enrollment,
      node: Repo.get!(Overlay.Node, enrollment.node_id),
      nonce: nonce
    }
  end

  @doc """
  A node with a grant in `:organization` (the scope's, by default), owned by
  whatever `owner` names.
  """
  @spec granted_node_fixture(Actor.t(), map(), keyword()) ::
          {Overlay.Node.t(), Overlay.NodeGrant.t()}
  def granted_node_fixture(%Actor{} = scope, owner, opts \\ []) do
    organization = Keyword.get(opts, :organization, network_of(scope))

    {:ok, node} =
      Overlay.enroll_node(
        scope,
        Map.merge(
          %{
            name: Keyword.get(opts, :name, "node-#{unique()}"),
            head_node_id: "hn-#{unique()}"
          },
          owner
        )
      )

    {:ok, grant} = Overlay.grant_address(scope, node, organization)

    {node, grant}
  end

  @doc """
  A node holding a live grant, and the credential it will present.

  `{node, grant, credential}`. The credential is minted and issued through
  `Sixnet.Overlay.Credentials` and `issue_node_credential/3` — the same two
  doors the exchange uses — so what the row holds is the hash and what the test
  holds is the only copy of the secret, which is the arrangement being tested.
  """
  @spec credentialled_node_fixture(Actor.t(), keyword()) ::
          {Overlay.Node.t(), Overlay.NodeGrant.t(), String.t()}
  def credentialled_node_fixture(%Actor{} = scope, opts \\ []) do
    {node, grant} = user_node_fixture(scope, opts)
    {credential, hash} = Credentials.mint()
    {:ok, node} = Overlay.issue_node_credential(scope, node, hash)

    {node, grant, credential}
  end

  @doc "`credentialled_node_fixture/2` for a node owned by a machine of the scope's organization."
  @spec credentialled_machine_node_fixture(Actor.t(), keyword()) ::
          {Overlay.Node.t(), Overlay.NodeGrant.t(), String.t()}
  def credentialled_machine_node_fixture(%Actor{} = scope, opts \\ []) do
    {node, grant} = machine_node_fixture(scope, opts)
    {credential, hash} = Credentials.mint()
    {:ok, node} = Overlay.issue_node_credential(scope, node, hash)

    {node, grant, credential}
  end

  @doc """
  The overlay address a grant names, as the gateway would spell it in
  `X-Overlay-Peer`.

  Derived from the organization's `/64` and the grant's `host_index`, through
  `Sixnet.Overlay.Prefix.address/2` — never a literal and never a second
  derivation, for the reason `Sixnet.Overlay.NodeGrant` gives: an org's
  prefix and a node's address cannot disagree while only one of them is written
  down.
  """
  @spec grant_address_string(Overlay.NodeGrant.t()) :: String.t()
  def grant_address_string(%Overlay.NodeGrant{} = grant) do
    %{overlay_prefix: prefix} = Repo.get!(Sixnet.Overlay.Network, grant.organization_id)

    %Postgrex.INET{address: address} = Prefix.address(prefix, grant.host_index)

    address |> :inet.ntoa() |> to_string()
  end

  @doc """
  An unnamed `Sixnet.Overlay.Traffic.Coverage` for this test, allowed the
  test's sandbox connection and writing on its own (`autoflush: true`) unless
  `opts` say otherwise. Supervised by the test, so it stops — and writes what
  it holds — before the sandbox closes. The application's own instance does
  not write in tests (config/test.exs); a test that checks coverage rows uses
  one of these.
  """
  @spec traffic_coverage!(keyword()) :: pid()
  def traffic_coverage!(opts \\ []) do
    opts = opts |> Keyword.put(:name, nil) |> Keyword.put_new(:autoflush, true)
    pid = ExUnit.Callbacks.start_supervised!({Coverage, opts})
    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), pid)
    pid
  end

  @doc """
  Starts the organization's `Sixnet.Overlay.Traffic.Live` for this test, lets
  it use the test's sandbox connection, and stops it — flushing — before the
  sandbox closes.

  Every test that makes an organization's traffic process start (an ingest, a
  watcher, a channel join) calls this first for that organization. The process
  is on demand under an application supervisor, so one the test did not start
  this way would outlive it and flush into a sandbox that is gone.
  """
  @spec traffic_live!(Ecto.UUID.t(), keyword()) :: pid()
  def traffic_live!(org_id, opts \\ []) do
    {:ok, pid} = Live.ensure_started(org_id, opts)
    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), pid)
    ExUnit.Callbacks.on_exit(fn -> Live.stop(org_id) end)
    pid
  end

  @doc """
  One refused attempt `destination` reported: `source` → `destination`, on
  `:port` (8080), `:count` times (1), first seen `:at` (now) and last seen
  `:until` (`:at`).
  """
  @spec reach_refusal_fixture(
          Overlay.Node.t(),
          Overlay.NodeGrant.t(),
          Overlay.NodeGrant.t(),
          keyword()
        ) :: Overlay.ReachRefusal.t()
  def reach_refusal_fixture(%Overlay.Node{} = reporter, source, destination, opts \\ []) do
    at = Keyword.get(opts, :at, DateTime.utc_now())

    {:ok, %{recorded: 1}} =
      Overlay.record_refusals(reporter, %{
        edges: [
          %{
            side: Keyword.get(opts, :side, :destination),
            source_address: grant_address_string(source),
            destination_address: grant_address_string(destination),
            protocol: :tcp,
            port: Keyword.get(opts, :port, 8080),
            count: Keyword.get(opts, :count, 1),
            first_seen_at: at,
            last_seen_at: Keyword.get(opts, :until, at)
          }
        ],
        overflow: 0
      })

    Repo.one!(
      from(refusal in Overlay.ReachRefusal,
        order_by: [desc: refusal.inserted_at, desc: refusal.id],
        limit: 1
      )
    )
  end

  @doc """
  The platform gateway as it appears in the scope's organization: `%{node:,
  grant:, service:}`, the service approved and of kind `:gateway`.

  On the platform's own authority, which is what a real deployment has:
  `Sixnet.Overlay.place_gateway/3` grants the address and approves the
  listener in one call, from one platform-bound scope, with no customer admin
  in the loop. Before S4 this fixture borrowed the customer's admin for both,
  and said so — that was the thing S4 owed a door for.
  """
  @spec gateway_fixture(Actor.t()) :: %{
          node: Overlay.Node.t(),
          grant: Overlay.NodeGrant.t(),
          service: Overlay.NodeService.t()
        }
  def gateway_fixture(%Actor{} = scope) do
    machine = machine_fixture(%{organization: system_org_fixture()})
    platform_scope = platform_scope(scope)

    {:ok, node} =
      Overlay.enroll_node(platform_scope, %{
        name: "gateway-#{unique()}",
        machine_id: machine.id,
        head_node_id: "hn-gw-#{unique()}"
      })

    {:ok, %{grant: grant, service: service}} =
      Overlay.place_gateway(platform_scope, node, network_of(scope))

    %{node: node, grant: grant, service: service}
  end

  @doc """
  The same person, bound to the platform organization by a real membership.

  What a gateway's node is enrolled by. The membership is inserted rather than
  the organization swapped onto the struct, because a `%Actor{}` whose user has
  no membership in the organization it names is a shape the login path never
  produces — and every door that reads a role off it would be reading a role
  nobody granted. Idempotent: two gateways in one test do not insert two
  memberships.
  """
  @spec platform_scope(Actor.t()) :: Actor.t()
  def platform_scope(%Actor{} = scope) do
    platform = system_org_fixture()

    unless Subjects.live_membership(platform.id, scope.id) do
      organization_membership_fixture(platform, person_of(scope), %{role: :admin})
    end

    in_network(scope, platform)
  end

  @doc """
  A whole egress path in one organization, driven through the context's doors.

  `%{scope:, organization:, relay_node:, service:, case_node:, case_runtime:,
  case_address:, unknown_address:}`: an approved `egress` relay on a machine
  node, that the organization has selected and given an allowlist; a case node
  whose `case_runtime_id` names a live `agent_runs` row; and a reach grant from
  the case node to the relay. Every row is a projection its ledger wrote, so
  this is a shape the application could have produced.

  `:allowed_hosts` (default `["*.github.com"]`) becomes the org's allowlist.
  `case_address` is the source address the relay attributes the CONNECT to;
  `unknown_address` is a well-formed overlay address in the same `/64` that
  names no grant, for the refusal a stale or forged source produces.

  Two options stop the walk one step short of a complete path, for the refusals
  that live between the steps: `select_egress: false` skips the organization's
  egress selection and allowlist (so no caller can be bound to the org, and even
  its would-be relay gets the uniform pre-binding refusal `not_selected` with no
  fact), and `reach: false` skips the reach grant (so everything resolves and
  binds but no path stands from the source to the service — `no_reach_grant`).
  """
  @spec egress_path_fixture(keyword()) :: %{
          scope: Actor.t(),
          organization: Sixnet.Overlay.Network.t(),
          relay_node: Overlay.Node.t(),
          service: Overlay.NodeService.t(),
          case_node: Overlay.Node.t(),
          case_grant: Overlay.NodeGrant.t(),
          case_runtime: Subject.t(),
          case_address: String.t(),
          unknown_address: String.t()
        }
  def egress_path_fixture(opts \\ []) do
    allowed_hosts = Keyword.get(opts, :allowed_hosts, ["*.github.com"])
    select_egress = Keyword.get(opts, :select_egress, true)
    reach = Keyword.get(opts, :reach, true)
    scope = overlay_scope_fixture()

    {relay_node, _relay_grant} = machine_node_fixture(scope)

    {:ok, service} =
      Overlay.declare_service(scope, relay_node, %{
        organization_id: scope.network_id,
        kind: :egress,
        port: 8443
      })

    {:ok, service} = Overlay.approve_service(scope, service, "test egress relay")

    if select_egress do
      {:ok, _org_egress} = Overlay.select_egress_service(scope, network_of(scope), service.id)
      {:ok, _org_egress} = Overlay.set_egress_allowlist(scope, network_of(scope), allowed_hosts)
    end

    runtime = case_runtime_fixture(scope)
    {case_node, case_grant} = granted_node_fixture(scope, %{case_runtime_id: runtime.id})

    if reach do
      {:ok, _reach} =
        Overlay.grant_reach(scope, %{
          grantee_node_id: case_node.id,
          service_id: service.id,
          basis: :org_egress_selection,
          basis_ref: service.id,
          expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        })
    end

    %{
      scope: scope,
      organization: network_of(scope),
      relay_node: relay_node,
      service: service,
      case_node: case_node,
      case_grant: case_grant,
      case_runtime: runtime,
      case_address: grant_address_string(case_grant),
      unknown_address: unknown_overlay_address(network_of(scope))
    }
  end

  @doc """
  A runtime mid-flight, holding every overlay artifact a revocation must
  reach: an active node with an address, a runtime token, and the
  `org_egress_selection` reach grant its exit runs through. The runtime is a
  `code_explorer` run, `case_runtime_fixture/2`'s kind.
  `%{scope:, organization:, runtime:, node:, token:, reach_grant:}`.

  Built on `egress_path_fixture/1` — which enrols the node, selects the org's
  relay and opens the reach grant through the context's own doors — plus a
  runtime token, so `Overlay.revoke_runtime/1` has all three of node, token and
  reach grant to end. The token is issued through `issue_runtime_token/3`, the
  same door a real join takes, so the row holds what a real one would.
  """
  @spec running_case_runtime_fixture() :: %{
          scope: Actor.t(),
          organization: Sixnet.Overlay.Network.t(),
          runtime: Subject.t(),
          node: Overlay.Node.t(),
          token: Overlay.RuntimeToken.t(),
          reach_grant: Overlay.ReachGrant.t()
        }
  def running_case_runtime_fixture do
    path = egress_path_fixture()
    scope = path.scope
    node = path.case_node
    run = path.case_runtime
    jti = "jti-#{unique()}"

    {:ok, _node} = Overlay.issue_runtime_token(scope, node, %{jti: jti, case_runtime_id: run.id})

    %{
      scope: scope,
      organization: path.organization,
      runtime: Repo.reload!(run),
      node: node,
      token: Repo.get_by!(Overlay.RuntimeToken, jti: jti),
      reach_grant:
        Repo.get_by!(Overlay.ReachGrant,
          grantee_node_id: node.id,
          basis: :org_egress_selection
        )
    }
  end

  @doc """
  Selects an approved egress relay for the scope's **existing** organization —
  the steps an org admin takes before its agents can exit through a relay.

  `egress_path_fixture/1` walks the same doors, but against a fresh org it makes
  itself. This one takes an org+admin scope a caller already has, so a test can
  drive `Sixnet.Overlay.Grants.derive_for_runtime_start/3` to a real reach
  grant rather than the empty `{:ok, []}` a relay-less org gives. Returns the selected
  egress `NodeService`.
  """
  @spec select_org_egress!(Actor.t(), keyword()) :: Overlay.NodeService.t()
  def select_org_egress!(%Actor{} = scope, opts \\ []) do
    allowed_hosts = Keyword.get(opts, :allowed_hosts, ["*.github.com"])
    {relay_node, _grant} = machine_node_fixture(scope)

    {:ok, service} =
      Overlay.declare_service(scope, relay_node, %{
        organization_id: scope.network_id,
        kind: :egress,
        port: 8443
      })

    {:ok, service} = Overlay.approve_service(scope, service, "test egress relay")
    {:ok, _org_egress} = Overlay.select_egress_service(scope, network_of(scope), service.id)
    {:ok, _org_egress} = Overlay.set_egress_allowlist(scope, network_of(scope), allowed_hosts)
    service
  end

  @doc """
  A relay node in a **different** organization — one no other org has selected.

  `%{scope:, relay_node:}`. Proves that a relay the org did not select refuses
  even an otherwise-admissible CONNECT: resolution finds the source's own org
  and its selected relay, which is not this one.
  """
  @spec other_org_relay_fixture() :: %{scope: Actor.t(), relay_node: Overlay.Node.t()}
  def other_org_relay_fixture do
    scope = overlay_scope_fixture()
    {relay_node, _grant} = machine_node_fixture(scope)
    %{scope: scope, relay_node: relay_node}
  end

  @doc """
  A node enrolled but never given an address — a relay that holds no grant
  anywhere.

  A relay is bound to a source's organization only if that org selected it, so
  a relay holding no grant anywhere is nobody's selected egress. It gets the
  uniform pre-binding refusal for any source, and `Sixnet.Overlay.Egress.admit/2`
  answers without raising and without a fact — there is no tenant to attribute
  a foreign caller's probe to.
  """
  @spec ungranted_node_fixture(Actor.t()) :: Overlay.Node.t()
  def ungranted_node_fixture(%Actor{} = scope) do
    machine = machine_fixture(%{organization: network_of(scope)})

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "node-#{unique()}",
        machine_id: machine.id,
        head_node_id: "hn-#{unique()}"
      })

    node
  end

  @doc """
  Ends a case runtime by stamping `completed_at`.

  Liveness for egress is `completed_at IS NULL` on the `agent_runs` row (master
  §6 — there is no `ended_at` and no `case_runtimes` table), so this is how a
  test retires the runtime an address still points at.
  """
  @spec end_runtime!(Subject.t()) :: :ok
  def end_runtime!(%Subject{kind: "runtime"} = runtime) do
    {:ok, _run} = Subjects.remove(runtime)
    :ok
  end

  @doc """
  An approved `egress` relay in a fresh organization, and the machine whose
  node holds it: `%{scope:, organization:, machine:, service:}`.

  The one shape `mix overlay.import_egress_routes` can place a route against —
  the relay's node is that machine's, and the service is approved, so the
  importer's `NodeService` lookup (machine → node → approved egress) finds it.
  Driven through the context's doors, like every fixture here.
  """
  @spec approved_egress_service_fixture() :: %{
          scope: Actor.t(),
          organization: Sixnet.Overlay.Network.t(),
          machine: Sixnet.Subjects.Subject.t(),
          service: Overlay.NodeService.t()
        }
  def approved_egress_service_fixture do
    scope = overlay_scope_fixture()
    machine = machine_fixture(%{organization: network_of(scope)})

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "relay-#{unique()}",
        head_node_id: "hn-#{unique()}",
        machine_id: machine.id
      })

    {:ok, _grant} = Overlay.grant_address(scope, node, network_of(scope))

    {:ok, service} =
      Overlay.declare_service(scope, node, %{
        organization_id: scope.network_id,
        kind: :egress,
        port: 1080,
        destination: nil
      })

    {:ok, service} = Overlay.approve_service(scope, service, "the relay we run")

    %{scope: scope, organization: network_of(scope), machine: machine, service: service}
  end

  @doc """
  An organization holding a machine the Crystal agent runs on, but **no overlay
  node**: `%{scope:, organization:, machine:}`.

  The case `mix overlay.import_egress_routes` reports rather than guesses — an
  enabled route whose machine has no approved `egress` service to select is
  `:no_approved_service`, not an invented permission. The machine's Connector is
  installed by S7, and until it is there is no node and no service.
  """
  @spec org_with_crystal_machine_fixture() :: %{
          scope: Actor.t(),
          organization: Sixnet.Overlay.Network.t(),
          machine: Sixnet.Subjects.Subject.t()
        }
  def org_with_crystal_machine_fixture do
    scope = overlay_scope_fixture()
    machine = machine_fixture(%{organization: network_of(scope)})
    %{scope: scope, organization: network_of(scope), machine: machine}
  end

  # A `/128` in the organization's own `/64` whose host index was never
  # allocated, so it locates to the org but resolves to no grant. Far above any
  # slot a test could spend, and derived through `Prefix` for the same reason
  # `grant_address_string/1` is: nothing re-derives the addressing scheme.
  defp unknown_overlay_address(%Sixnet.Overlay.Network{overlay_prefix: prefix}) do
    %Postgrex.INET{address: address} = Prefix.address(prefix, 0xFFFF00)
    address |> :inet.ntoa() |> to_string()
  end

  @doc """
  A `:declared` service on a machine node in the scope's organization — the row
  the services console lists before anyone has approved it.

  Modelled on `approved_egress_service_fixture/0` but stopping at
  `declare_service/3`, so what comes back is a `:declared` `%NodeService{}`, not
  an approved one. `:kind` (default `:egress`), `:port` (default `8443`) and
  `:destination` (default `nil`) are the knobs a test needs.
  """
  @spec node_service_fixture(Actor.t(), keyword()) :: Overlay.NodeService.t()
  def node_service_fixture(%Actor{} = scope, opts \\ []) do
    kind = Keyword.get(opts, :kind, :egress)
    port = Keyword.get(opts, :port, 8443)
    destination = Keyword.get(opts, :destination)

    machine = machine_fixture(%{organization: network_of(scope)})

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "node-#{unique()}",
        head_node_id: "hn-#{unique()}",
        machine_id: machine.id
      })

    {:ok, _grant} = Overlay.grant_address(scope, node, network_of(scope))

    {:ok, service} =
      Overlay.declare_service(scope, node, %{
        organization_id: scope.network_id,
        kind: kind,
        port: port,
        destination: destination
      })

    service
  end

  # `grant_address/3` would allocate the prefix anyway; doing it here means a
  # test that only reads an address still finds one.
  defp with_prefix(%Actor{} = scope) do
    {:ok, _prefix} = Overlay.prefix(network_of(scope))
    scope
  end

  defp unique, do: System.unique_integer([:positive])
end
