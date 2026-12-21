defmodule SixnetAccounts.Control.HandlesTest do
  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control
  alias SixnetAccounts.Control.Handles
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.ControlStub
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccounts.Orgs.Membership

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    :ok
  end

  test "syncs handles once per active member of an open networked org and skips unnetworked/ended/closed orgs and closed accounts" do
    alice = account!("alice@example.com")
    bob = account!("bob@example.com")
    charlie = account!("charlie@example.com")
    dana = account!("dana@example.com")
    eve = account!("eve@example.com")
    _unnetworked = account!("unnetworked@example.com")

    {:ok, org1} = Orgs.create(alice, "Alpha")
    {:ok, org2} = Orgs.create(alice, "Beta")
    {:ok, closed_org} = Orgs.create(dana, "ClosedOrg")
    Control.deliver([org1.id, org2.id, closed_org.id])

    {:ok, _inv, tok1} = Invites.create(alice, org1.id, bob.email)
    {:ok, :joined, _org} = Invites.accept(bob, tok1, "127.0.0.1")

    {:ok, _inv, tok2} = Invites.create(alice, org2.id, bob.email)
    {:ok, :joined, _org} = Invites.accept(bob, tok2, "127.0.0.1")

    {:ok, _inv, tok3} = Invites.create(alice, org1.id, charlie.email)
    {:ok, :joined, _org} = Invites.accept(charlie, tok3, "127.0.0.1")

    {:ok, _inv, tok4} = Invites.create(alice, org1.id, eve.email)
    {:ok, :joined, _org} = Invites.accept(eve, tok4, "127.0.0.1")
    Control.deliver([org1.id, org2.id])

    # Close Dana's only networked org (memberships stay intact when an org closes)
    {:ok, _closed} = Orgs.close(dana, closed_org.id)
    Control.deliver([closed_org.id])

    # Mark Eve's account closed while her membership row is still open
    Repo.update_all(
      from(a in Account, where: a.id == ^eve.id),
      set: [state: :closed, closed_at: DateTime.utc_now()]
    )

    # End Charlie's only membership
    Repo.update_all(
      from(m in Membership, where: m.account_id == ^charlie.id and m.org_id == ^org1.id),
      set: [ended_at: DateTime.utc_now()]
    )

    # Drain setup calls
    _ = ControlStub.full_calls()

    # Dry run counts only Alice and Bob, makes zero HTTP calls
    assert {:ok, %{dry_run: true, total: 2, synced: 0, failed: []}} =
             Handles.sync_all(dry_run: true)

    assert ControlStub.full_calls() == []

    # Real run sends one PUT /people/:id per eligible account with handle: email
    assert {:ok, %{dry_run: false, total: 2, synced: 2, failed: []}} = Handles.sync_all()

    calls = ControlStub.full_calls()
    assert length(calls) == 2

    by_path = Map.new(calls, &{&1.path, &1})
    assert by_path["/people/#{alice.id}"].method == "PUT"

    assert by_path["/people/#{alice.id}"].body == %{
             "label" => alice.label,
             "handle" => alice.email
           }

    assert String.starts_with?(by_path["/people/#{alice.id}"].key, "handle:#{alice.id}:")

    assert by_path["/people/#{bob.id}"].method == "PUT"
    assert by_path["/people/#{bob.id}"].body == %{"label" => bob.label, "handle" => bob.email}

    # Re-running uses the exact same deterministic idempotency keys
    assert {:ok, %{dry_run: false, total: 2, synced: 2, failed: []}} = Handles.sync_all()
    second_by_path = Map.new(ControlStub.full_calls(), &{&1.path, &1})
    assert second_by_path["/people/#{alice.id}"].key == by_path["/people/#{alice.id}"].key
  end

  test "refuses when control is paused and reports partial failures cleanly" do
    alice = account!("pause-alice@example.com")
    bob = account!("pause-bob@example.com")

    {:ok, org} = Orgs.create(alice, "Gamma")
    {:ok, _inv, tok} = Invites.create(alice, org.id, bob.email)
    {:ok, :joined, _org} = Invites.accept(bob, tok, "127.0.0.1")
    Control.deliver([org.id])
    _ = ControlStub.full_calls()

    State.pause("maintenance")
    assert {:error, {:paused, "maintenance"}} = Handles.sync_all()
    assert ControlStub.full_calls() == []

    # Resume and fail one account while letting the other succeed
    Repo.update_all(from(s in State, where: s.id == 1), set: [paused_at: nil, paused_reason: nil])

    ControlStub.answer_with(fn
      %{method: "PUT", path: "/people/" <> id} when id == bob.id ->
        {500, %{"error" => "boom"}}

      _other ->
        :ok
    end)

    assert {:ok, %{dry_run: false, total: 2, synced: 1, failed: [failure]}} = Handles.sync_all()
    assert failure.account_id == bob.id
    assert failure.reason == {:status, 500, "boom"}
  end
end
