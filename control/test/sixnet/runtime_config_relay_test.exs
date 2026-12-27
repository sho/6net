defmodule Sixnet.RuntimeConfigRelayTest do
  # Sets the environment, which all tests share.
  use ExUnit.Case, async: false

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @names ~w(OVERLAY_DERP_REGIONS OVERLAY_DERP_RELAY_REGIONS OVERLAY_DERP_HOST
            OVERLAY_DERP_SECRET OVERLAY_DERP_SIGNING_KEY OVERLAY_DERP_SIGNING_KEY_ID
            OVERLAY_DERP_PORT OVERLAY_DERP_STUN_PORT OVERLAY_DERP_REGION_ID
            OVERLAY_DERP_REGION_CODE OVERLAY_DERP_REGION_NAME
            OVERLAY_DERP_OPERATIONS_TOKEN OVERLAY_DERP_OPERATIONS_TOKENS)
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

  test "a relay instance named twice in the secrets is refused, and no secret is said" do
    error =
      assert_raise RuntimeError, fn ->
        read(%{"OVERLAY_DERP_SECRET" => "derp-1=first-secret;derp-2=other;derp-1=second-secret"})
      end

    assert error.message == "OVERLAY_DERP_SECRET names relay instance derp-1 more than once"
  end

  # Two settings, so that neither is ever read as the other.
  test "the one operations token and the keyed tokens are handed on apart, as written" do
    worker = fn env ->
      System.put_env(env)

      @runtime
      |> Config.Reader.read!(env: :test)
      |> get_in([:sixnet, Sixnet.Overlay.DerpMetricsWorker])
    end

    assert worker.(%{}) == nil

    assert worker.(%{"OVERLAY_DERP_OPERATIONS_TOKEN" => "900=one;901=other"}) ==
             [token: "900=one;901=other"]

    System.delete_env("OVERLAY_DERP_OPERATIONS_TOKEN")

    assert worker.(%{"OVERLAY_DERP_OPERATIONS_TOKENS" => "900=one;901=other"}) ==
             [tokens: "900=one;901=other"]

    assert worker.(%{"OVERLAY_DERP_OPERATIONS_TOKEN" => "bare"}) ==
             [token: "bare", tokens: "900=one;901=other"]
  end

  test "the list of regions beside any of the six settings is refused" do
    for name <- @names, name =~ ~r/HOST|PORT|REGION_ID|REGION_CODE|REGION_NAME/ do
      value = if name =~ ~r/PORT|REGION_ID/, do: "900", else: "x"

      assert_raise RuntimeError, ~r/OVERLAY_DERP_REGIONS replaces OVERLAY_DERP_HOST/, fn ->
        read(%{"OVERLAY_DERP_REGIONS" => @regions, name => value})
      end

      System.delete_env(name)
    end
  end
end
