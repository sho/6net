defmodule Sixnet.RuntimeConfigRelayTest do
  # Sets the environment, which all tests share.
  use ExUnit.Case, async: false

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @names ~w(OVERLAY_DERP_REGIONS OVERLAY_DERP_RELAY_REGIONS OVERLAY_DERP_HOST
            OVERLAY_DERP_PORT OVERLAY_DERP_STUN_PORT OVERLAY_DERP_REGION_ID
            OVERLAY_DERP_REGION_CODE OVERLAY_DERP_REGION_NAME)
  @regions ~s([{"id": 901, "code": "new", "name": "New", "host": "relay.example", "preferred": true}])

  setup do
    before = for name <- @names, do: {name, System.get_env(name)}
    Enum.each(@names, &System.delete_env/1)

    on_exit(fn ->
      for {name, value} <- before do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end
    end)
  end

  # What config/runtime.exs sets for the relay regions, given this environment.
  defp read(env) do
    System.put_env(env)

    @runtime
    |> Config.Reader.read!(env: :test)
    |> get_in([:sixnet, Sixnet.Overlay])
    |> Keyword.take([:derp, :derp_regions, :derp_relay_regions])
  end

  test "unset, nothing about the relay regions is set" do
    assert read(%{}) == []
  end

  test "the six settings alone are the one region, as before" do
    assert [derp: derp] = read(%{"OVERLAY_DERP_HOST" => "relay.example"})
    assert derp[:host] == "relay.example"
    assert derp[:region_id] == 900
  end

  test "the list of regions and the relays' regions are handed on as written" do
    assert read(%{
             "OVERLAY_DERP_REGIONS" => @regions,
             "OVERLAY_DERP_RELAY_REGIONS" => "derp-1=900;derp-2=901"
           }) == [derp_regions: @regions, derp_relay_regions: "derp-1=900;derp-2=901"]
  end

  test "the list of regions beside any of the six settings is refused" do
    for name <- @names -- ~w(OVERLAY_DERP_REGIONS OVERLAY_DERP_RELAY_REGIONS) do
      value = if name =~ ~r/PORT|REGION_ID/, do: "900", else: "x"

      assert_raise RuntimeError, ~r/OVERLAY_DERP_REGIONS replaces OVERLAY_DERP_HOST/, fn ->
        read(%{"OVERLAY_DERP_REGIONS" => @regions, name => value})
      end

      System.delete_env(name)
    end
  end
end
