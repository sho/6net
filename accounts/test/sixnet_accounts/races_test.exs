defmodule SixnetAccounts.RacesTest do
  @moduledoc "What happens when two things really happen at once, on separate connections."

  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.EmailToken
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.RateLimit

  @moduletag :unboxed

  test "a link clicked several times at once gives one session and one account" do
    token = link!("ada@example.com")
    results = at_once(8, fn _n -> Accounts.sign_in_with_link(token, unique_caller()) end)

    assert Enum.count(results, &match?({:ok, _signed_in}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :invalid_link})) == 7
    assert Repo.aggregate(Session, :count) == 1
    assert Repo.aggregate(Account, :count) == 1
    assert Repo.aggregate(Org, :count) == 1
  end

  test "several links asked for at once leave one that works" do
    results =
      at_once(5, fn _n -> Accounts.request_link("ada@example.com", "home", unique_caller()) end)

    assert results == List.duplicate(:ok, 5)

    open = from(t in EmailToken, where: is_nil(t.used_at) and is_nil(t.cancelled_at))
    assert Repo.aggregate(EmailToken, :count) == 5
    assert Repo.aggregate(open, :count) == 1
  end

  test "a limit's last place is taken once" do
    results = at_once(12, fn _n -> RateLimit.hit(:sign_in_mail_to_address, "ada@example.com") end)
    assert Enum.count(results, &(&1 == :ok)) == 5
  end

  test "a network asked for twice at once is asked for once" do
    account = account!()
    orgs = at_once(6, fn _n -> request_network!(account) end)
    assert orgs |> Enum.map(& &1.id) |> Enum.uniq() |> length() == 1

    assert [%{kind: :put_network, seq: 1}, %{kind: :add_member, seq: 2}] =
             Repo.all(from(c in Command, order_by: c.seq))

    assert Repo.all(from(d in "network_days", select: d.used)) == [1]
  end

  test "the day's last network is given to one account" do
    budget = Application.fetch_env!(:sixnet_accounts, Orgs.NetworkBudget)

    Application.put_env(
      :sixnet_accounts,
      Orgs.NetworkBudget,
      Keyword.put(budget, :new_networks_per_day, 3)
    )

    on_exit(fn -> Application.put_env(:sixnet_accounts, Orgs.NetworkBudget, budget) end)

    accounts = for _n <- 1..6, do: account!()

    results =
      at_once(6, fn n ->
        Repo.transact(fn -> Orgs.request_network(Enum.at(accounts, n - 1)) end)
      end)

    assert Enum.count(results, &match?({:ok, _org}, &1)) == 3
    assert Enum.count(results, &(&1 == {:error, :no_networks_left_today})) == 3
    assert Repo.aggregate(Command, :count) == 6
  end

  test "commands written at once are numbered one after another" do
    {account, org} = networked!()
    at_once(10, fn _n -> remove!(org, account) end)
    assert Repo.all(from(c in Command, order_by: c.seq, select: c.seq)) == Enum.to_list(1..12)
  end

  test "several workers on one lane send each call once, in order" do
    {account, org} = networked!()
    for _n <- 1..3, do: remove!(org, account)
    for _n <- 1..3, do: add!(org, account)

    ControlStub.answer_with(fn _call ->
      Process.sleep(5)
      :ok
    end)

    results = at_once(5, fn _n -> Lanes.deliver(org.id) end)
    assert Enum.count(results, &(&1 == :done)) >= 1
    assert Enum.all?(results, &(&1 in [:done, :busy]))

    keys = for call <- ControlStub.full_calls(), do: call.key
    assert keys == Enum.uniq(keys)

    ids = for "cmd:" <> rest <- keys, do: hd(String.split(rest, ":"))
    in_order = Repo.all(from(c in Command, order_by: c.seq, select: c.id))
    assert Enum.dedup(ids) == in_order
    assert Repo.all(from(c in Command, distinct: true, select: c.state)) == [:delivered]
  end
end
