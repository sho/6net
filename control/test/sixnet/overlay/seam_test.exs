defmodule Sixnet.Overlay.SeamTest do
  @moduledoc """
  The contract S3 builds on: every module and function the enrollment slice
  calls into, and the vocabulary it moves an enrollment through.

  It is a ratchet, not a behaviour test. S3's minting, sweeping and exchange
  sit on top of S1's ledger writers and S2's head client, and neither of those
  is exercised end-to-end by anything S3 owns — so a rename or an arity change
  in either slice would land here as a `FunctionClauseError` inside a sweep at
  three in the morning rather than as a red test. Listing the seam makes it
  fail at the seam.

  Arities are the ones master §6 pins, not the ones a default argument happens
  to also export: `create_preauth_key/1` is the contract, and the `/0` its
  default generates is a convenience the plan does not promise.
  """

  use ExUnit.Case, async: true

  alias Sixnet.Ledger
  alias Sixnet.Ledger.Registry
  alias Sixnet.Ledger.Spec
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Enrollments
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Head
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.NodeSubject, as: Subject

  # {module, function, arity}. One list, because the point is that it reads as
  # a list of promises rather than as a page of assertions.
  @seam [
    # S1 — the only writer of `enrollments` and of `enrollment_material`.
    {Enrollments, :mint, 2},
    {Enrollments, :issue, 4},
    {Enrollments, :register, 3},
    {Enrollments, :exchange, 2},
    {Enrollments, :expire, 3},
    {Enrollments, :refuse, 3},
    {Enrollments, :compromise, 4},
    {Enrollments, :get_by_preauth_key_id, 2},
    {Enrollments, :store_material, 3},
    {Enrollments, :fetch_material, 2},
    {Enrollments, :sweep_material, 1},
    # S1 — the tenancy check every subject-taking door owes.
    {Subject, :in_organization, 2},
    # S1 — what a registration turns into.
    {Nodes, :enroll, 2},
    {Nodes, :issue_credential, 3},
    {Nodes, :issue_token, 3},
    {Nodes, :rebind_head, 3},
    {Nodes, :rotate_key, 4},
    # S1 — a bound node with no address has no name and no World, so every
    # registration grants one.
    {Grants, :grant, 3},
    # S1 — the lock every guarded frame in this slice takes before it re-reads.
    {Ledger, :lock_now, 4},
    # S2 — what a registration and an exchange hand back: the documents the
    # renderer has already stored. Neither of them renders anything itself.
    {Store, :latest_world, 1},
    {Store, :latest_config, 1},
    # S2 — the head's two synchronous callbacks.
    {EnrollmentFlow, :register, 1},
    {EnrollmentFlow, :rotate, 1},
    # S2 — Sixnet → head (master §6's pinned surface).
    {Head.Client, :create_preauth_key, 1},
    {Head.Client, :delete_preauth_key, 1},
    {Head.Client, :delete_node, 1},
    {Head.Client, :ping, 0}
  ]

  test "every module and function S3 calls exists at the arity it calls" do
    for {module, function, arity} <- @seam do
      assert Code.ensure_loaded?(module), "#{inspect(module)} does not exist"

      assert function_exported?(module, function, arity),
             "#{inspect(module)}.#{function}/#{arity} does not exist"
    end
  end

  test "S1 shipped the ledgers S3 appends through, and registered them" do
    keys = Registry.keys()

    for module <- [EnrollmentEvent, NodeEvent, NodeGrantEvent] do
      assert function_exported?(module, :ledger_spec, 0),
             "#{inspect(module)} has no ledger_spec/0"

      assert %Spec{} = module.ledger_spec()

      assert module.ledger_key() in keys,
             "#{inspect(module)}'s ledger is not registered"
    end

    assert :overlay_enrollments in keys
  end

  test "the enrollment ledger projects the row S3 reads back" do
    spec = EnrollmentEvent.ledger_spec()

    # S3's sweeper and exchange both read a state off the row rather than
    # folding the stream themselves, which is only sound while the row is a
    # projection the append writes.
    assert is_function(spec.projection, 3)
    assert spec |> Spec.subject_attrs(Ecto.UUID.generate()) |> Map.has_key?(:enrollment_id)
  end

  test "enrollment states are exactly the master's vocabulary, in order" do
    assert Ecto.Enum.values(Enrollment, :state) ==
             [:minting, :issued, :registered, :exchanged, :expired, :refused, :compromised]

    assert Enrollment.states() == Ecto.Enum.values(Enrollment, :state)
  end
end
