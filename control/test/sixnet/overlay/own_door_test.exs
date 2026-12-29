defmodule Sixnet.Overlay.OwnDoorTest do
  @moduledoc """
  A person's own service through `Sixnet.Overlay.declare_own_service/4`, asked
  for as a Desk core asks, for each kind a person may declare: what is approved
  for its owner, which install holds it, what a later install takes over, and
  what another kind declared over it by a later install is answered, and what
  is withdrawn as a door.

  The answers were recorded before the rules of the Desk door were gathered in
  `Sixnet.Overlay.FirstClient`, and are written out as literals: the same
  steps, in the same order, against the code as it was and as it is. Only a
  `desk` is under those rules; `api` and `ssh` beside it show what any other
  kind is answered at the same door.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent

  @install_a "0198a7f0-0000-7000-8000-00000000000a"
  @install_b "0198a7f0-0000-7000-8000-00000000000b"

  # kind => what each step answered, in the order the steps are taken.
  @recorded %{
    api: [
      admin_plain: {:ok, :api, :approved, %{approved?: true}},
      admin_as_a_core_asks: {:ok, :api, :approved, %{approved?: true}},
      admin_row: {:api, :approved, :a},
      member_plain: {:ok, :api, :declared, %{approved?: false}},
      member_as_a_core_asks: {:ok, :api, :declared, %{approved?: false}},
      member_row: {:api, :declared, :a},
      member_again_same_install: {:ok, :api, :declared, %{approved?: false}},
      member_events_same_install: ["declared"],
      member_another_install: {:ok, :api, :declared, %{approved?: false}},
      member_row_another_install: {:api, :declared, :a},
      member_events_another_install: ["declared"],
      an_api_on_the_port_by_another_install: {:ok, :api, :declared, %{approved?: false}},
      member_row_after_the_api: {:api, :declared, :a},
      member_events_after_the_api: ["declared"],
      member_another_install_not_asking_approval: {:ok, :api, :declared, %{approved?: false}},
      member_row_7001: {:api, :declared, nil},
      earlier_doors_withdrawn: {:raised, FunctionClauseError},
      member_row_7001_after: {:api, :declared, nil},
      door_closed_by_the_wrong_install: {:error, :kind_mismatch, %{kind: :api}},
      door_closed: {:error, :kind_mismatch, %{kind: :api}},
      member_row_after_close: {:api, :declared, :a},
      stale_doors_off_7002: []
    ],
    ssh: [
      admin_plain: {:ok, :ssh, :approved, %{approved?: true}},
      admin_as_a_core_asks: {:ok, :ssh, :approved, %{approved?: true}},
      admin_row: {:ssh, :approved, :a},
      member_plain: {:ok, :ssh, :declared, %{approved?: false}},
      member_as_a_core_asks: {:ok, :ssh, :declared, %{approved?: false}},
      member_row: {:ssh, :declared, :a},
      member_again_same_install: {:ok, :ssh, :declared, %{approved?: false}},
      member_events_same_install: ["declared"],
      member_another_install: {:ok, :ssh, :declared, %{approved?: false}},
      member_row_another_install: {:ssh, :declared, :a},
      member_events_another_install: ["declared"],
      an_api_on_the_port_by_another_install: {:error, :port_taken, %{kind: :ssh}},
      member_row_after_the_api: {:ssh, :declared, :a},
      member_events_after_the_api: ["declared"],
      member_another_install_not_asking_approval: {:ok, :ssh, :declared, %{approved?: false}},
      member_row_7001: {:ssh, :declared, nil},
      earlier_doors_withdrawn: {:raised, FunctionClauseError},
      member_row_7001_after: {:ssh, :declared, nil},
      door_closed_by_the_wrong_install: {:error, :kind_mismatch, %{kind: :ssh}},
      door_closed: {:error, :kind_mismatch, %{kind: :ssh}},
      member_row_after_close: {:ssh, :declared, :a},
      stale_doors_off_7002: []
    ],
    desk: [
      admin_plain: {:ok, :desk, :approved, %{approved?: true}},
      admin_as_a_core_asks: {:ok, :desk, :approved, %{approved?: true}},
      admin_row: {:desk, :approved, :a},
      member_plain: {:ok, :desk, :declared, %{approved?: false}},
      member_as_a_core_asks: {:ok, :desk, :approved, %{approved?: true}},
      member_row: {:desk, :approved, :a},
      member_again_same_install: {:ok, :desk, :approved, %{approved?: true}},
      member_events_same_install: ["declared", "approved"],
      member_another_install: {:ok, :desk, :approved, %{approved?: true}},
      member_row_another_install: {:desk, :approved, :b},
      member_events_another_install: ["declared", "approved", "declared", "approved"],
      an_api_on_the_port_by_another_install: {:error, :port_taken, %{kind: :desk}},
      member_row_after_the_api: {:desk, :approved, :b},
      member_events_after_the_api: ["declared", "approved", "declared", "approved"],
      member_another_install_not_asking_approval: {:ok, :desk, :declared, %{approved?: false}},
      member_row_7001: {:desk, :declared, :b},
      earlier_doors_withdrawn: {:ok, [{:desk, 7001, :removed}]},
      member_row_7001_after: {:desk, :removed, :b},
      door_closed_by_the_wrong_install: {:error, :service_not_found},
      door_closed: {:ok, :desk, :removed},
      member_row_after_close: {:desk, :removed, :b},
      stale_doors_off_7002: [{:desk, 7001, :approved}]
    ]
  }

  setup do
    stub_head!()
    grace = overlay_scope_fixture()
    {ryzen, _grant} = user_node_fixture(grace, name: "ryzen")

    # A plain member with two machines of their own.
    user = user_fixture()
    organization_membership_fixture(network_of(grace), user, %{role: :member})
    ada = scope_for_user(user, network_of(grace), :inertia)
    {box, _grant} = granted_node_fixture(grace, %{user_id: ada.id}, name: "ada-box")
    {_laptop, _grant} = granted_node_fixture(grace, %{user_id: ada.id}, name: "ada-laptop")

    %{grace: grace, ryzen: ryzen, ada: ada, box: box}
  end

  for kind <- [:api, :ssh, :desk] do
    test "#{kind}", %{grace: grace, ryzen: ryzen, ada: ada, box: box} do
      kind = unquote(kind)
      as_a_core = [approve: :desk_door, desk_machine_id: @install_a, rekind: :listener]
      as_another = [approve: :desk_door, desk_machine_id: @install_b, rekind: :listener]

      own = fn scope, node, port, opts ->
        said(Overlay.declare_own_service(scope, node.id, %{kind: kind, port: port}, opts))
      end

      steps = [
        admin_plain: fn -> own.(grace, ryzen, 7001, []) end,
        admin_as_a_core_asks: fn -> own.(grace, ryzen, 7002, as_a_core) end,
        admin_row: fn -> row(ryzen, 7002) end,
        member_plain: fn -> own.(ada, box, 7001, []) end,
        member_as_a_core_asks: fn -> own.(ada, box, 7002, as_a_core) end,
        member_row: fn -> row(box, 7002) end,
        member_again_same_install: fn -> own.(ada, box, 7002, as_a_core) end,
        member_events_same_install: fn -> events(box, 7002) end,
        member_another_install: fn -> own.(ada, box, 7002, as_another) end,
        member_row_another_install: fn -> row(box, 7002) end,
        member_events_another_install: fn -> events(box, 7002) end,
        # Another kind declared on the port by another install takes nothing
        # over: only a door declared over a door does.
        an_api_on_the_port_by_another_install: fn ->
          said(Overlay.declare_own_service(ada, box.id, %{kind: :api, port: 7002}, as_a_core))
        end,
        member_row_after_the_api: fn -> row(box, 7002) end,
        member_events_after_the_api: fn -> events(box, 7002) end,
        member_another_install_not_asking_approval: fn ->
          own.(ada, box, 7001, desk_machine_id: @install_b)
        end,
        member_row_7001: fn -> row(box, 7001) end,
        # Only a door has earlier doors: any other kind is no clause of it.
        earlier_doors_withdrawn: fn ->
          door = Repo.get_by!(NodeService, node_id: box.id, port: 7002)

          case Overlay.withdraw_earlier_doors(ada, door, @install_b) do
            {:ok, gone} -> {:ok, Enum.map(gone, &{&1.kind, &1.port, &1.status})}
            other -> other
          end
        end,
        member_row_7001_after: fn -> row(box, 7001) end,
        door_closed_by_the_wrong_install: fn ->
          said(Overlay.withdraw_door(ada, box, grace.network_id, 7002, @install_a))
        end,
        door_closed: fn ->
          said(Overlay.withdraw_door(ada, box, grace.network_id, 7002, @install_b))
        end,
        member_row_after_close: fn -> row(box, 7002) end,
        stale_doors_off_7002: fn ->
          7002 |> Overlay.stale_doors() |> Enum.map(&{&1.kind, &1.port, &1.status}) |> Enum.sort()
        end
      ]

      answered =
        for {name, step} <- steps do
          {name,
           try do
             step.()
           rescue
             error -> {:raised, error.__struct__}
           end}
        end

      assert answered == @recorded[kind]
    end
  end

  test "a door's earlier doors are the install's other Desk doors, and no other service the install holds",
       %{ada: ada, box: box} do
    as_a_core = [approve: :desk_door, desk_machine_id: @install_b, rekind: :listener]

    own = fn kind, port ->
      Overlay.declare_own_service(ada, box.id, %{kind: kind, port: port}, as_a_core)
    end

    assert {:ok, _door} = own.(:desk, 7002)
    assert {:ok, _api} = own.(:api, 7003)
    assert {:ok, %{service: door}} = own.(:desk, 7004)
    assert row(box, 7003) == {:api, :declared, :b}

    assert {:ok, [%NodeService{kind: :desk, port: 7002, status: :removed}]} =
             Overlay.withdraw_earlier_doors(ada, door, @install_b)

    assert {:desk, :removed, :b} = row(box, 7002)
    assert {:desk, live, :b} = row(box, 7004)
    assert live != :removed
    assert row(box, 7003) == {:api, :declared, :b}
    assert events(box, 7003) == ["declared"]
  end

  defp said({:ok, %{service: %NodeService{} = service} = more}),
    do: {:ok, service.kind, service.status, Map.take(more, [:approved?, :opened])}

  defp said({:ok, %NodeService{} = service}), do: {:ok, service.kind, service.status}
  defp said({:error, {tag, %{} = details}}), do: {:error, tag, Map.drop(details, [:machine])}
  defp said({:error, reason}), do: {:error, reason}

  # The service on a port: its kind, its state, and which install holds it.
  defp row(node, port) do
    case Repo.get_by(NodeService, node_id: node.id, port: port) do
      nil -> nil
      %NodeService{desk_machine_id: nil} = service -> {service.kind, service.status, nil}
      %NodeService{desk_machine_id: @install_a} = service -> {service.kind, service.status, :a}
      %NodeService{desk_machine_id: @install_b} = service -> {service.kind, service.status, :b}
    end
  end

  defp events(node, port) do
    Repo.all(
      from(event in NodeServiceEvent,
        join: service in NodeService,
        on: service.id == event.node_service_id,
        where: service.node_id == ^node.id and service.port == ^port,
        order_by: event.seq,
        select: event.kind
      )
    )
  end
end
