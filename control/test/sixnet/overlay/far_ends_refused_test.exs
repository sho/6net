defmodule Sixnet.Overlay.FarEndsRefusedTest do
  @moduledoc """
  An event whose fan-out (`Sixnet.Overlay.FarEndsWorker`) is not inserted is
  not written either.

  The insert is refused by Oban's engine, which answers `{:error, changeset}`
  for that one worker. The engine belongs to the installation's one Oban, so
  this is not async.
  """

  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  @door 7470

  defmodule Engine do
    @moduledoc false
    # Oban's own engine, but for the insert of a fan-out.
    @behaviour Oban.Engine

    alias Oban.Engines.Basic

    Code.ensure_loaded!(Basic)

    for {name, arity} <- Oban.Engine.behaviour_info(:callbacks),
        {name, arity} != {:insert_job, 3},
        function_exported?(Basic, name, arity) do
      args = Macro.generate_arguments(arity, __MODULE__)
      @impl Oban.Engine
      defdelegate unquote(name)(unquote_splicing(args)), to: Basic
    end

    @impl Oban.Engine
    def insert_job(conf, changeset, opts) do
      if Ecto.Changeset.get_field(changeset, :worker) == "Sixnet.Overlay.FarEndsWorker",
        do: {:error, Ecto.Changeset.add_error(changeset, :args, "refused by the test")},
        else: Basic.insert_job(conf, changeset, opts)
    end
  end

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    node = machine_node!(credential, network)
    policy = ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] })
    call!(credential, :put, "/networks/#{network}/policy", 200, %{policy: policy})

    {:ok, network: network, node: node, runner: node_credential!(node)}
  end

  # 500 and not 422: the node has said nothing wrong, and says it again on
  # its next beat.
  test "a door a heartbeat declares: it is answered 500, and no service, event or job is " <>
         "left",
       ctx do
    refuse_fan_outs!()
    before = left(ctx)

    raised = assert_raise Plug.Conn.WrapperError, fn -> beat!(ctx) end
    assert %Ecto.InvalidChangesetError{} = raised.reason
    assert Exception.message(raised.reason) =~ "refused by the test"
    assert_received {_ref, {500, _headers, _body}}

    assert left(ctx) == before
    assert Repo.all(from(s in NodeService, where: s.port == @door)) == []
  end

  # `Services.remove/3` opens a transaction around the one that writes the
  # event, and has more to write after it.
  test "a door that is removed: the removal fails, and the service is as it was", ctx do
    assert beat!(ctx).status == 204
    door = Repo.one!(from(s in NodeService, where: s.port == @door))

    refuse_fan_outs!()
    before = left(ctx)

    assert_raise Ecto.InvalidChangesetError, ~r/refused by the test/, fn ->
      Services.remove(Actor.system(:test, network_id: ctx.network), door, "no longer needed")
    end

    assert left(ctx) == before
    assert Repo.get!(NodeService, door.id) == door
  end

  defp beat!(ctx) do
    body = %{version: "0.4.1", services: [%{kind: "vmrunner", port: @door}]}
    beat(ctx.network, ctx.node, ctx.runner, body)
  end

  # The network's service events, and every job.
  defp left(ctx) do
    events = from(e in NodeServiceEvent, where: e.organization_id == ^ctx.network)
    {Repo.aggregate(events, :count), Repo.all(from(j in Oban.Job, select: j.id, order_by: j.id))}
  end

  defp refuse_fan_outs! do
    :ok = Supervisor.terminate_child(Sixnet.Supervisor, Oban)
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(Sixnet.Supervisor, Oban) end)

    settings = Application.fetch_env!(:sixnet, Oban)
    start_supervised!({Oban, Keyword.put(settings, :engine, Engine)})
  end
end
