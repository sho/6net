defmodule Sixnet.Overlay.EnrollmentExchangeTest do
  @moduledoc """
  The node's own side of the join: a nonce traded for the two secrets it will
  hold from then on (master §2.2).

  Master pins the idempotency at `(enrollment_id, node_id, nonce)` for one
  hour, and each third of that key answers a different question — the nonce is
  the proof, the node is the attribution the caller cannot make for itself, and
  the hour is `enrollment_material`'s TTL and no other clock. Every test below
  is about one of the three.

  `node` never comes out of the request: it is the node the overlay ingress
  resolved from the address the gateway attributed, which is what these tests
  pass directly.
  """

  use Sixnet.DataCase, async: true

  # A wrong nonce and a compromised exchange are warnings by design.
  @moduletag :capture_log

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentMaterial
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RuntimeToken

  setup do
    stub_head!()

    scope = overlay_scope_fixture()

    %{scope: scope, joined: registered_enrollment_fixture(scope)}
  end

  defp request(%{enrollment: enrollment, nonce: nonce}),
    do: %{enrollment_id: enrollment.id, nonce: nonce}

  defp node_events(%Node{id: id}) do
    Repo.all(from(event in NodeEvent, where: event.node_id == ^id, order_by: :seq))
  end

  defp events(%Enrollment{id: id}) do
    Repo.all(from(event in EnrollmentEvent, where: event.enrollment_id == ^id, order_by: :seq))
  end

  describe "exchange/2" do
    test "issues both secrets, records exchanged, and keeps only what it may", ctx do
      %{enrollment: enrollment, node: node} = ctx.joined

      assert {:ok, answer} = Overlay.node_exchange(node, request(ctx.joined))

      assert answer.node_id == node.id
      assert is_binary(answer.node_credential)

      # A user-owned enrollment gets no runtime token (master §6), and no
      # config document has been rendered for this node yet.
      assert answer.runtime_token == nil
      assert answer.config == nil

      assert Repo.reload!(enrollment).state == :exchanged

      # The hash and never the credential.
      reloaded = Repo.reload!(node)
      assert reloaded.node_credential_hash == Credentials.hash(answer.node_credential)
      refute reloaded.node_credential_hash == answer.node_credential

      assert ["enrolled", "claimed", "credential_issued"] = Enum.map(node_events(node), & &1.kind)
      assert List.last(events(enrollment)).kind == "exchanged"
    end

    test "a case runtime also gets a runtime token, identity only", ctx do
      runtime = case_runtime_fixture(ctx.scope)
      registered = registered_enrollment_fixture(ctx.scope, %{case_runtime_id: runtime.id})

      assert {:ok, answer} = Overlay.node_exchange(registered.node, request(registered))

      assert is_binary(answer.runtime_token)
      [jti, _secret] = String.split(answer.runtime_token, ".")

      # `jti`, the node, the enrollment and the runtime — and nothing that
      # could go stale (master §2.8). The token itself is never stored.
      assert [token] = Repo.all(RuntimeToken)
      assert token.jti == jti
      assert token.node_id == registered.node.id
      assert token.enrollment_id == registered.enrollment.id
      assert token.case_runtime_id == runtime.id
      assert token.revoked_at == nil

      assert ["enrolled", "claimed", "credential_issued", "token_issued"] =
               Enum.map(node_events(registered.node), & &1.kind)
    end

    test "a machine enrollment gets a credential and no token", ctx do
      machine =
        Sixnet.AccountsFixtures.machine_fixture(%{organization: network_of(ctx.scope)})

      registered = registered_enrollment_fixture(ctx.scope, %{machine_id: machine.id})

      assert {:ok, %{runtime_token: nil, node_credential: credential}} =
               Overlay.node_exchange(registered.node, request(registered))

      assert is_binary(credential)
      assert Repo.aggregate(RuntimeToken, :count) == 0
    end

    test "the config document it hands back is the one the renderer wrote", ctx do
      %{node: node} = ctx.joined
      _gateway = gateway_fixture(ctx.scope)
      {:ok, _grant} = Overlay.grant_address(ctx.scope, node, network_of(ctx.scope))

      {:ok, revision} =
        Store.put_config(Repo, node.id, Render.renderer_version(), %{
          "renderer_version" => 1,
          "revision" => 0,
          "node_id" => node.id
        })

      assert {:ok, %{config: config}} = Overlay.node_exchange(node, request(ctx.joined))
      assert config == revision.rendered
    end
  end

  describe "the hour it is idempotent for" do
    test "a retry returns the SAME material and appends nothing", ctx do
      %{enrollment: enrollment, node: node} = ctx.joined

      assert {:ok, first} = Overlay.node_exchange(node, request(ctx.joined))

      before_enrollment = events(enrollment)
      before_node = node_events(node)

      assert {:ok, ^first} = Overlay.node_exchange(node, request(ctx.joined))
      assert {:ok, ^first} = Overlay.node_exchange(node, request(ctx.joined))

      # Minting a second credential would leave the first one live and
      # unrevokable, so the material IS the answer and it is read, not remade.
      assert events(enrollment) == before_enrollment
      assert node_events(node) == before_node
      assert Repo.aggregate(EnrollmentMaterial, :count) == 1
    end

    test "past the hour there is nothing left to be idempotent with", ctx do
      %{node: node} = ctx.joined

      assert {:ok, _first} = Overlay.node_exchange(node, request(ctx.joined))

      # The sweeper's hour, arrived. A rebuild leaves this table empty too, and
      # design §9 says re-enrol rather than hand out a second credential.
      Repo.delete_all(EnrollmentMaterial)

      assert {:error, :material_purged} = Overlay.node_exchange(node, request(ctx.joined))
      assert Repo.reload!(ctx.joined.enrollment).state == :exchanged
    end
  end

  describe "what it refuses" do
    test "a wrong nonce touches nothing and says nothing about the enrollment", ctx do
      %{enrollment: enrollment, node: node} = ctx.joined
      before = events(enrollment)

      assert {:error, :refused} =
               Overlay.node_exchange(node, %{enrollment_id: enrollment.id, nonce: "not-it"})

      assert Repo.reload!(enrollment).state == :registered
      assert events(enrollment) == before
      assert Repo.aggregate(EnrollmentMaterial, :count) == 0
    end

    test "an enrollment id nobody minted is the same refusal", ctx do
      assert {:error, :refused} =
               Overlay.node_exchange(ctx.joined.node, %{
                 enrollment_id: Ecto.UUID.generate(),
                 nonce: ctx.joined.nonce
               })

      assert Repo.aggregate(EnrollmentEvent, :count) ==
               length(events(ctx.joined.enrollment))
    end

    test "an enrollment that is not registered has nothing to trade", ctx do
      for state <- [:minting, :issued] do
        nonce = "nonce-#{System.unique_integer([:positive])}"

        enrollment =
          enrollment_fixture(ctx.scope, %{
            state: state,
            nonce_hash: Sixnet.Overlay.EnrollmentFlow.hash(nonce)
          })

        assert {:error, :refused} =
                 Overlay.node_exchange(ctx.joined.node, %{
                   enrollment_id: enrollment.id,
                   nonce: nonce
                 })

        assert Repo.reload!(enrollment).state == state
      end
    end

    test "a revoked node is refused even holding the right nonce", ctx do
      %{node: node} = ctx.joined
      {:ok, _grant} = Overlay.grant_address(ctx.scope, node, network_of(ctx.scope))

      {:ok, revoked} =
        Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "the laptop was seized")

      assert {:error, :refused} = Overlay.node_exchange(revoked, request(ctx.joined))
      assert Repo.reload!(ctx.joined.enrollment).state == :registered
      assert Repo.aggregate(EnrollmentMaterial, :count) == 0
    end

    test "an enrollment already declared compromised stays that way", ctx do
      %{enrollment: enrollment, node: node} = ctx.joined

      {:ok, compromised} =
        Overlay.compromise_enrollment(ctx.scope, enrollment, "somebody else had the key")

      before = events(compromised)

      assert {:error, :compromised} = Overlay.node_exchange(node, request(ctx.joined))

      # An unauthenticated caller must not be able to grow a ledger by retrying.
      assert events(compromised) == before
    end
  end

  describe "a different node holding the nonce" do
    test "is compromising, and the evidence is its own key", ctx do
      %{enrollment: enrollment} = ctx.joined
      other = registered_enrollment_fixture(ctx.scope)

      assert {:error, :compromised} = Overlay.node_exchange(other.node, request(ctx.joined))

      compromised = Repo.reload!(enrollment)
      assert compromised.state == :compromised

      # The binding already recorded is kept; what was presented is the
      # evidence the incident is read from.
      assert compromised.node_id == ctx.joined.node.id

      event = List.last(events(enrollment))
      assert event.kind == "compromised"
      assert event.payload["presented_node_key"] == other.enrollment.node_key
      assert event.payload["reason"] =~ "different node"
      assert event.payload["reason"] =~ other.node.id

      # And nothing was handed over.
      assert Repo.aggregate(EnrollmentMaterial, :count) == 0
      assert Repo.reload!(ctx.joined.node).node_credential_hash == nil
    end

    test "cannot replay an exchange that has already happened either", ctx do
      %{enrollment: enrollment, node: node} = ctx.joined
      assert {:ok, _answer} = Overlay.node_exchange(node, request(ctx.joined))

      other = registered_enrollment_fixture(ctx.scope)

      assert {:error, :compromised} = Overlay.node_exchange(other.node, request(ctx.joined))

      # `exchanged` is terminal and the fold absorbs what follows it, so the
      # row does not move — but the attempt IS on the stream, which is the only
      # place an operator will ever see that somebody came back for material
      # that had already been handed over.
      assert Repo.reload!(enrollment).state == :exchanged
      assert List.last(events(enrollment)).kind == "compromised"
    end
  end
end
