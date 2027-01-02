defmodule Sixnet.Overlay.ComputerRunnersTest do
  # Reads and writes the application env, so not async.
  use ExUnit.Case, async: false

  alias Sixnet.Overlay.ComputerRunners

  @node_id "01a209bb-bd8e-74ca-84fd-ad27fcbb10dd"

  setup do
    previous = Application.get_env(:sixnet, ComputerRunners)
    on_exit(fn -> Application.put_env(:sixnet, ComputerRunners, previous) end)
  end

  defp configure(runners, retired \\ "") do
    Application.put_env(:sixnet, ComputerRunners,
      runners: Jason.encode!(runners),
      retired: retired
    )
  end

  test "an unset list is no runners" do
    Application.put_env(:sixnet, ComputerRunners, runners: "", retired: "")
    assert ComputerRunners.runners() == []
    assert ComputerRunners.load!() == :ok
  end

  for {runners, said} <- [
        {"nope", "COMPUTER_RUNNERS is not JSON"},
        {"5", "COMPUTER_RUNNERS is not a JSON list"},
        {"null", "COMPUTER_RUNNERS is not a JSON list"},
        {~s("ryzen"), "COMPUTER_RUNNERS is not a JSON list"},
        {~s({"id": "ryzen"}), "COMPUTER_RUNNERS is not a JSON list"}
      ] do
    test "#{runners} is refused by the setting's name" do
      Application.put_env(:sixnet, ComputerRunners, runners: unquote(runners), retired: "")
      assert_raise ArgumentError, unquote(said), fn -> ComputerRunners.load!() end
    end
  end

  test "an empty list and an empty object are no runners" do
    for none <- [[], %{}] do
      configure(none)
      assert ComputerRunners.runners() == []
    end
  end

  test "loads each runner's id and host node" do
    configure([%{id: "ryzen", node_id: @node_id}, %{id: "core-2", node_id: Ecto.UUID.generate()}])

    assert [%{id: "ryzen", node_id: @node_id}, %{id: "core-2"}] = ComputerRunners.runners()
    assert ComputerRunners.host_node?(@node_id)
    refute ComputerRunners.host_node?(Ecto.UUID.generate())
  end

  describe "an id outside lowercase letters, digits and hyphens is refused" do
    for id <- ["Ryzen", "ryzen_2", "ryzen.home", "ryzen 2", "ryzen=x", "a|b", "a;b", "a@b", ""] do
      test "#{inspect(id)}" do
        configure([%{id: unquote(id), node_id: @node_id}])

        assert_raise ArgumentError, ~r/lowercase letters, digits and hyphens/, fn ->
          ComputerRunners.load!()
        end
      end
    end
  end

  test "an id of 55 bytes loads and one of 56 is refused" do
    longest = String.duplicate("a", 55)
    configure([%{id: longest, node_id: @node_id}])
    assert [%{id: ^longest}] = ComputerRunners.runners()
    # `computer@` and the id fill DERPEX's 64-byte owner kind exactly.
    assert byte_size("computer@" <> longest) == 64

    configure([%{id: longest <> "a", node_id: @node_id}])
    assert_raise ArgumentError, ~r/1 to 55 bytes/, fn -> ComputerRunners.load!() end
  end

  test "a retired id is refused" do
    configure([%{id: "ryzen", node_id: @node_id}], "old-1, ryzen")
    assert_raise ArgumentError, ~r/retired and is never reused/, fn -> ComputerRunners.load!() end
  end

  test "an id listed twice is refused" do
    configure([%{id: "ryzen", node_id: @node_id}, %{id: "ryzen", node_id: Ecto.UUID.generate()}])
    assert_raise ArgumentError, ~r/listed twice/, fn -> ComputerRunners.load!() end
  end

  test "a node id that is not a UUID is refused" do
    configure([%{id: "ryzen", node_id: "ryzen-node"}])
    assert_raise ArgumentError, ~r/not a UUID/, fn -> ComputerRunners.load!() end
  end

  test "a runner accepts new computers only when its entry says so" do
    configure([
      %{id: "open", node_id: @node_id, accepts_new: true},
      %{id: "draining", node_id: @node_id, accepts_new: false},
      %{id: "unsaid", node_id: @node_id}
    ])

    assert [%{accepts_new: true}, %{accepts_new: false}, %{accepts_new: false}] =
             ComputerRunners.runners()
  end

  for other <- ["true", 1, nil] do
    test "accepts_new #{inspect(other)} is refused" do
      configure([%{id: "ryzen", node_id: @node_id, accepts_new: unquote(other)}])
      assert_raise ArgumentError, ~r/not true or false/, fn -> ComputerRunners.load!() end
    end
  end

  test "a runner drains only when its entry says so, and never while it accepts" do
    configure([
      %{id: "draining", node_id: @node_id, drain: true},
      %{id: "unsaid", node_id: @node_id}
    ])

    assert [%{drain: true}, %{drain: false}] = ComputerRunners.runners()

    configure([%{id: "ryzen", node_id: @node_id, accepts_new: true, drain: true}])
    assert_raise ArgumentError, ~r/both accepts_new and drain/, fn -> ComputerRunners.load!() end

    configure([%{id: "ryzen", node_id: @node_id, drain: "yes"}])
    assert_raise ArgumentError, ~r/drain "yes", not true or false/, &ComputerRunners.load!/0
  end

  test "an entry without an id or node is refused" do
    configure([%{id: "ryzen"}])

    assert_raise ArgumentError, ~r/needs an "id" and a "node_id"/, fn ->
      ComputerRunners.load!()
    end
  end
end
