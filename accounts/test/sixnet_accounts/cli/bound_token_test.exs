defmodule SixnetAccounts.Cli.BoundTokenTest do
  @moduledoc """
  A CLI token left bound to a node that another account has now, when that
  account signs in from the device or removes it.
  """

  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.EnrolmentHold
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccounts.Cli.DeviceAuthorization
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Enrolment
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Orgs.Device

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    ada = account!("ada@example.com")
    bob = account!("bob@example.com")
    # The row here says the laptop is hers, and a token of his is bound to
    # it, the key that token asked for still out.
    laptop = device!(ada, enrollment_id: Ecto.UUID.generate())
    {_text, his} = cli_login!(bob)
    now = DateTime.utc_now()

    Repo.update_all(from(t in CliToken, where: t.id == ^his.id),
      set: [node_id: laptop.node_id, last_used_at: now]
    )

    Repo.insert!(%Enrolment{
      account_id: bob.id,
      cli_token_id: his.id,
      key: "his-key",
      attempt: 1,
      label: "laptop",
      started_at: DateTime.add(now, -60),
      minted_at: DateTime.add(now, -60),
      expires_at: DateTime.add(now, 540)
    })

    flush_mail()
    %{ada: ada, bob: bob, node: laptop.node_id, his: his, expires: laptop.sign_in_expires_at}
  end

  defp flush_mail do
    receive do
      {:email, _mail} -> flush_mail()
    after
      0 -> :ok
    end
  end

  defp approved!(account, node) do
    started = start_login!(%{"node_id" => node})
    {:ok, claimed} = DeviceAuth.claim(account, started.user_code)
    {:ok, _approved} = DeviceAuth.decide(session!(account), claimed.id, :approve)
    started
  end

  # What the control API says of the node when it is read: whose it is, that
  # there is none, or nothing.
  defp control_says(answer) do
    ControlStub.answer_with(fn
      %{method: "GET", path: "/networks/" <> rest} = call ->
        case {String.split(rest, "/"), answer} do
          {[_network, "nodes", node], {:owner, owner}} ->
            {200, ControlStub.node(node, owner.id, "fd06::1")}

          {[_network, "nodes", _node], :none} ->
            {404, %{error: "not_found"}}

          {[_network, "nodes", _node], :failure} ->
            {500, %{error: "internal"}}

          {[_network, "nodes", _node], :nothing} ->
            :no_answer

          _other ->
            ControlStub.success(call)
        end

      _call ->
        :ok
    end)
  end

  # Nothing of his was touched: his token works, his enrolling is not held,
  # and nobody was sent anything.
  defp his_untouched(%{his: his}) do
    assert Tokens.live?(his.id)
    assert Repo.all(EnrolmentHold) == []
    refute_receive {:email, _mail}, 50
  end

  describe "her login from the device" do
    test "ends it when the control API says the device is hers, and holds his enrolling and not hers",
         %{ada: ada, bob: bob, node: node, his: his} do
      control_says({:owner, ada})

      assert {:ok, %{access_token: text}} = poll(approved!(ada, node))
      assert {:ok, %CliToken{node_id: ^node}, _account} = Tokens.authenticate("Bearer " <> text)

      refute Tokens.live?(his.id)
      assert [%EnrolmentHold{account_id: held}] = Repo.all(EnrolmentHold)
      assert held == bob.id
      assert holds(ada) == []
    end

    # The row here is out of date: the device is his now, or nobody's. One
    # account does not end another's token on what this service last wrote.
    test "ends nothing when the control API says the device is not hers, and binds her token to none",
         %{ada: ada, bob: bob, node: node, expires: expires} = context do
      for answer <- [{:owner, bob}, :none] do
        control_says(answer)

        assert {:ok, %{access_token: text}} = poll(approved!(ada, node))
        assert {:ok, %CliToken{node_id: nil}, _account} = Tokens.authenticate("Bearer " <> text)

        his_untouched(context)
        # Her device's sign-in is not renewed by it.
        assert %Device{sign_in_expires_at: ^expires} = Repo.get!(Device, node)
      end
    end

    # The login waits, and does not wait for ever: it ends when the login
    # itself expires, as one nobody approved does.
    test "ends nothing while the control API cannot be asked, and stops when the login expires",
         %{ada: ada, node: node} = context do
      login = approved!(ada, node)
      waiting = Repo.one!(from(d in DeviceAuthorization, where: d.state == :approved))

      for answer <- [:nothing, :failure] do
        control_says(answer)
        # As if the CLI had waited its interval since the poll before.
        Repo.update_all(from(d in DeviceAuthorization, where: d.id == ^waiting.id),
          set: [last_polled_at: nil]
        )

        assert poll(login) == {:error, :authorization_pending}

        his_untouched(context)
        assert Tokens.list(ada) == []
        assert %DeviceAuthorization{state: :approved} = Repo.reload!(waiting)
      end

      Repo.update_all(from(d in DeviceAuthorization, where: d.id == ^waiting.id),
        set: [expires_at: DateTime.add(DateTime.utc_now(), -1)]
      )

      assert poll(login) == {:error, :expired_token}
      his_untouched(context)
      assert Tokens.list(ada) == []

      # And once it answers, a login made then is given its token.
      control_says({:owner, ada})
      assert {:ok, %{access_token: _text}} = poll(approved!(ada, node))
    end

    # A token bound to the device between the login's look at who has one
    # and its transaction, by an account whose row it therefore does not hold.
    test "that finds a token of an account whose row it does not hold gives none, and can be picked up again",
         %{ada: ada, node: node, his: his} do
      control_says({:owner, ada})
      started = approved!(ada, node)
      authorization = Repo.one!(from(d in DeviceAuthorization, where: d.state == :approved))

      taken =
        Repo.transact(fn ->
          {:ok, account} = Accounts.lock_active_to_write(ada.id)
          Tokens.issue(account, authorization, [])
        end)

      assert taken == {:error, :taken}
      assert Tokens.live?(his.id)
      assert Repo.all(EnrolmentHold) == []
      assert Tokens.list(ada) == []

      # The CLI's poll looks first, and holds his account's row with hers.
      assert {:ok, %{access_token: _text}} = poll(started)
      refute Tokens.live?(his.id)
    end
  end

  describe "her removing the device from the web" do
    test "ends her own token on it, and nothing of his", %{ada: ada, node: node} = context do
      # Hers is bound to another device of hers, and ends with that one.
      other = device!(ada, enrollment_id: Ecto.UUID.generate())
      {_text, hers} = cli_login!(ada)
      Repo.update_all(from(t in CliToken, where: t.id == ^hers.id), set: [node_id: other.node_id])
      flush_mail()

      assert {:ok, _lane} = Devices.remove(ada, node)
      his_untouched(context)
      assert Tokens.live?(hers.id)

      assert {:ok, _lane} = Devices.remove(ada, other.node_id)
      refute Tokens.live?(hers.id)
      his_untouched(context)
    end
  end
end
