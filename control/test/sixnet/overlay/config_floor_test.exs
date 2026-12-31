defmodule Sixnet.Overlay.ConfigFloorTest do
  @moduledoc """
  The floor is raised under the render lock (`Sixnet.Overlay.ConfigFloor`).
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
end
