defmodule SixnetAccounts.ClosingTest do
  @moduledoc "Every case of closing an account, from the design's section 3."

  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.Reconcile
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccounts.Orgs.Org

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    :ok
  end

  # An account whose personal network is in force there.
  defp settled!(email \\ unique_email()) do
    account = account!(email)
    org = request_network!(account)
    assert Lanes.deliver(org.id) == :done
    {account, Repo.reload!(org)}
  end

  defp shared!(owner, name \\ "Acme") do
    {:ok, org} = Orgs.create(owner, name)
    org
  end

  defp join!(org, account) do
    {:ok, _invite, token} = Invites.create(owner_of(org), org.id, nil)
    {:ok, :joined, _org} = Invites.accept(account, token, unique_caller())
    :ok
  end

  defp owner_of(org) do
    Repo.one!(
      from(a in Account,
        join: m in SixnetAccounts.Orgs.Membership,
        on: m.account_id == a.id and is_nil(m.ended_at),
        where: m.org_id == ^org.id and m.role == :owner,
        limit: 1
      )
    )
  end

  defp lane(id) do
    Repo.all(
      from(c in Command,
        where: c.lane == ^id,
        order_by: [c.seq, c.inserted_at],
        select: {c.kind, c.state}
      )
    )
  end

  defp unfinished(id),
    do: for({kind, state} <- lane(id), state in Command.unfinished(), do: kind)

  # Delivers every lane until nothing is left to do now, as the jobs would.
  defp deliver_all(tries \\ 20) do
    Repo.update_all(from(c in Command, where: c.state in ^Command.unfinished()),
      set: [next_attempt_at: nil]
    )

    lanes =
      Repo.all(
        from(c in Command,
          where: c.state in ^Command.unfinished(),
          distinct: true,
          select: c.lane
        )
      )

    results = for lane <- lanes, do: Lanes.deliver(lane)

    cond do
      lanes == [] -> :ok
      tries == 0 -> flunk("still not delivered: #{inspect(results)}")
      true -> deliver_all(tries - 1)
    end
  end

  defp close!(account, reason \\ :deleted) do
    assert {:ok, lanes} = Closing.close(account.id, reason)
    lanes
  end

  describe "before the first device" do
    test "only the person's removal is sent, and not found is success; the address can sign up again" do
      ada = account!("ada@example.com")
      personal = Orgs.personal(ada)
      ControlStub.full_calls()

      assert close!(ada) == [ada.id]
      assert lane(personal.id) == []
      assert [{:remove_person, :queued}] = lane(ada.id)
      assert Repo.reload!(personal).closed_at

      ControlStub.answer_in_turn([{404, %{error: "not_found"}}])
      assert Lanes.deliver(ada.id) == :done
      assert ControlStub.calls() == [{"DELETE", "/people/#{ada.id}"}]

      assert %Account{state: :closed, email: nil, label: nil, close_reason: :deleted} =
               Repo.reload!(ada)

      again = account!("ada@example.com")
      refute again.id == ada.id
      refute Orgs.personal(again).id == personal.id
    end
  end

  describe "with a device's network" do
    test "the membership goes, then the network, then the person" do
      {ada, personal} = settled!()
      ControlStub.full_calls()

      lanes = close!(ada)
      assert Enum.sort(lanes) == Enum.sort([personal.id, ada.id])
      assert unfinished(personal.id) == [:remove_member, :close_network]

      # The person waits for every lane that names them.
      ControlStub.expect_silence()
      assert {:later, _seconds} = Lanes.deliver(ada.id)

      ControlStub.answer_with(fn _call -> :ok end)
      deliver_all()

      assert ControlStub.calls() == [
               {"DELETE", "/networks/#{personal.id}/members/#{ada.id}"},
               {"PUT", "/networks/#{personal.id}/closure"},
               {"DELETE", "/people/#{ada.id}"}
             ]

      assert Repo.reload!(ada).state == :closed
      refute State.paused?()
    end

    test "nothing can be added once it has begun, and every session ends" do
      {ada, _personal} = settled!()
      bob = account!()
      acme = shared!(bob)
      {:ok, _invite, token} = Invites.create(bob, acme.id, nil)
      close!(ada)

      assert Repo.all(from(s in Session, where: s.account_id == ^ada.id and is_nil(s.revoked_at))) ==
               []

      assert Accounts.sessions(ada) == []
      assert Orgs.create(ada, "Mine") == {:error, :account_closed}
      assert Invites.accept(ada, token, unique_caller()) == {:error, :account_closed}
      assert Repo.transact(fn -> Orgs.request_network(ada) end) == {:error, :account_closed}
      assert Closing.close(ada.id, :deleted) == {:error, :account_closed}

      assert Accounts.sign_in_with_link(link!(ada.email), unique_caller()) ==
               {:error, :account_closed}
    end
  end

  describe "shared organisations" do
    test "of which it is the only owner, with other members, stop a deletion" do
      ada = account!()
      bob = account!()
      acme = shared!(ada)
      join!(acme, bob)
      deliver_all()
      before = Repo.all(from(c in Command, order_by: c.id))

      assert Closing.close(ada.id, :deleted) == {:error, {:sole_owner, [Repo.reload!(acme)]}}
      assert Closing.blockers(ada) == [Repo.reload!(acme)]
      assert Repo.reload!(ada).state == :active
      assert Repo.all(from(c in Command, order_by: c.id)) == before

      # Made somebody else an owner, it goes.
      {:ok, _org} = Orgs.set_role(ada, acme.id, bob.id, "owner")
      assert Closing.blockers(ada) == []
      close!(ada)
      assert Repo.reload!(acme).closed_at == nil
      assert List.last(unfinished(acme.id)) == :remove_member
    end

    test "that it shares as a member, or with another owner, only lose it" do
      ada = account!()
      bob = account!()
      acme = shared!(bob)
      beta = shared!(bob, "Beta")
      join!(acme, ada)
      join!(beta, ada)
      {:ok, _org} = Orgs.set_role(bob, beta.id, ada.id, "owner")
      deliver_all()

      close!(ada)

      for org <- [acme, beta] do
        assert Repo.reload!(org).closed_at == nil
        assert unfinished(org.id) == [:remove_member]
      end

      deliver_all()
      assert Repo.reload!(ada).state == :closed

      assert [{_beta, :owner}, {_acme, :owner}, {_personal, :owner}] =
               Orgs.list(bob) |> Enum.reverse()
    end

    test "that it is alone in are closed" do
      ada = account!()
      acme = shared!(ada)
      deliver_all()
      close!(ada)
      assert Repo.reload!(acme).closed_at
      assert unfinished(acme.id) == [:remove_member, :close_network]
      deliver_all()
      assert Repo.reload!(ada).state == :closed
    end

    test "that were closed already still lose it by name" do
      ada = account!()
      bob = account!()
      beta = shared!(bob, "Beta")
      join!(beta, ada)
      {:ok, _org} = Orgs.close(bob, beta.id)
      deliver_all()
      ControlStub.full_calls()

      close!(ada)
      assert unfinished(beta.id) == [:remove_member]
      deliver_all()

      assert {"DELETE", "/networks/#{beta.id}/members/#{ada.id}"} in ControlStub.calls()
      refute State.paused?()
    end

    test "are closed by a disabling, which keeps the address" do
      ada = account!("ada@example.com")
      bob = account!()
      acme = shared!(ada)
      join!(acme, bob)
      deliver_all()

      lanes = close!(ada, :disabled)
      assert acme.id in lanes
      assert Repo.reload!(acme).closed_at
      assert unfinished(acme.id) == [:remove_member, :close_network]
      # The other member keeps their place in it, as in the control API.
      assert [{_personal, :owner}] = Orgs.list(bob)
      deliver_all()

      assert %Account{state: :closed, email: "ada@example.com", close_reason: :disabled} =
               Repo.reload!(ada)

      assert Accounts.sign_in_with_link(link!("ada@example.com"), unique_caller()) ==
               {:error, :account_closed}

      # A disabling is the operator's, and names no person as its actor.
      assert [nil] =
               Repo.all(
                 from(c in Command,
                   where: c.lane == ^acme.id and c.kind == :close_network,
                   select: c.actor
                 )
               )
    end
  end

  describe "commands that have not taken effect" do
    test "an add never sent is cancelled, and nothing removes what it never added" do
      ada = account!()
      bob = account!()
      acme = shared!(bob)
      deliver_all()
      join!(acme, ada)

      close!(ada)
      assert lane(acme.id) |> Enum.take(-1) == [{:add_member, :cancelled}]
      assert unfinished(acme.id) == []
      deliver_all()
      assert Repo.reload!(ada).state == :closed
    end

    test "a network never made is neither made nor closed" do
      ada = account!()
      personal = request_network!(ada)
      close!(ada)
      assert lane(personal.id) == [put_network: :cancelled, add_member: :cancelled]
      ControlStub.answer_in_turn([{404, %{error: "not_found"}}])
      assert Lanes.deliver(ada.id) == :done
      assert Repo.reload!(ada).state == :closed
    end

    test "an add with no answer is sent again until it has one, and the person waits for it" do
      ada = account!()
      bob = account!()
      acme = shared!(bob)
      deliver_all()
      join!(acme, ada)
      ControlStub.answer_in_turn([:no_answer])
      assert {:later, _seconds} = Lanes.deliver(acme.id)
      assert unfinished(acme.id) == [:add_member]

      close!(ada)
      assert unfinished(acme.id) == [:add_member, :remove_member]
      ControlStub.expect_silence()
      assert {:later, _seconds} = Lanes.deliver(ada.id)

      ControlStub.answer_with(fn _call -> :ok end)
      deliver_all()
      calls = ControlStub.calls()

      member = "/networks/#{acme.id}/members/#{ada.id}"

      # The lost one first, then again, and only then the removals.
      assert calls |> Enum.filter(&(elem(&1, 1) in [member, "/people/#{ada.id}"])) |> Enum.dedup() ==
               [
                 {"PUT", "/people/#{ada.id}"},
                 {"PUT", member},
                 {"DELETE", member},
                 {"DELETE", "/people/#{ada.id}"}
               ]
    end

    test "a removal already on its way is not asked for twice" do
      ada = account!()
      bob = account!()
      acme = shared!(bob)
      join!(acme, ada)
      deliver_all()
      {:ok, _org} = Orgs.remove_member(bob, acme.id, ada.id)
      close!(ada)
      assert unfinished(acme.id) == [:remove_member]
    end
  end

  test "a closing that a reconciliation interrupts still finishes" do
    ada = account!()
    {bob, _personal} = settled!()
    acme = shared!(bob)
    join!(acme, ada)
    deliver_all()
    close!(ada)
    # Never sent to the control API at all.
    lonely = account!()
    close!(lonely)

    capture_log(fn -> State.pause("restored") end)
    capture_log(fn -> assert {:ok, _written} = Reconcile.run(ControlStub.tenant_id()) end)
    assert unfinished(acme.id) |> Enum.take(1) == [:remove_member]
    assert unfinished(ada.id) == [:remove_person]

    # A reconciliation's removals take "not found" for gone.
    ControlStub.answer_with(fn
      %{method: "DELETE"} -> {404, %{error: "not_found"}}
      _other -> :ok
    end)

    deliver_all()
    assert Repo.reload!(ada).state == :closed
    assert Repo.reload!(lonely).state == :closed
    refute State.paused?()
  end

  test "an operator is told which organisations are still to finish" do
    {ada, personal} = settled!()
    close!(ada)
    assert [%Org{id: id}] = Closing.unfinished(ada.id)
    assert id == personal.id
    deliver_all()
    assert Closing.unfinished(ada.id) == []
  end

  test "a removal that the control API never heard of pauses nothing" do
    {ada, _personal} = settled!()
    close!(ada)
    log = capture_log(fn -> deliver_all() end)
    refute log =~ "ALARM"
    assert Commands.named_in_a_lane?(ada.id) == false
  end
end
