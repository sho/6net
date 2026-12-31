defmodule SixnetAccounts.OrgsTest do
  # Not async: one test changes the day's limit on networks.
  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Share

  defp commands(org) do
    Repo.all(
      from(c in Command,
        where: c.lane == ^org.id and c.state != :cancelled,
        order_by: c.seq,
        select: {c.kind, c.account_id}
      )
    )
  end

  defp member!(org, account), do: membership!(org, account)

  describe "making one" do
    test "makes its network at once, with its owner in it" do
      ada = account!()
      assert {:ok, org} = Orgs.create(ada, "  Acme  ")
      assert %Org{name: "Acme", personal: false, network_requested_at: at} = org
      assert at
      assert org.slug =~ ~r/\Aacme-[a-z2-9]{5}\z/
      assert commands(org) == [put_network: nil, add_member: ada.id]

      assert [%Command{actor: %{"kind" => "user", "id" => id}, body: body}] =
               Repo.all(from(c in Command, where: c.lane == ^org.id and c.kind == :put_network))

      assert id == ada.id
      assert body == %{"name" => "Acme", "slug" => org.slug}
      assert Orgs.members(org) == [%{account_id: ada.id, label: ada.label, role: :owner}]
      assert Repo.all(from(d in "network_days", select: d.used)) == [1]
    end

    test "refuses a name that cannot go in a mail" do
      ada = account!()

      for name <- ["", "   ", "a/b", "a:b", "a\nb", "a\rb", "a\u0000b", "a\u200Eb", nil, %{}] do
        assert Orgs.create(ada, name) == {:error, :invalid_name}, inspect(name)
      end

      assert Orgs.create(ada, <<0xFF>>) == {:error, :invalid_name}
      assert Orgs.create(ada, String.duplicate("a", 65)) == {:error, :invalid_name}
      assert {:ok, _org} = Orgs.create(ada, String.duplicate("é", 64))
      # Sixty-four marks, but more code points than that.
      assert Orgs.create(ada, String.duplicate("e\u0301", 33)) == {:error, :invalid_name}
      assert Repo.aggregate(Command, :count) == 2
    end

    test "is limited to three owned, besides the personal one" do
      ada = account!()
      for n <- 1..3, do: assert({:ok, _org} = Orgs.create(ada, "Org #{n}"))
      assert Orgs.create(ada, "Org 4") == {:error, :too_many_orgs}

      # One that is closed no longer counts.
      [{org, :owner} | _rest] = ada |> Orgs.list() |> Enum.reject(&elem(&1, 0).personal)
      assert {:ok, _closed} = Orgs.close(ada, org.id)
      assert {:ok, _org} = Orgs.create(ada, "Org 4")
    end

    test "uses up one of the day's networks, and is refused when there are none" do
      was = Application.fetch_env!(:sixnet_accounts, Orgs.NetworkBudget)

      Application.put_env(
        :sixnet_accounts,
        Orgs.NetworkBudget,
        Keyword.put(was, :new_networks_per_day, 1)
      )

      on_exit(fn -> Application.put_env(:sixnet_accounts, Orgs.NetworkBudget, was) end)

      ada = account!()
      {{:ok, _org}, _log} = with_log(fn -> Orgs.create(ada, "Acme") end)
      assert Orgs.create(ada, "Beta") == {:error, :no_networks_left_today}
      assert Repo.aggregate(from(o in Org, where: not o.personal), :count) == 1
    end

    test "needs an active account" do
      ada = account!()
      state!(ada, :closing)
      assert Orgs.create(ada, "Acme") == {:error, :account_closed}
    end
  end

  describe "the personal organisation's name" do
    test "is the label, with a capital" do
      assert Orgs.personal_name("ada") == "Ada"
      assert Orgs.personal_name("a/b:c") == "A-b-c"
    end

    test "is cut by code points, after capitalising, so that the database takes it" do
      # ΐ is one code point, and three once capitalised.
      label = "ΐ" <> String.duplicate("a", 63)
      name = Orgs.personal_name(label)
      assert length(String.codepoints(name)) == 64
      assert String.starts_with?(name, String.upcase("ΐ"))

      email = "ΐ" <> String.duplicate("a", 62) <> "@example.com"
      account = account!(email)
      assert length(String.codepoints(Orgs.personal(account).name)) <= 64
    end
  end

  describe "an owner" do
    setup do
      bob = account!()
      ada = account!()
      {:ok, org} = Orgs.create(bob, "Acme")
      member!(org, ada)
      %{bob: bob, ada: ada, org: org}
    end

    test "renames it, which the control API is told", %{bob: bob, org: org} do
      assert {:ok, %Org{name: "Acme Two"}} = Orgs.rename(bob, org.id, "Acme Two")
      # The control API keeps the slug the network was made with.
      assert [%{body: body}] = latest(org, :put_network)
      assert body == %{"name" => "Acme Two"}
    end

    test "makes and unmakes owners, which the control API is not told", %{
      bob: bob,
      ada: ada,
      org: org
    } do
      before = commands(org)
      assert {:ok, _org} = Orgs.set_role(bob, org.id, ada.id, "owner")
      assert role(org, ada) == :owner
      assert {:ok, _org} = Orgs.set_role(ada, org.id, bob.id, "member")
      assert role(org, bob) == :member
      assert commands(org) == before
      assert Orgs.set_role(bob, org.id, ada.id, "member") == {:error, :not_owner}
      assert Orgs.set_role(ada, org.id, ada.id, "admin") == {:error, :invalid_role}
    end

    test "cannot unmake the last owner, or remove them", %{bob: bob, ada: ada, org: org} do
      assert Orgs.set_role(bob, org.id, bob.id, "member") == {:error, :last_owner}
      assert Orgs.remove_member(bob, org.id, bob.id) == {:error, :last_owner}
      assert Orgs.leave(bob, org.id) == {:error, :last_owner}
      assert role(org, bob) == :owner
      assert Orgs.remove_member(ada, org.id, bob.id) == {:error, :not_owner}
    end

    test "removes a member, whose shares there are withdrawn", %{bob: bob, ada: ada, org: org} do
      share = share!(org, ada)
      assert {:ok, _org} = Orgs.remove_member(bob, org.id, ada.id)
      assert role(org, ada) == nil
      assert List.last(commands(org)) == {:remove_member, ada.id}
      assert Repo.reload!(share).removed_at
      assert Orgs.remove_member(bob, org.id, ada.id) == {:error, :not_member}
      assert Orgs.for_member(ada, org.slug) == {:error, :not_found}
    end

    test "closes it, which ends its invitations, and members keep their place", %{
      bob: bob,
      ada: ada,
      org: org
    } do
      {:ok, _invite, token} = Invites.create(bob, org.id, nil)
      assert {:ok, %Org{closed_at: closed}} = Orgs.close(bob, org.id)
      assert closed
      assert List.last(commands(org)) == {:close_network, nil}
      assert role(org, ada) == :member
      assert Invites.list_open(org) == []
      assert Invites.accept(account!(), token, unique_caller()) == {:error, :org_closed}
      assert Orgs.rename(bob, org.id, "x") == {:error, :org_closed}
      assert Orgs.for_member(bob, org.slug) == {:error, :not_found}
    end

    test "by a slug with a NUL byte is of no organisation", %{bob: bob, org: org} do
      for slug <- [<<0>>, org.slug <> <<0>>, <<0>> <> org.slug],
          do: assert(Orgs.for_member(bob, slug) == {:error, :not_found})
    end

    test "of someone else's organisation is nobody there", %{org: org} do
      stranger = account!()
      assert Orgs.rename(stranger, org.id, "Mine") == {:error, :not_found}
      assert Orgs.close(stranger, org.id) == {:error, :not_found}
      assert Orgs.remove_member(stranger, org.id, stranger.id) == {:error, :not_found}
      assert Orgs.rename(stranger, "not-an-id", "Mine") == {:error, :not_found}
      assert Orgs.rename(stranger, Ecto.UUID.generate(), "Mine") == {:error, :not_found}
    end
  end

  describe "a member" do
    test "leaves, which the control API is told" do
      bob = account!()
      ada = account!()
      {:ok, org} = Orgs.create(bob, "Acme")
      member!(org, ada)
      assert {:ok, _org} = Orgs.leave(ada, org.id)
      assert List.last(commands(org)) == {:remove_member, ada.id}
      assert Orgs.leave(ada, org.id) == {:error, :not_member}
    end

    test "cannot leave one that does not exist" do
      ada = account!()
      assert Orgs.leave(ada, Ecto.UUID.generate()) == {:error, :not_found}
      assert Orgs.leave(ada, "not-an-id") == {:error, :not_found}
    end

    test "cannot leave, share or close a personal organisation" do
      ada = account!()
      org = Orgs.personal(ada)
      assert Orgs.leave(ada, org.id) == {:error, :personal}
      assert Orgs.close(ada, org.id) == {:error, :personal}
      assert Invites.create(ada, org.id, nil) == {:error, :personal}
      assert {:ok, _org} = Orgs.rename(ada, org.id, "Ada's")
      # Its network was never asked for, so nothing is sent.
      assert commands(org) == []
    end
  end

  test "lists open organisations, the personal one first" do
    ada = account!()
    {:ok, beta} = Orgs.create(ada, "Beta")
    {:ok, acme} = Orgs.create(ada, "Acme")
    {:ok, _closed} = Orgs.close(ada, beta.id)
    personal = Orgs.personal(ada)
    assert [{^personal, :owner}, {%{id: id}, :owner}] = Orgs.list(ada)
    assert id == acme.id
  end

  test "lists the devices that have an address in it" do
    ada = account!()
    org = Orgs.personal(ada)
    device = device!(ada, name: "laptop.ada")
    gone = device!(ada, removed_at: DateTime.utc_now())
    now = DateTime.utc_now()

    for d <- [device, gone] do
      Repo.insert_all("device_addresses", [
        %{
          node_id: Ecto.UUID.dump!(d.node_id),
          org_id: Ecto.UUID.dump!(org.id),
          address: "fd06::1",
          inserted_at: now,
          updated_at: now
        }
      ])
    end

    assert [%{node_id: node, name: "laptop.ada", owner: label}] = Orgs.devices(org)
    assert node == device.node_id and label == ada.label
  end

  defp role(org, account) do
    Repo.one(
      from(m in Membership,
        where: m.org_id == ^org.id and m.account_id == ^account.id and is_nil(m.ended_at),
        select: m.role
      )
    )
  end

  defp latest(org, kind) do
    Repo.all(
      from(c in Command,
        where: c.lane == ^org.id and c.kind == ^kind,
        order_by: [desc: c.seq],
        limit: 1
      )
    )
  end

  test "a rename sent after its network got another slug is taken, and the slug kept" do
    # As the control API does: a taken slug is refused at creation, and a
    # network's slug cannot be changed afterwards.
    ada = account!()
    {:ok, org} = Orgs.create(ada, "Acme")
    # Renamed before its creation was sent.
    assert {:ok, _org} = Orgs.rename(ada, org.id, "Acme Two")

    # Somebody else's network has the slug already.
    {:ok, made} = Agent.start_link(fn -> %{Ecto.UUID.generate() => org.slug} end)

    ControlStub.answer_with(fn call ->
      case {call.method, String.split(call.path, "/", trim: true)} do
        {"PUT", ["networks", id]} -> put_network(made, id, call.body["slug"])
        _other -> :ok
      end
    end)

    assert Lanes.deliver(org.id) == :done
    assert Commands.lane_status(org.id) == :empty

    slug = Repo.reload!(org).slug
    refute slug == org.slug
    assert Agent.get(made, &Map.get(&1, org.id)) == slug

    assert Repo.all(
             from(c in Command,
               where: c.lane == ^org.id,
               order_by: [c.seq, c.inserted_at],
               select: {c.kind, c.state}
             )
           ) == [
             put_network: :cancelled,
             put_network: :delivered,
             add_member: :delivered,
             put_network: :delivered
           ]
  end

  defp put_network(made, id, sent) do
    networks = Agent.get(made, & &1)

    case {networks[id], sent} do
      {nil, slug} when is_binary(slug) ->
        if slug in Map.values(networks) do
          {409, %{error: "invalid", fields: %{slug: ["has already been taken"]}}}
        else
          Agent.update(made, &Map.put(&1, id, slug))
          :ok
        end

      {nil, nil} ->
        {422, %{error: "invalid", fields: %{slug: ["can't be blank"]}}}

      {slug, sent} when sent not in [nil, slug] ->
        {409, %{error: "slug_fixed"}}

      {_slug, _same_or_none} ->
        :ok
    end
  end

  test "a share is withdrawn here when its owner leaves" do
    bob = account!()
    ada = account!()
    {:ok, org} = Orgs.create(bob, "Acme")
    member!(org, ada)
    share!(org, ada)
    {:ok, _org} = Orgs.leave(ada, org.id)
    assert [%Share{removed_at: removed}] = Repo.all(Share)
    assert removed
  end
end
