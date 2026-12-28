defmodule Sixnet.Overlay.FirstClientDoorsTest do
  @moduledoc """
  What the first client's rules answer at the door of every kind.

  `Sixnet.Overlay.FirstClient` holds what `desk`, `vmrunner` and
  `site_runtime` do that no other kind does. Each rule is a question some
  call asks of a service or of a word, so the proof that a rule is asked of
  the right kind, and of no other, is every such call made of every kind.

  One approved service of each of the nine kinds, and `api` a second time on
  a person's device, is taken through the same steps: put again as itself,
  with an install, with the door's word for an approval, as each of the three
  kinds over it, claimed by a heartbeat, withdrawn as a stale door while it
  stands and put back, withdrawn as a door and as a service, and put again
  once withdrawn. Everything a step answers, and the
  row and its events between steps, is written out with ids, times and
  addresses taken off, and must be the text under
  `test/fixtures/first_client_doors/`, one file a kind.

  The files were recorded before the rules were gathered into that module,
  when each was a clause in the module that asked, so this test passing on
  both sides of that move is the move changing no answer.
  """

  use SixnetWeb.ConnCase, async: true

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Services
  alias Sixnet.RecordedFixture
  alias Sixnet.Repo

  @kinds ~w(db preview egress api gateway ssh desk vmrunner site_runtime)
  # Each kind where it is found, and `api` a second time: on a person's device
  # it sits where a door does.
  @services @kinds ++ ["api, on a person's device"]

  @install_a "0198a7f0-0000-7000-8000-00000000000a"
  @install_b "0198a7f0-0000-7000-8000-00000000000b"

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)

    %{credential: credential, network: network, base: "/networks/#{network}"}
  end

  for kind <- @services do
    file = kind |> String.replace(~r/[^a-z_ ]/, "") |> String.replace(" ", "_")

    test "#{kind}: every step answers what was recorded", ctx do
      kind = unquote(kind)
      word = kind |> String.split(",") |> hd()
      %{id: id, node: node} = approved(ctx, kind)
      port = Repo.get!(NodeService, id).port
      path = "#{ctx.base}/nodes/#{node}/services/#{port}"
      service = "#{ctx.base}/services/#{id}"
      actor = Actor.system(:test, network_id: ctx.network)
      put = fn body -> answer(call(ctx.credential, :put, path, body)) end

      row = fn ->
        NodeService
        |> Repo.get!(id)
        |> Map.take([:kind, :status, :destination, :desk_machine_id])
        |> scrub()
      end

      events = fn ->
        Repo.all(
          from(e in NodeServiceEvent,
            where: e.node_service_id == ^id,
            order_by: e.seq,
            select: e.kind
          )
        )
      end

      door = %{kind: "desk", desk_machine_id: @install_a, rekind: true, approve: "desk_door"}

      steps = [
        put_again: fn -> put.(%{kind: word}) end,
        naming_an_install: fn -> put.(%{kind: word, desk_machine_id: @install_a}) end,
        row_then: row,
        naming_what_is_no_install: fn -> put.(%{kind: word, desk_machine_id: "nobody"}) end,
        naming_another_install: fn -> put.(%{kind: word, desk_machine_id: @install_b}) end,
        row_after_another_install: row,
        events_after_another_install: events,
        with_the_doors_word: fn -> put.(%{kind: word, approve: "desk_door"}) end,
        with_the_doors_word_and_install: fn ->
          put.(%{kind: word, approve: "desk_door", desk_machine_id: @install_b, rekind: true})
        end,
        row_after_the_doors_word: row,
        approving_at_once: fn -> put.(%{kind: word, approve: true}) end,
        approving_with_a_word_that_is_no_flag: fn -> put.(%{kind: word, approve: "door"}) end,
        over_it_as_an_api: fn -> put.(%{kind: "api"}) end,
        over_it_as_a_door: fn -> put.(door) end,
        over_it_as_a_runner: fn -> put.(%{kind: "vmrunner"}) end,
        over_it_as_a_runner_approving: fn -> put.(%{kind: "vmrunner", approve: true}) end,
        over_it_as_the_sites_service: fn -> put.(%{kind: "site_runtime", approve: true}) end,
        approved_by_a_call: fn -> answer(call(ctx.credential, :put, "#{service}/approval")) end,
        lease_request: fn -> call(ctx.credential, :get, "#{service}/lease-request").status end,
        heartbeat_claims_it: fn -> heartbeat(ctx, node, word, port) end,
        heartbeat_claims_a_runner_beside_it: fn -> heartbeat(ctx, node, "vmrunner", port + 1) end,
        # A door that stands off the port the doors are on is stale, and no
        # other kind is. The door is then put back as it was, so that what
        # follows is asked of a door that stands.
        stale_off_another_port_while_it_stands: fn ->
          door(Services.withdraw_stale_door(id, port + 7))
        end,
        row_after_stale_while_it_stood: row,
        over_it_as_a_door_again: fn -> put.(door) end,
        row_once_put_back: row,
        withdrawn_as_a_door_by_another_install: fn ->
          door(Overlay.withdraw_door(actor, Repo.get!(Node, node), ctx.network, port, @install_a))
        end,
        stale_off_another_port: fn -> door(Services.withdraw_stale_door(id, port + 7)) end,
        row_after_stale: row,
        withdrawn_as_a_door: fn ->
          door(Overlay.withdraw_door(actor, Repo.get!(Node, node), ctx.network, port, nil))
        end,
        row_after_the_door_closed: row,
        withdrawn_by_a_call: fn -> answer(call(ctx.credential, :delete, service)) end,
        approved_once_withdrawn: fn ->
          answer(call(ctx.credential, :put, "#{service}/approval"))
        end,
        as_an_api_once_withdrawn: fn -> put.(%{kind: "api"}) end,
        as_an_api_rekinding_once_withdrawn: fn -> put.(%{kind: "api", rekind: true}) end,
        row_after_rekinding: row,
        as_a_door_once_withdrawn: fn -> put.(door) end,
        as_itself_once_withdrawn: fn -> put.(%{kind: word}) end,
        row_at_the_end: row,
        events_at_the_end: events
      ]

      answered =
        Enum.map_join(steps, "", fn {name, step} ->
          answer =
            try do
              step.()
            rescue
              error -> {:raised, error.__struct__}
            end

          "#{name} | #{written(answer)}\n"
        end)

      RecordedFixture.pin_file!("test/fixtures/first_client_doors/#{unquote(file)}.txt", answered)
    end
  end

  # ── Making what is asked about ────────────────────────────────────────────

  # An approved service of the kind, however that kind comes to be: through the
  # API where a client may declare it, and otherwise by the one door it has.
  defp approved(ctx, kind) when kind in ~w(egress api),
    do: declared(ctx, machine_node!(ctx.credential, ctx.network), %{kind: kind})

  defp approved(ctx, "db") do
    node = machine_node!(ctx.credential, ctx.network)
    declared(ctx, node, %{kind: "db", destination: "10.0.0.5:5432"})
  end

  defp approved(ctx, "preview") do
    id = UUIDv7.generate()
    subject = %{kind: "runtime", label: "run"}
    call!(ctx.credential, :put, "#{ctx.base}/subjects/#{id}", 200, subject)
    node = node!(ctx.network, %{case_runtime_id: id})
    declared(ctx, node, %{kind: "preview", destination: "10.0.0.5:3000"})
  end

  # On a person's device, with a second device of theirs in the network.
  defp approved(ctx, kind) when kind in ["ssh", "desk", "api, on a person's device"] do
    person = member!(ctx.credential, ctx.network)
    node = node!(ctx.network, %{user_id: person})
    _sibling = node!(ctx.network, %{user_id: person})
    declared(ctx, node, %{kind: kind |> String.split(",") |> hd()})
  end

  defp approved(ctx, "gateway") do
    %NodeService{id: id, node_id: node} = Grants.gateway_service(ctx.network)
    %{id: id, node: node}
  end

  defp approved(ctx, "vmrunner") do
    node = machine_node!(ctx.credential, ctx.network)
    {204, nil, [vmrunner: :declared]} = heartbeat(ctx, node, "vmrunner", 7470)

    [%{"id" => id}] =
      call!(ctx.credential, :get, "#{ctx.base}/services?kind=vmrunner", 200)["services"]

    call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)
    %{id: id, node: node}
  end

  defp approved(ctx, "site_runtime") do
    %{node: node} = site_computer!(ctx.credential, ctx.network)
    # It takes neither a node nor a port: the port is the kind's own.
    %{"id" => id, "port" => 7471} = call!(ctx.credential, :put, "#{ctx.base}/site-runtime", 200)
    %{id: id, node: node.id}
  end

  defp declared(ctx, node, body) do
    path = "#{ctx.base}/nodes/#{node}/services/9100"
    %{"id" => id} = call!(ctx.credential, :put, path, 200, Map.put(body, :approve, true))
    %{id: id, node: node}
  end

  # ── Asking ────────────────────────────────────────────────────────────────

  defp answer(conn), do: {conn.status, scrub(Jason.decode!(conn.resp_body))}

  # What a heartbeat that advertises the kind is answered, and what it left on
  # the port.
  defp heartbeat(ctx, node, kind, port) do
    body = %{version: "0.4.1", services: [%{kind: kind, port: port}]}
    conn = beat(ctx.network, node, node_credential!(node), body)

    left =
      Repo.all(
        from(s in NodeService,
          where: s.node_id == ^node and s.port == ^port,
          select: {s.kind, s.status}
        )
      )

    said = if conn.resp_body in ["", nil], do: nil, else: scrub(Jason.decode!(conn.resp_body))
    {conn.status, said, left}
  end

  defp door({:ok, %NodeService{kind: kind, status: status}}), do: {:ok, kind, status}

  defp door({:error, {tag, %{} = details}}),
    do: {:error, {tag, scrub(Map.delete(details, :machine))}}

  defp door({:error, reason}), do: {:error, reason}

  # One line, whole, and a map's keys in order: the order a map of atoms is
  # walked in is the runtime's own and need not be the same on two machines.
  defp written(answer) do
    inspect(answer,
      limit: :infinity,
      printable_limit: :infinity,
      width: :infinity,
      custom_options: [sort_maps: true]
    )
  end

  # The same text for the same answer: what differs from one run to the next
  # (ids, instants, addresses, the number in a made name) is taken off.
  defp scrub(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, scrub(v)} end)
  defp scrub(value) when is_list(value), do: Enum.map(value, &scrub/1)
  defp scrub(@install_a), do: "<install a>"
  defp scrub(@install_b), do: "<install b>"

  defp scrub(value) when is_binary(value) do
    cond do
      value =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/ ->
        "<id>"

      match?({:ok, _, _}, DateTime.from_iso8601(value)) ->
        "<time>"

      value =~ ~r/^[0-9a-f]{1,4}(:[0-9a-f]{0,4}){3,}/ or String.contains?(value, "::") ->
        "<address>"

      value =~ ~r/-\d+$/ ->
        Regex.replace(~r/-\d+$/, value, "-<n>")

      true ->
        value
    end
  end

  defp scrub(value), do: value
end
