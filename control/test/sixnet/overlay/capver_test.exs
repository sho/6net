defmodule Sixnet.Overlay.CapverTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Capver

  test "the current capver and the floor are both 1 in phase 1" do
    assert Capver.current() == 1
    assert Capver.floor() == 1
  end

  test "a node at or above the floor is admitted" do
    assert Capver.admit(1) == :ok
    assert Capver.admit(2) == :ok
  end

  test "a node below the floor is refused, and the refusal names both numbers" do
    assert {:error, {:capver_below_floor, %{declared: 0, floor: 1}}} = Capver.admit(0)
  end

  test "a header that is not an integer is refused rather than coerced" do
    assert {:error, {:capver_malformed, "one"}} = Capver.parse("one")
    assert {:error, {:capver_malformed, nil}} = Capver.parse(nil)
    assert Capver.parse("3") == {:ok, 3}

    # Reading is not judging: a zero parses and `admit/1` is what refuses it,
    # so a node below the floor is told to upgrade rather than told its header
    # is broken. A negative is not a version at any floor.
    assert Capver.parse("0") == {:ok, 0}
    assert {:error, {:capver_malformed, "-1"}} = Capver.parse("-1")
  end
end
