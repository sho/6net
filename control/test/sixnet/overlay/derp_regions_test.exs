defmodule Sixnet.Overlay.DerpRegionsTest do
  # Reads and writes the application env, so not async.
  use ExUnit.Case, async: false

  alias Sixnet.Overlay.DerpRegions

  @old %{id: 900, code: "old", name: "Old", host: "relay-a.example"}
  @new %{id: 901, code: "new", name: "New", host: "relay-b.example"}

  setup do
    previous = Application.get_env(:sixnet, Sixnet.Overlay)
    on_exit(fn -> Application.put_env(:sixnet, Sixnet.Overlay, previous) end)
  end

  defp put(settings) do
    overlay = Application.get_env(:sixnet, Sixnet.Overlay)
    Application.put_env(:sixnet, Sixnet.Overlay, Keyword.merge(overlay, settings))
  end

  defp regions(list), do: put(derp_regions: Jason.encode!(list))

  defp refused(pattern) do
    assert_raise ArgumentError, pattern, fn -> DerpRegions.load!() end
  end

  describe "the six settings" do
    test "are one region, preferred" do
      assert DerpRegions.advertised() == [
               %{
                 id: 900,
                 code: "sixnet",
                 name: "6net",
                 host: "derp.test",
                 derp_port: 443,
                 stun_port: 3478,
                 preferred: true,
                 draining: false
               }
             ]

      assert DerpRegions.load!() == :ok
    end

    test "with a region id a node cannot address are refused" do
      settings = Application.get_env(:sixnet, Sixnet.Overlay)[:derp]

      for id <- [0, 65_536, 4_294_968_197] do
        put(derp: Keyword.put(settings, :region_id, id))
        refused(~r/OVERLAY_DERP_REGION_ID must be a whole number from 1 to 65535/)

        # And with no host, where the id is only what a relay is bound to.
        put(derp: Keyword.merge(settings, region_id: id, host: nil), derp_secrets: %{"a" => "s"})
        refused(~r/OVERLAY_DERP_REGION_ID must be a whole number from 1 to 65535/)
        put(derp_secrets: %{})
      end
    end

    # Unused today is not unused after the next change of settings.
    test "with a region id out of range are refused though nothing uses it yet" do
      settings = Application.get_env(:sixnet, Sixnet.Overlay)[:derp]
      put(derp_secrets: %{}, derp_relay_regions: nil)

      for id <- [0, 65_536] do
        put(derp: Keyword.merge(settings, region_id: id, host: nil))
        refused(~r/OVERLAY_DERP_REGION_ID must be a whole number from 1 to 65535/)
      end
    end

    test "with a host that is not a host name are refused" do
      settings = Application.get_env(:sixnet, Sixnet.Overlay)[:derp]

      put(derp: Keyword.put(settings, :host, "https://derp.test"))
      refused(~r/host must be a host name, not a URL/)

      put(derp: Keyword.put(settings, :host, "derp .test"))
      refused(~r/host must have no spaces/)
    end

    test "with no host are no regions" do
      put(derp: Keyword.put(Application.get_env(:sixnet, Sixnet.Overlay)[:derp], :host, nil))

      assert DerpRegions.advertised() == []
      assert DerpRegions.load!() == :ok
    end
  end

  describe "OVERLAY_DERP_REGIONS" do
    test "is every region it lists, lowest id first, with the ports' defaults" do
      regions([
        Map.merge(@new, %{preferred: true, derp_port: 8443, stun_port: 3479}),
        Map.put(@old, :draining, true)
      ])

      assert [
               %{id: 900, host: "relay-a.example", derp_port: 443, stun_port: 3478} = old,
               %{id: 901, code: "new", name: "New", derp_port: 8443, stun_port: 3479} = new
             ] = DerpRegions.advertised()

      assert {old.preferred, old.draining} == {false, true}
      assert {new.preferred, new.draining} == {true, false}
      assert DerpRegions.load!() == :ok
    end

    test "two regions with one id are refused" do
      regions([Map.put(@old, :preferred, true), %{@new | id: 900}])
      refused(~r/two relay regions have the id 900/)
    end

    test "two regions with one host are refused, whatever its case" do
      regions([Map.put(@old, :preferred, true), %{@new | host: "RELAY-A.example"}])
      refused(~r/two relay regions have the host relay-a.example/)
    end

    test "no preferred region is refused" do
      regions([@old, @new])
      refused(~r/no relay region is preferred/)

      regions([])
      refused(~r/no relay region is preferred/)
    end

    test "more than one preferred region is refused" do
      regions([Map.put(@old, :preferred, true), Map.put(@new, :preferred, true)])
      refused(~r/relay regions 900, 901 are all preferred/)
    end

    test "a region both preferred and draining is refused" do
      regions([Map.merge(@old, %{preferred: true, draining: true}), @new])
      refused(~r/relay region 900 is both preferred and draining/)
    end

    # The six settings take any text for a code and a name, and a region that
    # is renamed on its way into the list disconnects every node using it.
    test "a region with a spaced name and its own ports renders as the six settings did" do
      put(
        derp: [
          host: "relay-a.example",
          derp_port: 8443,
          stun_port: 3479,
          region_id: 900,
          region_code: "first one",
          region_name: " Region One (Old) "
        ]
      )

      legacy = DerpRegions.advertised()
      as_six_settings = Sixnet.Overlay.DerpMap.build(legacy)

      regions([
        %{
          id: 900,
          code: "first one",
          name: " Region One (Old) ",
          host: "relay-a.example",
          derp_port: 8443,
          stun_port: 3479,
          preferred: true
        }
      ])

      assert DerpRegions.load!() == :ok
      assert DerpRegions.advertised() == legacy
      as_list = Sixnet.Overlay.DerpMap.build(DerpRegions.advertised())

      assert as_list == as_six_settings
      assert Jason.encode!(as_list) == Jason.encode!(as_six_settings)
      assert as_list["Regions"]["900"]["RegionName"] == " Region One (Old) "
    end

    test "two regions with one code are refused" do
      regions([Map.put(@old, :preferred, true), %{@new | code: "old"}])
      refused(~r/two relay regions have the code old/)
    end

    test "an id a node cannot address is refused" do
      for id <- [0, -1, 65_536, 66_436, 4_294_968_197] do
        regions([Map.merge(@old, %{id: id, preferred: true})])
        refused(~r/id must be a whole number from 1 to 65535/)
      end

      regions([Map.merge(@old, %{id: 65_535, preferred: true})])
      assert DerpRegions.load!() == :ok
    end

    test "a host that is not a host name is refused" do
      for {host, pattern} <- [
            {"relay a.example", ~r/host must have no spaces or control characters/},
            {" relay-a.example", ~r/host must have no spaces or control characters/},
            {"relay-a.example\n", ~r/host must have no spaces or control characters/},
            {"relay-a.example\u0000", ~r/host must have no spaces or control characters/},
            {"https://relay-a.example", ~r/host must be a host name, not a URL/},
            {"relay-a.example/derp", ~r/host must be a host name, not a URL/}
          ] do
        regions([Map.merge(@old, %{host: host, preferred: true})])
        refused(pattern)
      end
    end

    # The host goes into the URL a relay's metrics are read at, with a
    # token. Each of these would make that URL name another place.
    test "a host that is more than a DNS name or an address is refused, and not said" do
      for host <- [
            "localhost@127.0.0.1",
            "user:password@relay-a.example",
            "localhost?",
            "relay-a.example?x=1",
            "relay-a.example#x",
            "relay-a.example%2e",
            "relay-a.example\\",
            "relay-a.example:8443",
            "192.0.2.7:8443",
            "[2001:db8::1]:8443",
            "[relay-a.example]",
            "[192.0.2.7]",
            "2001:db8::1%eth0",
            "[2001:db8::1",
            "2001:db8::1]",
            "::g",
            "relay_a.example",
            "relay-a..example",
            ".relay-a.example",
            "rélay-a.example",
            String.duplicate("a", 255)
          ] do
        regions([Map.merge(@old, %{host: host, preferred: true})])
        error = refused(~r/relay region 900's host must be a DNS name or an IPv4 or IPv6 address/)
        refute error.message =~ "password"
        refute error.message =~ "127.0.0.1"

        settings = Application.get_env(:sixnet, Sixnet.Overlay)[:derp]
        put(derp_regions: nil, derp: Keyword.put(settings, :host, host))
        refused(~r/relay region 900's host must be a DNS name or an IPv4 or IPv6 address/)
        put(derp: settings)
      end
    end

    test "a DNS name or an address is taken, and goes into the map as written" do
      for host <- [
            "relay-a.example",
            "RELAY-A.Example",
            "relay-a.example.",
            "localhost",
            "xn--relay-a.example",
            "192.0.2.7",
            "2001:db8::1",
            "[2001:db8::1]",
            "::1",
            "[::1]",
            "::ffff:192.0.2.7"
          ] do
        regions([Map.merge(@old, %{host: host, preferred: true})])
        assert DerpRegions.load!() == :ok
        assert [%{host: ^host}] = DerpRegions.advertised()

        map = Sixnet.Overlay.DerpMap.build(DerpRegions.advertised())
        assert [%{"HostName" => ^host}] = map["Regions"]["900"]["Nodes"]

        settings = Application.get_env(:sixnet, Sixnet.Overlay)[:derp]
        put(derp_regions: nil, derp: Keyword.put(settings, :host, host))
        assert [%{host: ^host}] = DerpRegions.advertised()
        put(derp: settings)
      end
    end

    test "a port outside 1 to 65535 is refused" do
      for key <- [:derp_port, :stun_port], port <- [0, -1, 65_536] do
        regions([Map.merge(@old, %{key => port, preferred: true})])
        refused(~r/#{key} must be a port from 1 to 65535/)
      end
    end

    test "an entry it cannot read is refused" do
      for {entry, pattern} <- [
            {Map.put(@old, :drain, true), ~r/keys this does not know: drain/},
            {Map.delete(@old, :host), ~r/relay region 900 needs a host/},
            {%{@old | code: ""}, ~r/relay region 900 needs a code/},
            {%{@old | id: 0}, ~r/id must be a whole number from 1 to 65535/},
            {%{@old | id: "900"}, ~r/id must be a whole number/},
            {Map.put(@old, :derp_port, 70_000), ~r/derp_port must be a port/},
            {Map.put(@old, :stun_port, "3478"), ~r/stun_port must be a port/},
            {Map.put(@old, :preferred, "yes"), ~r/preferred must be true or false/},
            {"relay-a.example", ~r/must be a JSON object/}
          ] do
        regions([entry])
        refused(pattern)
      end

      put(derp_regions: "{")
      refused(~r/must be a JSON list/)
    end
  end

  describe "which region a relay serves" do
    test "with no relay there is none" do
      assert DerpRegions.relay_regions() == %{}
      assert DerpRegions.relay_region("derp-1") == :error
      assert DerpRegions.relay_region(nil) == :error
    end

    test "without OVERLAY_DERP_RELAY_REGIONS every relay serves the six settings' region" do
      put(derp_secrets: %{"derp-1" => "s"})

      assert DerpRegions.relay_region("derp-1") == {:ok, 900}
      assert DerpRegions.relay_region("derp-2") == :error
    end

    test "with it each serves the one named, in the map or not" do
      put(
        derp_secrets: %{"derp-1" => "s", "derp-2" => "t"},
        derp_relay_regions: "derp-1=900;derp-2=901"
      )

      assert DerpRegions.relay_regions() == %{"derp-1" => 900, "derp-2" => 901}
      assert Enum.map(DerpRegions.advertised(), & &1.id) == [900]
      assert DerpRegions.load!() == :ok
    end

    test "several regions and a relay with no region named are refused" do
      regions([Map.put(@old, :preferred, true), @new])
      put(derp_secrets: %{"derp-1" => "s"})

      refused(~r/OVERLAY_DERP_RELAY_REGIONS must say which region each relay/)
    end

    # One bearer for two relays would let either be answered as the other by
    # changing the name it calls itself.
    test "two relays with one secret are refused, and the secret is not said" do
      secret = String.duplicate("shared-", 6)

      put(
        derp_secrets: %{"derp-1" => secret, "derp-2" => secret, "derp-3" => "its own"},
        derp_relay_regions: "derp-1=900;derp-2=901;derp-3=901"
      )

      error = assert_raise ArgumentError, fn -> DerpRegions.load!() end

      assert error.message =~ "relay instances derp-1, derp-2 have the same secret"
      refute error.message =~ "shared-"
    end

    test "a list that does not match the secrets is refused" do
      put(derp_secrets: %{"derp-1" => "s", "derp-2" => "t"})

      for {text, pattern} <- [
            {"derp-1=900", ~r/relay instance derp-2 has a secret .* and no region/},
            {"derp-1=900;derp-2=901;derp-3=902", ~r/names relay instance derp-3, which has no/},
            {"derp-1=900;derp-1=901;derp-2=901", ~r/names relay instance derp-1 twice/},
            {"derp-1=900;derp-2", ~r/must be <instance id>=<region id> pairs/},
            {"derp-1=900;derp-2=0", ~r/must be <instance id>=<region id> pairs/},
            {"derp-1=900;derp-2=66436", ~r/each region id from 1 to 65535/},
            {"derp-1=900;derp-2=4294968197", ~r/each region id from 1 to 65535/},
            {"derp-1=900;derp-2=nine", ~r/must be <instance id>=<region id> pairs/}
          ] do
        put(derp_relay_regions: text)
        refused(pattern)
      end
    end
  end
end
