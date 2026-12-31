defmodule Sixnet.Overlay.ConfigFloorTest do
  @moduledoc """
  The locks the floor is raised under (`Sixnet.Overlay.ConfigFloor`).
  What it does to the numbers is in `SixnetWeb.Api.RestoredNumbersTest`.
  """
  # Not async: this holds the installation's one render lock.
  use Sixnet.DataCase, async: false

  alias Sixnet.HeldRenderLock
  alias Sixnet.Overlay.ConfigFloor

  test "a raise waits for a render that has not finished" do
    holder = HeldRenderLock.hold()
    raising = Task.async(fn -> ConfigFloor.raise_to_clock(Repo) end)
    refute Task.yield(raising, 300)
    HeldRenderLock.let_go(holder)
    assert {:ok, {:raised, _number}} = Task.await(raising)
  end

  test "a raise takes the fleet's lock, shared, and then the render lock" do
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:sixnet, :repo, :query],
      fn _event, _measurements, %{query: query, params: params}, _config ->
        if self() == test and query =~ "advisory",
          do: send(test, {:lock, query =~ "_shared", params})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, {:raised, _number}} = ConfigFloor.raise_to_clock(Repo)
    :telemetry.detach(handler)
    assert [{true, ["overlay:ca:fleet"]}, {false, ["overlay:render"]}] = taken()
  end

  defp taken do
    receive do
      {:lock, shared?, params} -> [{shared?, params} | taken()]
    after
      0 -> []
    end
  end
end
