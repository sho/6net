defmodule Sixnet.Overlay.GatewayBootstrapConcurrencyTest do
  @moduledoc "Two operators running the gateway command at once, on real connections."

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.GatewayBootstrap
  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Unboxed

  @moduletag :tmp_dir

  setup do
    Unboxed.discard_commits_on_exit()
    SixnetWeb.ApiHelpers.platform_head!()

    on_exit(fn ->
      unboxed(fn ->
        platform = Network.platform_id()
        Repo.delete_all(from(e in Enrollment, where: e.organization_id == ^platform))
        Repo.delete_all(from(e in EnrollmentEvent, where: e.organization_id == ^platform))
        Repo.delete_all(from(s in Subject, where: s.organization_id == ^platform))
      end)
    end)
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp at_once(paths) do
    paths
    |> Enum.map(fn path ->
      Task.async(fn ->
        unboxed(fn -> receive do: (:go -> GatewayBootstrap.run(path)) end)
      end)
    end)
    |> tap(fn tasks -> Enum.each(tasks, &send(&1.pid, :go)) end)
    |> Task.await_many()
  end

  test "share one machine, and only one of them writes a file they both named", ctx do
    files = for n <- 1..4, do: Path.join(ctx.tmp_dir, "gateway-#{n}.env")
    assert [{:ok, {:minted, _}}, _, _, _] = results = at_once(files)
    assert Enum.all?(results, &match?({:ok, {:minted, _}}, &1))

    assert [_one] =
             unboxed(fn ->
               Repo.all(from(s in Subject, where: s.organization_id == ^Network.platform_id()))
             end)

    same = Path.join(ctx.tmp_dir, "same.env")
    results = at_once([same, same, same])
    assert [{:ok, {:minted, %{enrollment_id: id}}}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert File.read!(same) =~ "OVERLAY_ENROLLMENT_ID=#{id}\n"
  end

  # An enrolment asks whether its network is open without locking the network's
  # row (`Sixnet.Overlay.EnrollmentFlow`), so it does not wait for one who has.
  test "a gateway enrols while another transaction holds the platform's row", ctx do
    [first, second] = for n <- 1..2, do: Path.join(ctx.tmp_dir, "gateway-#{n}.env")
    assert [{:ok, {:minted, _}}] = at_once([first])
    platform = from(n in Network, where: n.id == ^Network.platform_id())

    unboxed(fn ->
      Repo.transaction(fn ->
        assert [_held] = Repo.all(lock(platform, "FOR NO KEY UPDATE"))
        run = Task.async(fn -> unboxed(fn -> GatewayBootstrap.run(second) end) end)
        assert {:ok, {:ok, {:minted, _}}} = Task.yield(run, 5_000)
      end)
    end)
  end
end
