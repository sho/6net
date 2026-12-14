defmodule Sixnet.Overlay.SubjectTenancyTest do
  @moduledoc """
  An enrollment leads to a grant and a grant belongs to one tenant, so the
  subject an enrollment or a node names must belong to the organization the
  scope is in. A scope in org A naming org B's machine id is refused before
  anything is appended.

  One test per subject kind per writer, positive and negative — three kinds,
  two writers, and the check is one helper both call.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.NodeEvent

  setup do
    scope = workos_user_org_scope_fixture()
    other = workos_user_org_scope_fixture()
    %{scope: scope, other: other}
  end

  defp agent_run(scope) do
    Sixnet.OverlayFixtures.case_runtime_fixture(scope)
  end

  describe "minting an enrollment" do
    test "refuses a deleted machine at the shared mint boundary", %{scope: scope} do
      machine = machine_fixture(%{organization: network_of(scope)})
      assert {:ok, _} = Sixnet.Overlay.remove_machine(scope, machine)

      assert {:error, :subject_not_in_organization} =
               Overlay.mint_enrollment(scope, %{machine_id: machine.id, nonce_hash: "deleted"})

      assert Repo.aggregate(EnrollmentEvent, :count) == 0
    end

    test "accepts a machine in the scope's organization", %{scope: scope} do
      machine = machine_fixture(%{organization: network_of(scope)})

      assert {:ok, enrollment} =
               Overlay.mint_enrollment(scope, %{machine_id: machine.id, nonce_hash: "sha256:m1"})

      assert enrollment.machine_id == machine.id
    end

    test "refuses a machine in another organization", %{scope: scope, other: other} do
      machine = machine_fixture(%{organization: network_of(other)})

      assert {:error, :subject_not_in_organization} =
               Overlay.mint_enrollment(scope, %{machine_id: machine.id, nonce_hash: "sha256:m2"})

      # Refused before anything was appended: no aggregate was created.
      assert Repo.aggregate(EnrollmentEvent, :count) == 0
    end

    test "accepts a user with a live membership", %{scope: scope} do
      assert {:ok, enrollment} =
               Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:u1"})

      assert enrollment.user_id == scope.id
    end

    test "refuses a user who is a member of another organization", %{scope: scope, other: other} do
      assert {:error, :subject_not_in_organization} =
               Overlay.mint_enrollment(scope, %{user_id: other.id, nonce_hash: "sha256:u2"})
    end

    test "refuses a user whose membership was soft-deleted", %{scope: scope} do
      :ok = Sixnet.Subjects.end_member(scope.network_id, scope.id)

      assert {:error, :subject_not_in_organization} =
               Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:u3"})
    end

    test "accepts a case runtime in the scope's organization", %{scope: scope} do
      run = agent_run(scope)

      assert {:ok, enrollment} =
               Overlay.mint_enrollment(scope, %{
                 case_runtime_id: run.id,
                 nonce_hash: "sha256:r1"
               })

      assert enrollment.case_runtime_id == run.id
    end

    test "refuses a case runtime in another organization", %{scope: scope, other: other} do
      run = agent_run(other)

      assert {:error, :subject_not_in_organization} =
               Overlay.mint_enrollment(scope, %{
                 case_runtime_id: run.id,
                 nonce_hash: "sha256:r2"
               })
    end
  end

  describe "enrolling a node" do
    test "refuses a deleted machine at the shared node boundary", %{scope: scope} do
      machine = machine_fixture(%{organization: network_of(scope)})
      assert {:ok, _} = Sixnet.Overlay.remove_machine(scope, machine)

      assert {:error, :subject_not_in_organization} =
               Overlay.enroll_node(scope, %{
                 name: "removed",
                 machine_id: machine.id,
                 head_node_id: head_node_id()
               })

      assert Repo.aggregate(NodeEvent, :count) == 0
    end

    test "accepts a machine in the scope's organization", %{scope: scope} do
      machine = machine_fixture(%{organization: network_of(scope)})

      assert {:ok, node} =
               Overlay.enroll_node(scope, %{
                 name: "n1",
                 machine_id: machine.id,
                 head_node_id: head_node_id()
               })

      assert node.machine_id == machine.id
    end

    test "refuses a machine in another organization", %{scope: scope, other: other} do
      machine = machine_fixture(%{organization: network_of(other)})

      assert {:error, :subject_not_in_organization} =
               Overlay.enroll_node(scope, %{
                 name: "n1",
                 machine_id: machine.id,
                 head_node_id: head_node_id()
               })

      assert Repo.aggregate(NodeEvent, :count) == 0
    end

    test "refuses a user who is a member of another organization", %{scope: scope, other: other} do
      assert {:error, :subject_not_in_organization} =
               Overlay.enroll_node(scope, %{
                 name: "n1",
                 user_id: other.id,
                 head_node_id: head_node_id()
               })
    end

    test "refuses a case runtime in another organization", %{scope: scope, other: other} do
      run = agent_run(other)

      assert {:error, :subject_not_in_organization} =
               Overlay.enroll_node(scope, %{
                 name: "n1",
                 case_runtime_id: run.id,
                 head_node_id: head_node_id()
               })
    end

    test "accepts a case runtime in the scope's organization", %{scope: scope} do
      run = agent_run(scope)

      assert {:ok, node} =
               Overlay.enroll_node(scope, %{
                 name: "n1",
                 case_runtime_id: run.id,
                 head_node_id: head_node_id()
               })

      assert node.case_runtime_id == run.id
    end
  end

  # `nodes.head_node_id` is UNIQUE installation-wide. A literal shared by two
  # async test files is two sandboxed transactions queueing on one index entry
  # — a deadlock nobody can read off the failure — so every id here is minted.
  defp head_node_id, do: "hn-#{System.unique_integer([:positive])}"
end
