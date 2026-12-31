defmodule SixnetAccounts.ControlContractTest do
  @moduledoc """
  Runs the client and the lanes against a real control API. It is left out of
  `mix test`, because it needs one running and a tenant's credential for it:

      CONTRACT_CONTROL_URL=http://localhost:4000 \\
      CONTRACT_CONTROL_CREDENTIAL=sixnet_... \\
      mix test --only contract

  Use a throwaway installation: it makes a network, whose prefix is never given
  back. It fails if the credential's form changes, or an answer that the
  delivery table depends on.
  """

  use SixnetAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Cli.Absences
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.Direct
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.Reconcile
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Approval
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Inspection
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Policies

  @moduletag :contract

  setup do
    url = System.fetch_env!("CONTRACT_CONTROL_URL")
    credential = System.fetch_env!("CONTRACT_CONTROL_CREDENTIAL")
    ControlStub.configure(base_url: url, credential: credential, plug: nil)
    {account, org} = networked!()
    %{account: account, org: org}
  end

  defp newest(lane) do
    Repo.one(from(c in Command, where: c.lane == ^lane, order_by: [desc: c.seq], limit: 1))
  end

  test "a person's network is made, left, closed, and the person removed", %{
    account: account,
    org: org
  } do
    assert {:ok, _tenant} = Client.tenant_id()
    assert Lanes.deliver(org.id) == :done
    org = Repo.reload!(org)
    assert org.prefix =~ ~r{/80\z}

    assert %{tenant: :ok, networks_made: 1, networks_found: 1, unanswered: []} =
             Reconcile.report()

    remove!(org, account)
    assert Lanes.deliver(org.id) == :done
    assert newest(org.id).last_answer["status"] == 200

    # It is gone now, and that is no surprise.
    remove!(org, account)
    assert Lanes.deliver(org.id) == :done
    assert newest(org.id).last_answer == %{"status" => 404, "error" => "not_found"}

    command!(fn -> Commands.close_network(org, nil) end)
    assert Lanes.deliver(org.id) == :done

    state!(account, :closing)
    command!(fn -> Commands.remove_person(account.id, nil) end)
    assert Lanes.deliver(account.id) == :done
    refute State.paused?()

    # Nobody who was removed can come back under the same id.
    state!(Repo.reload!(account), :active)
    add!(org, account)
    capture_log(fn -> assert Lanes.deliver(org.id) == :paused end)
  end

  test "a lost answer is heard again, and the same key cannot mean another call", %{
    account: account,
    org: org
  } do
    assert Lanes.deliver(org.id) == :done
    [network, member] = Repo.all(from(c in Command, order_by: c.seq))
    Repo.update_all(from(c in Command, where: c.id == ^member.id), set: [state: :unanswered])
    assert Lanes.deliver(org.id) == :done

    key = "cmd:#{network.id}:0:network"
    call = %{method: :put, path: "/networks/#{org.id}", body: %{"name" => "Other"}, key: key}
    assert {:ok, %{status: 422, error: "idempotency_key_reused"}} = Client.call(call)
    assert account
  end

  test "a network says what was refused, what was done and what may be reached", %{
    account: account,
    org: org
  } do
    assert Lanes.deliver(org.id) == :done
    slug = Repo.reload!(org).slug

    assert {:ok, _org, _saved} = Policies.set(account, slug, ~s({"grants": []}))

    assert {:ok, _org, []} = Inspection.refusals(account, slug)
    assert {:ok, _org, %{events: events, older: nil}} = Inspection.activity(account, slug)
    saved = Enum.find(events, &(&1.what == {"network_policy_events", "policy_set"}))
    assert %{by: by, at: %DateTime{} = at, device: nil} = saved
    assert by == account.label

    # What was done at that time or later is not on the page before it.
    before = DateTime.to_iso8601(at)
    assert {:ok, _org, %{events: earlier}} = Inspection.activity(account, slug, before)
    assert earlier == Enum.filter(events, &DateTime.before?(&1.at, at))

    question = %{from: UUIDv7.generate(), to: UUIDv7.generate(), port: 22, proto: "tcp"}

    assert Inspection.check(account, slug, question) ==
             {:ok, %{allowed: false, why: :not_in_network}}
  end

  test "a network asks for approval, and stops asking", %{account: bob, org: personal} do
    assert Lanes.deliver(personal.id) == :done
    {:ok, org} = Orgs.create(bob, "Gate")
    assert Lanes.deliver(org.id) == :done
    slug = Repo.reload!(org).slug

    assert {:ok, _org, :owner, %{asks: false, waiting: [], removed: []}} =
             Approval.read(bob, slug)

    # Asked for twice, it is as it was.
    for asks? <- [true, true, false, false] do
      assert {:ok, _org} = Approval.put(bob, slug, asks?)

      assert {:ok, _org, :owner, %{asks: ^asks?, waiting: [], removed: []}} =
               Approval.read(bob, slug)
    end

    # A device that the control API has never had.
    unknown = device!(bob).node_id
    assert Approval.let_in(bob, slug, unknown, "") == {:error, :nothing_there}
    assert Approval.to_take_out(bob, slug, unknown) == {:error, :not_in}
    assert Approval.take_out(bob, slug, unknown, "") == {:error, :not_in}

    # Nor is it there to be taken out where that is asked for all the same.
    place = "/networks/#{org.id}/nodes/#{unknown}/place"
    call = %{method: :delete, path: place, body: %{"enrollment_id" => nil}}
    assert Direct.change(bob, "plc", call) == {:error, :nothing_there}
    refute State.paused?()
  end

  test "what a person keeps out is theirs alone to read", %{account: ada, org: personal} do
    assert Lanes.deliver(personal.id) == :done
    {bob, bobs} = networked!()
    assert Lanes.deliver(bobs.id) == :done
    path = "/people/#{ada.id}/absences"
    assert Direct.read(ada, path) == {:ok, %{"absences" => []}}
    assert Direct.read(bob, path) == :not_found

    # A device that the control API has never had.
    {:ok, org} = Orgs.create(ada, "Den")
    assert Lanes.deliver(org.id) == :done
    device = device!(ada, enrollment_id: UUIDv7.generate())
    addressed!(device, personal)
    slug = Repo.reload!(org).slug

    for change <- [&Absences.keep_out/4, &Absences.let_back/4],
        do:
          assert(
            change.(ada, device.node_id, slug, device.enrollment_id) == {:error, :nothing_there}
          )

    assert {:ok, %{orgs: [%{standing: :out}], elsewhere: 0}} = Absences.read(ada, device.node_id)
    refute State.paused?()
  end

  defp addressed!(device, org) do
    now = DateTime.utc_now()
    row = %{node_id: device.node_id, org_id: org.id, address: "fd06::1"}
    Repo.insert_all(DeviceAddress, [Map.merge(row, %{inserted_at: now, updated_at: now})])
  end

  test "a slug that is taken is replaced", %{org: org} do
    assert Lanes.deliver(org.id) == :done
    taken = Repo.reload!(org).slug
    {_bob, other} = networked!()
    Repo.update_all(from(o in Org, where: o.id == ^org.id), set: [slug: "moved-aside"])
    other = other |> Ecto.Changeset.change(slug: taken) |> Repo.update!()

    Repo.update_all(from(c in Command, where: c.lane == ^other.id and c.kind == :put_network),
      set: [body: %{"name" => other.name, "slug" => taken}]
    )

    assert Lanes.deliver(other.id) == :done
    assert Repo.reload!(other).slug != taken
    assert Repo.reload!(other).prefix
  end

  test "a share of a device it does not know is refused, and closing one needs nothing", %{
    account: account,
    org: org
  } do
    assert Lanes.deliver(org.id) == :done
    share = share!(org, account)
    command!(fn -> Commands.share_port(org, share, nil) end)
    assert Lanes.deliver(org.id) == :done
    assert newest(org.id).state == :refused
    command!(fn -> Commands.unshare_port(org, share, nil) end)
    assert Lanes.deliver(org.id) == :done
    assert newest(org.id).state == :delivered
  end

  test "a wrong secret and a cursor it never gave out are refused as expected", %{org: org} do
    assert {:ok, %{status: 410, error: "unknown_cursor"}} =
             Client.call(%{method: :get, path: "/events?after=999999999&limit=1"})

    {:ok, tenant} = Client.tenant_id()
    ControlStub.configure(credential: "sixnet_#{tenant}_wrong")
    capture_log(fn -> assert Lanes.deliver(org.id) == :paused end)
    assert State.get().paused_reason =~ "401"
  end
end
