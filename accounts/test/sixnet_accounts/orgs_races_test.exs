defmodule SixnetAccounts.OrgsRacesTest do
  @moduledoc """
  Organisations when two things really happen at once, each on its own
  connection and committed.
  """

  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invite
  alias SixnetAccounts.Orgs.Invites

  @moduletag :unboxed

  defp live(org), do: from(m in Orgs.live(), where: m.org_id == ^org.id)
  defp owners(org), do: Repo.aggregate(from(m in live(org), where: m.role == :owner), :count)

  defp adds(org) do
    Repo.aggregate(
      from(c in Command,
        where: c.lane == ^org.id and c.kind == :add_member and c.state != :cancelled
      ),
      :count
    )
  end

  setup do
    bob = account!()
    {:ok, org} = Orgs.create(bob, "Acme")
    %{bob: bob, org: org}
  end

  test "one invitation accepted at once by its account: one membership, a success each time",
       %{bob: bob, org: org} do
    {:ok, _invite, token} = Invites.create(bob, org.id, "ada@example.com")
    ada = account!("ada@example.com")
    results = at_once(6, fn _n -> Invites.accept(ada, token, unique_caller()) end)

    assert Enum.count(results, &match?({:ok, :joined, _org}, &1)) == 1
    assert Enum.count(results, &match?({:ok, :already_member, _org}, &1)) == 5
    assert Repo.aggregate(live(org), :count) == 2
    assert adds(org) == 2
  end

  test "one link accepted at once by several accounts: one wins", %{bob: bob, org: org} do
    {:ok, _invite, token} = Invites.create(bob, org.id, nil)
    accounts = for _n <- 1..6, do: account!()

    results =
      at_once(6, fn n -> Invites.accept(Enum.at(accounts, n - 1), token, unique_caller()) end)

    assert Enum.count(results, &match?({:ok, :joined, _org}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :invite_used})) == 5
    assert Repo.aggregate(live(org), :count) == 2
  end

  test "an invitation revoked while it is accepted: whichever commits first decides", %{
    bob: bob,
    org: org
  } do
    for _round <- 1..5 do
      {:ok, invite, token} = Invites.create(bob, org.id, nil)
      ada = account!()

      [accepted, revoked] =
        at_once(2, fn
          1 -> Invites.accept(ada, token, unique_caller())
          2 -> Invites.revoke(bob, org.id, invite.id)
        end)

      invite = Repo.get!(Invite, invite.id)
      member? = Repo.exists?(from(m in live(org), where: m.account_id == ^ada.id))

      case {accepted, revoked} do
        {{:ok, :joined, _org}, {:error, :not_found}} ->
          assert member? and invite.accepted_at != nil and invite.revoked_at == nil

        {{:error, :invite_used}, {:ok, _org}} ->
          refute member?
          assert invite.revoked_at != nil and invite.accepted_at == nil
      end
    end
  end

  test "two owners who unmake each other at once leave one owner", %{bob: bob, org: org} do
    ada = account!()
    membership!(org, ada, role: :owner)

    results =
      at_once(2, fn
        1 -> Orgs.set_role(bob, org.id, ada.id, "member")
        2 -> Orgs.set_role(ada, org.id, bob.id, "member")
      end)

    assert Enum.count(results, &match?({:ok, _org}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :not_owner})) == 1
    assert owners(org) == 1
  end

  test "two owners who leave at once leave one owner", %{bob: bob, org: org} do
    ada = account!()
    membership!(org, ada, role: :owner)
    results = at_once(2, fn n -> Orgs.leave(Enum.at([bob, ada], n - 1), org.id) end)
    assert Enum.sort(Enum.map(results, &elem(&1, 0))) == [:error, :ok]
    assert {:error, :last_owner} in results
    assert owners(org) == 1
  end

  test "an owner who is removed while removing the other leaves one owner", %{
    bob: bob,
    org: org
  } do
    ada = account!()
    membership!(org, ada, role: :owner)

    results =
      at_once(2, fn
        1 -> Orgs.remove_member(bob, org.id, ada.id)
        2 -> Orgs.remove_member(ada, org.id, bob.id)
      end)

    assert Enum.count(results, &match?({:ok, _org}, &1)) == 1
    assert owners(org) == 1
  end

  test "organisations made at once by one account stop at its limit", %{bob: bob} do
    results = at_once(6, fn n -> Orgs.create(bob, "Org #{n}") end)
    # Acme, made in the setup, is one of the three.
    assert Enum.count(results, &match?({:ok, _org}, &1)) == 2
    assert Enum.count(results, &(&1 == {:error, :too_many_orgs})) == 4
  end

  test "an account deleted while it accepts an invitation is never left in it", %{
    bob: bob,
    org: org
  } do
    for _round <- 1..5 do
      {:ok, _invite, token} = Invites.create(bob, org.id, nil)
      ada = account!()

      [accepted, closed] =
        at_once(2, fn
          1 -> Invites.accept(ada, token, unique_caller())
          2 -> Closing.close(ada.id, :deleted)
        end)

      assert {:ok, _lanes} = closed
      assert match?({:ok, :joined, _org}, accepted) or accepted == {:error, :account_closed}
      assert %Account{state: :closing} = Repo.reload!(ada)
      refute Repo.exists?(from(m in live(org), where: m.account_id == ^ada.id))

      # An add that was written is cancelled, never sent, and nothing removes it.
      assert Repo.all(
               from(c in Command,
                 where: c.lane == ^org.id and c.account_id == ^ada.id,
                 select: {c.kind, c.state}
               )
             ) in [[], [add_member: :cancelled]]
    end
  end

  test "an account deleted while an owner removes it is removed once", %{bob: bob, org: org} do
    ada = account!()
    membership!(org, ada, role: :member)
    # As if its add had been delivered.
    Repo.transact(fn ->
      Orgs.lock(org.id)
      {:ok, SixnetAccounts.Control.Commands.add_member(org, ada, nil)}
    end)

    Repo.update_all(from(c in Command, where: c.account_id == ^ada.id), set: [state: :delivered])

    at_once(2, fn
      1 -> Orgs.remove_member(bob, org.id, ada.id)
      2 -> Closing.close(ada.id, :deleted)
    end)

    removals =
      Repo.aggregate(
        from(c in Command,
          where: c.lane == ^org.id and c.account_id == ^ada.id and c.kind == :remove_member
        ),
        :count
      )

    assert removals == 1
  end
end
