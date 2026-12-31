defmodule SixnetAccountsWeb.AcceptDevicesTest do
  @moduledoc """
  The answer to a join from the CLI, where it asked how each of the person's
  devices stands in the organisation: what is said, what is read for it, and
  that the join stands whatever comes of that.
  """

  use SixnetAccountsWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Control
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invites

  @unreadable [
    :no_answer,
    {404, %{error: "not_found"}},
    {403, %{error: "read_only"}},
    {500, %{error: "unavailable"}},
    {200, %{}},
    {:text, 200, "<html></html>"}
  ]

  # Bob owns Acme and has a device. Ada has a laptop, where she is signed in to
  # the CLI, and a phone.
  setup do
    [bob, ada] = [account!(), account!()]
    {:ok, acme} = Orgs.create(bob, "Acme")
    control(%{})
    :in_force = Control.deliver([acme.id])
    laptop = joined!(ada, "laptop", 0)
    phone = joined!(ada, "phone", 1)
    {text, token} = cli_login!(ada)
    token |> Ecto.Changeset.change(node_id: laptop.node_id) |> Repo.update!()

    %{
      acme: Repo.reload!(acme),
      bob: bob,
      ada: ada,
      text: text,
      laptop: laptop,
      phone: phone,
      bobs: joined!(bob, "bobs", 2)
    }
  end

  defp joined!(account, name, order) do
    id = UUIDv7.generate()
    at = DateTime.add(~U[2026-12-01 00:00:00.000000Z], order)
    device!(account, node_id: id, name: name, enrollment_id: claim(id), first_seen_at: at)
  end

  defp claim(id), do: ControlStub.claim_of(id)

  # Answers each path as given, with what a function returns where it is one, and
  # any other call as usual.
  defp control(answers) do
    ControlStub.answer_with(fn %{path: path} ->
      case answers[path] do
        fun when is_function(fun) -> fun.()
        answer -> answer || :ok
      end
    end)

    ControlStub.calls()
    :ok
  end

  defp nodes_path(ctx), do: "/networks/#{ctx.acme.id}/nodes"
  defp list_path(ctx, list), do: "/networks/#{ctx.acme.id}/#{list}"
  defp absences_path(ctx), do: "/people/#{ctx.ada.id}/absences"

  defp nodes(rows), do: {200, %{nodes: rows}}

  defp row(device, fields \\ %{}),
    do: ControlStub.node(device.node_id, device.account_id, "fd06::a", fields)

  defp on(list, devices) do
    rows =
      for device <- devices do
        %{
          node_id: device.node_id,
          name: device.name,
          owner: %{kind: "user", id: device.account_id, name: nil},
          enrollment_id: device.enrollment_id
        }
      end

    {200, %{list => rows}}
  end

  defp kept_out(ctx, devices) do
    rows = for device <- devices, do: %{network_id: ctx.acme.id, node_id: device.node_id}
    {200, %{absences: rows}}
  end

  defp accept(ctx, params \\ %{"with_devices" => true}) do
    {:ok, _invite, invite} = Invites.create(ctx.bob, ctx.acme.id, nil)

    build_conn()
    |> put_req_header("authorization", "Bearer " <> ctx.text)
    |> post("/cli/v1/invites/accept", Map.put(params, "token", invite))
    |> json_response(200)
  end

  defp leave!(ctx) do
    {:ok, _org} = Orgs.leave(ctx.ada, ctx.acme.id)
    :in_force = Control.deliver([ctx.acme.id])
  end

  defp states(answer), do: Enum.map(answer["devices"], &{&1["name"], &1["state"]})
  defp reads, do: for({"GET", path} <- ControlStub.calls(), do: path)
  defp member?(ctx), do: match?({:ok, _org, :member}, Orgs.for_member(ctx.ada, ctx.acme.slug))

  describe "where it is not asked for" do
    test "nothing is read, and the answer has no devices", ctx do
      control(%{nodes_path(ctx) => nodes([row(ctx.laptop)])})
      org = %{"id" => ctx.acme.id, "slug" => ctx.acme.slug, "name" => "Acme"}

      assert accept(ctx, %{}) == %{"result" => "joined", "in_force" => true, "org" => org}
      assert reads() == []
    end

    test "nor is it asked for by anything but true", ctx do
      for said <- [false, nil, "true", 1, %{}] do
        refute is_map_key(accept(ctx, %{"with_devices" => said}), "devices")
        leave!(ctx)
      end

      assert reads() == []
    end

    test "nor for somebody who is a member already", ctx do
      control(%{absences_path(ctx) => kept_out(ctx, [ctx.phone])})
      accept(ctx, %{})
      answer = accept(ctx)
      assert answer["result"] == "already_member"
      refute is_map_key(answer, "devices")
      assert reads() == []
    end
  end

  describe "a join that asks" do
    test "is told of each device, the first seen first, and of nobody else's", ctx do
      control(%{
        nodes_path(ctx) => nodes([row(ctx.bobs), row(ctx.phone), row(ctx.laptop)]),
        list_path(ctx, "removed") => on(:removed, [ctx.bobs]),
        list_path(ctx, "waiting") => on(:waiting, [ctx.bobs])
      })

      answer = accept(ctx)
      assert %{"result" => "joined", "in_force" => true, "org" => %{"name" => "Acme"}} = answer

      assert answer["devices"] == [
               %{
                 "node_id" => ctx.laptop.node_id,
                 "name" => "laptop",
                 "this_device" => true,
                 "state" => "in"
               },
               %{
                 "node_id" => ctx.phone.node_id,
                 "name" => "phone",
                 "this_device" => false,
                 "state" => "in"
               }
             ]

      # In her name, and only to read.
      asked = for %{method: "GET"} = call <- ControlStub.full_calls(), do: call
      assert length(asked) == 4
      for call <- asked, do: assert({call.actor.id, call.role} == {ctx.ada.id, "read"})
    end

    test "is told each state, and the first of those that hold", ctx do
      %{laptop: laptop, phone: phone} = ctx
      everywhere = [laptop, phone]

      lists = %{
        list_path(ctx, "removed") => on(:removed, everywhere),
        list_path(ctx, "waiting") => on(:waiting, everywhere)
      }

      for {answers, state} <- [
            {%{
               absences_path(ctx) => kept_out(ctx, [phone]),
               nodes_path(ctx) => nodes([row(laptop), row(phone)])
             }, "kept_out"},
            {%{nodes_path(ctx) => nodes([row(laptop), row(phone, %{"claim_lapsed" => true})])},
             "expired"},
            {%{nodes_path(ctx) => nodes([row(laptop)])}, "taken_out"},
            {%{
               nodes_path(ctx) => nodes([row(laptop)]),
               list_path(ctx, "removed") => on(:removed, [])
             }, "waiting"}
          ] do
        control(Map.merge(lists, answers))
        assert states(accept(ctx)) == [{"laptop", "in"}, {"phone", state}]
        assert length(reads()) == 4
        leave!(ctx)
      end
    end

    test "is not told of what they keep out of another organisation", ctx do
      elsewhere = %{network_id: UUIDv7.generate(), node_id: ctx.phone.node_id}

      control(%{
        absences_path(ctx) => {200, %{absences: [elsewhere]}},
        nodes_path(ctx) => nodes([row(ctx.laptop), row(ctx.phone)])
      })

      assert states(accept(ctx)) == [{"laptop", "in"}, {"phone", "in"}]
    end

    test "is told of a device with no name, and not of one that is being removed", ctx do
      ctx.laptop |> Ecto.Changeset.change(name: nil) |> Repo.update!()
      {:ok, _lane} = Devices.remove(ctx.ada, ctx.phone.node_id)
      control(%{nodes_path(ctx) => nodes([row(ctx.laptop), row(ctx.phone)])})
      assert states(accept(ctx)) == [{nil, "in"}]
    end

    test "has an empty list for a person with no device, for whom nothing is read", ctx do
      eve = account!()
      {text, _token} = cli_login!(eve)
      control(%{})
      assert accept(%{ctx | text: text})["devices"] == []
      assert reads() == []
    end
  end

  describe "a device whose place is not made yet" do
    test "is looked for again, until no device is on its way", ctx do
      {:ok, asked} = Agent.start_link(fn -> 0 end)

      answer = fn ->
        case Agent.get_and_update(asked, &{&1, &1 + 1}) do
          0 -> nodes([])
          1 -> {500, %{error: "unavailable"}}
          _later -> nodes([row(ctx.laptop)])
        end
      end

      control(%{
        nodes_path(ctx) => answer,
        list_path(ctx, "waiting") => on(:waiting, [ctx.phone])
      })

      assert states(accept(ctx)) == [{"laptop", "in"}, {"phone", "waiting"}]
      assert Agent.get(asked, & &1) == 3
      assert length(reads()) == 6
    end

    test "is told as the last reading has it, and so are the others", ctx do
      {:ok, asked} = Agent.start_link(fn -> 0 end)

      control(%{
        nodes_path(ctx) => fn ->
          if Agent.get_and_update(asked, &{&1, &1 + 1}) == 0,
            do: nodes([row(ctx.laptop)]),
            else: nodes([row(ctx.laptop, %{"claim_lapsed" => true}), row(ctx.phone)])
        end
      })

      assert states(accept(ctx)) == [{"laptop", "expired"}, {"phone", "in"}]
    end

    test "is looked for four times at most, whatever the number of devices", ctx do
      assert states(accept(ctx)) == [{"laptop", "not_yet"}, {"phone", "not_yet"}]
      of_two = Enum.sort(reads())
      leave!(ctx)
      for n <- 1..60, do: joined!(ctx.ada, "more-#{n}", 10 + n)
      ControlStub.calls()

      told = states(accept(ctx))
      assert length(told) == 62
      assert Enum.all?(told, &match?({_name, "not_yet"}, &1))
      assert Enum.sort(reads()) == of_two

      assert of_two ==
               Enum.sort([
                 absences_path(ctx),
                 list_path(ctx, "removed"),
                 list_path(ctx, "waiting") | List.duplicate(nodes_path(ctx), 4)
               ])
    end
  end

  describe "where the control API does not say" do
    test "what they keep out, every device is unknown", ctx do
      in_both = nodes([row(ctx.laptop), row(ctx.phone)])

      for unreadable <- [{200, %{absences: [%{node_id: "x"}]}} | @unreadable] do
        control(%{absences_path(ctx) => unreadable, nodes_path(ctx) => in_both})
        joined_with!(ctx, [{"laptop", "unknown"}, {"phone", "unknown"}])
      end
    end

    test "which nodes are there, only what they keep out is told", ctx do
      for unreadable <- [{200, %{nodes: [row(ctx.laptop), %{}]}} | @unreadable] do
        control(%{
          absences_path(ctx) => kept_out(ctx, [ctx.phone]),
          nodes_path(ctx) => unreadable,
          list_path(ctx, "removed") => on(:removed, [ctx.laptop])
        })

        joined_with!(ctx, [{"laptop", "unknown"}, {"phone", "kept_out"}])
        assert length(reads()) == 4
      end
    end

    test "which were taken out or wait, one that is not in is unknown", ctx do
      for list <- ["removed", "waiting"], unreadable <- @unreadable do
        control(%{
          nodes_path(ctx) => nodes([row(ctx.laptop)]),
          list_path(ctx, list) => unreadable
        })

        joined_with!(ctx, [{"laptop", "in"}, {"phone", "unknown"}])
      end
    end

    test "whose a listed device is, or its address, it is unknown", ctx do
      for fields <- [
            %{"owner" => %{"kind" => "user", "id" => ctx.bob.id}},
            %{"owner" => %{"kind" => "machine", "id" => ctx.ada.id}},
            %{"owner" => nil},
            %{"address" => nil}
          ] do
        control(%{nodes_path(ctx) => nodes([row(ctx.laptop), row(ctx.phone, fields)])})
        joined_with!(ctx, [{"laptop", "in"}, {"phone", "unknown"}])
      end
    end

    test "of a list that has her device as somebody else's, it is not on that list", ctx do
      bobs = %{ctx.phone | account_id: ctx.bob.id}
      in_place = %{nodes_path(ctx) => nodes([row(ctx.laptop)])}

      for {lists, state} <- [
            {%{"removed" => on(:removed, [bobs]), "waiting" => on(:waiting, [ctx.phone])},
             "waiting"},
            {%{"waiting" => on(:waiting, [bobs])}, "not_yet"}
          ] do
        lists = Map.new(lists, fn {list, answer} -> {list_path(ctx, list), answer} end)
        control(Map.merge(in_place, lists))
        joined_with!(ctx, [{"laptop", "in"}, {"phone", state}])
      end
    end

    # Joins, is told this, and leaves.
    defp joined_with!(ctx, told) do
      answer = accept(ctx)
      assert %{"result" => "joined", "in_force" => true} = answer
      assert states(answer) == told
      assert member?(ctx)
      leave!(ctx)
    end
  end

  test "before the control API has the membership, only what they keep out is read and told",
       ctx do
    member = "/networks/#{ctx.acme.id}/members/#{ctx.ada.id}"

    control(%{
      member => {503, %{error: "retry"}},
      absences_path(ctx) => kept_out(ctx, [ctx.phone]),
      nodes_path(ctx) => nodes([row(ctx.laptop)])
    })

    answer = accept(ctx)
    assert %{"result" => "joined", "in_force" => false} = answer
    assert states(answer) == [{"laptop", "unknown"}, {"phone", "kept_out"}]
    assert reads() == [absences_path(ctx)]
    assert Repo.exists?(from(c in Command, where: c.state in ^Command.unfinished()))
  end

  # The process that reads them ends as it has read them.
  test "where the devices themselves cannot be read there is no list of them", ctx do
    event = [:sixnet_accounts, :repo, :query]
    :ok = :telemetry.attach(__MODULE__, event, &__MODULE__.end_reader/4, self())
    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    answer = accept(ctx)
    assert_received :reader_ended
    assert %{"result" => "joined", "in_force" => true} = answer
    refute is_map_key(answer, "devices")
    assert reads() == []
    assert member?(ctx)
  end

  # Called in the process that made the query. Only one that the test's own
  # started, and not the test's own, is ended.
  def end_reader(_event, _measurements, metadata, test) do
    if metadata.source == "devices" and test in Process.get(:"$callers", []) do
      send(test, :reader_ended)
      Process.exit(self(), :kill)
    end
  end

  test "a read that hangs is given up after three seconds, and they have joined", ctx do
    test = self()

    hangs = fn ->
      send(test, {:hangs, self()})
      Process.sleep(:infinity)
    end

    control(
      Map.new(
        [
          nodes_path(ctx),
          absences_path(ctx),
          list_path(ctx, "removed"),
          list_path(ctx, "waiting")
        ],
        &{&1, hangs}
      )
    )

    {took, answer} = :timer.tc(fn -> accept(ctx) end, :millisecond)
    assert %{"result" => "joined", "in_force" => true} = answer
    assert states(answer) == [{"laptop", "unknown"}, {"phone", "unknown"}]
    assert took in 3_000..4_500
    assert member?(ctx)

    # Not waited for, and not left either.
    for _read <- 1..4 do
      assert_received {:hangs, reader}
      ref = Process.monitor(reader)
      assert_receive {:DOWN, ^ref, :process, ^reader, _reason}
    end
  end

  # The nodes that were read first still hold. They came late, so that three
  # seconds more from there would be past the bound.
  test "a second reading that hangs leaves what the first said, in the same three seconds", ctx do
    {:ok, asked} = Agent.start_link(fn -> 0 end)

    control(%{
      nodes_path(ctx) => fn ->
        if Agent.get_and_update(asked, &{&1, &1 + 1}) == 0 do
          Process.sleep(1_500)
          nodes([row(ctx.laptop)])
        else
          Process.sleep(:infinity)
        end
      end
    })

    {took, answer} = :timer.tc(fn -> accept(ctx) end, :millisecond)
    assert states(answer) == [{"laptop", "in"}, {"phone", "not_yet"}]
    assert took in 3_000..4_500
  end

  test "a read that fails is unknown, and nothing in the log says what they keep out", ctx do
    control(%{
      absences_path(ctx) => kept_out(ctx, [ctx.phone]),
      nodes_path(ctx) => fn -> raise "the stub fails" end
    })

    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log(fn ->
        assert states(accept(ctx)) == [{"laptop", "unknown"}, {"phone", "kept_out"}]
      end)

    assert log =~ "/cli/v1/invites/accept"
    refute log =~ "kept_out"
    refute log =~ ctx.phone.node_id
  end
end
