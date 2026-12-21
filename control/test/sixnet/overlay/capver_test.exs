defmodule Sixnet.Overlay.CapverTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Capver

  test "the current capver and the floor are both 2: an organization is a /80" do
    assert Capver.current() == 2
    assert Capver.floor() == 2
  end

  test "a node at or above the floor is admitted" do
    assert Capver.admit(2) == :ok
    assert Capver.admit(3) == :ok
  end

  test "a node below the floor is refused, and the refusal names both numbers" do
    assert {:error, {:capver_below_floor, %{declared: 0, floor: 2}}} = Capver.admit(0)

    # A client that takes a /64 for an organization.
    assert {:error, {:capver_below_floor, %{declared: 1, floor: 2}}} = Capver.admit(1)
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
