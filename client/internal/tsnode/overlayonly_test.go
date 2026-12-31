package tsnode

import (
	"net/netip"
	"slices"
	"testing"

	"tailscale.com/net/dns"
	"tailscale.com/net/packet"
	"tailscale.com/net/tstun"
	"tailscale.com/wgengine/filter"
	"tailscale.com/wgengine/router"
)

func prefixes(ss ...string) []netip.Prefix {
	out := make([]netip.Prefix, 0, len(ss))
	for _, s := range ss {
		out = append(out, netip.MustParsePrefix(s))
	}
	return out
}

// What a head that hands out IPv4 addresses has the engine ask of the OS
// router, and what the router is asked instead: the overlay's addresses and
// routes, and no other.
func TestTheRouterIsGivenOnlyTheOverlay(t *testing.T) {
	asked := &router.Config{
		LocalAddrs: prefixes("100.64.0.1/32", "fd06:6e7:0:1::1/128"),
		Routes: prefixes(
			"100.64.0.2/32", "100.64.0.0/10", "100.100.100.100/32",
			"fd06:6e7:0:1::2/128", "fd06:6e7::53/128",
			// Not the overlay's, in either family: the default routes, a
			// subnet, an IPv4-mapped address, and a range that holds the
			// overlay's and more.
			"0.0.0.0/0", "::/0", "2001:db8::/64", "::ffff:100.64.0.1/128", "fd06::/16",
		),
		LocalRoutes: prefixes("192.0.2.0/24"),
		NewMTU:      1280,
	}
	was := *asked
	was.LocalAddrs, was.Routes = slices.Clone(asked.LocalAddrs), slices.Clone(asked.Routes)

	var got *router.Config
	r := overlayRouter{recordingRouter{set: func(cfg *router.Config) { got = cfg }}}
	if err := r.Set(asked); err != nil {
		t.Fatal(err)
	}
	if want := prefixes("fd06:6e7:0:1::1/128"); !slices.Equal(got.LocalAddrs, want) {
		t.Errorf("the interface's addresses = %v, want %v", got.LocalAddrs, want)
	}
	if want := prefixes("fd06:6e7:0:1::2/128", "fd06:6e7::53/128"); !slices.Equal(got.Routes, want) {
		t.Errorf("the routes = %v, want %v", got.Routes, want)
	}
	if !slices.Equal(got.LocalRoutes, asked.LocalRoutes) || got.NewMTU != 1280 {
		t.Errorf("the rest of the configuration changed: %+v", got)
	}
	// The engine compares what it asked with what it asks next.
	if !slices.Equal(asked.LocalAddrs, was.LocalAddrs) || !slices.Equal(asked.Routes, was.Routes) {
		t.Errorf("the engine's own configuration was changed: %+v", asked)
	}

	// Shutting down is asking for nothing, and stays that.
	got = &router.Config{}
	if err := r.Set(nil); err != nil || got != nil {
		t.Errorf("Set(nil) reached the router as %+v, %v", got, err)
	}

	// 6net's own head names the overlay and nothing else: nothing is removed.
	own := &router.Config{
		LocalAddrs: prefixes("fd06:6e7:0:1::1/128", "fd06:6e7:0:2::1/128"),
		Routes:     prefixes("fd06:6e7:0:1::2/128", "fd06:6e7::53/128"),
	}
	if err := r.Set(own); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(got.LocalAddrs, own.LocalAddrs) || !slices.Equal(got.Routes, own.Routes) {
		t.Errorf("a configuration that is all the overlay's became %+v", got)
	}
}

type recordingRouter struct {
	router.Router
	set func(*router.Config)
}

func (r recordingRouter) Set(cfg *router.Config) error { r.set(cfg); return nil }

func addrs(ss ...string) []netip.Addr {
	out := make([]netip.Addr, 0, len(ss))
	for _, s := range ss {
		out = append(out, netip.MustParseAddr(s))
	}
	return out
}

// The machine's resolver is the service address in the overlay's range, and
// not 100.100.100.100, which has no route.
func TestTheMachinesResolverIsTheOverlaysServiceAddress(t *testing.T) {
	for _, tc := range []struct {
		what        string
		asked, want []netip.Addr
	}{
		{"both, as a head that hands out IPv4 has it", addrs("100.100.100.100", "fd06:6e7::53"), addrs("fd06:6e7::53")},
		{"the IPv4 one alone", addrs("100.100.100.100"), addrs("fd06:6e7::53")},
		{"the overlay's alone, as 6net's head has it", addrs("fd06:6e7::53"), addrs("fd06:6e7::53")},
		{"resolvers elsewhere", addrs("192.0.2.53", "2001:db8::53"), addrs("192.0.2.53", "2001:db8::53")},
		{"one elsewhere beside it", addrs("192.0.2.53", "100.100.100.100"), addrs("192.0.2.53", "fd06:6e7::53")},
		{"none", nil, nil},
	} {
		var got dns.OSConfig
		d := overlayDNS{recordingDNS{set: func(cfg dns.OSConfig) { got = cfg }}}
		asked := slices.Clone(tc.asked)
		if err := d.SetDNS(dns.OSConfig{Nameservers: asked}); err != nil {
			t.Fatal(err)
		}
		if !slices.Equal(got.Nameservers, tc.want) {
			t.Errorf("%s: nameservers %v became %v, want %v", tc.what, tc.asked, got.Nameservers, tc.want)
		}
		if !slices.Equal(asked, tc.asked) {
			t.Errorf("%s: the engine's own list was changed to %v", tc.what, asked)
		}
	}
}

type recordingDNS struct {
	dns.OSConfigurator
	set func(dns.OSConfig)
}

func (d recordingDNS) SetDNS(cfg dns.OSConfig) error { d.set(cfg); return nil }

// Nothing crosses the overlay interface but IPv6 between two addresses in the
// overlay's range: not from a peer to the kernel, and not from the kernel to
// a peer. What the engine had on those hooks still runs, on what is let by.
func TestOnlyTheOverlayCrossesTheInterface(t *testing.T) {
	parsed := func(version uint8, src, dst string) *packet.Parsed {
		return &packet.Parsed{
			IPVersion: version,
			Src:       netip.AddrPortFrom(netip.MustParseAddr(src), 40000),
			Dst:       netip.AddrPortFrom(netip.MustParseAddr(dst), 8081),
		}
	}
	for _, hooked := range []bool{false, true} {
		tun := &tstun.Wrapper{}
		ran := 0
		if hooked {
			was := func(*packet.Parsed, *tstun.Wrapper) filter.Response { ran++; return filter.Accept }
			tun.PreFilterPacketInboundFromWireGuard, tun.PostFilterPacketOutboundToWireGuard = was, was
		}
		overlayOnly(tun)
		for _, tc := range []struct {
			what string
			p    *packet.Parsed
			want filter.Response
		}{
			{"overlay to overlay", parsed(6, "fd06:6e7:0:1::2", "fd06:6e7:0:1::1"), filter.Accept},
			{"to the service address", parsed(6, "fd06:6e7:0:1::1", "fd06:6e7::53"), filter.Accept},
			{"a peer's IPv4 address to this node's", parsed(4, "100.64.0.2", "100.64.0.1"), filter.Drop},
			{"IPv4 to the IPv4 service address", parsed(4, "100.64.0.1", "100.100.100.100"), filter.Drop},
			{"IPv6 from outside the overlay", parsed(6, "2001:db8::2", "fd06:6e7:0:1::1"), filter.Drop},
			{"IPv6 to outside the overlay", parsed(6, "fd06:6e7:0:1::2", "2001:db8::1"), filter.Drop},
			{"neither IPv4 nor IPv6", &packet.Parsed{}, filter.Drop},
		} {
			before := ran
			for name, hook := range map[string]tstun.FilterFunc{
				"from a peer": tun.PreFilterPacketInboundFromWireGuard,
				"to a peer":   tun.PostFilterPacketOutboundToWireGuard,
			} {
				if got := hook(tc.p, tun); got != tc.want {
					t.Errorf("%s, %s (hooked before: %v): %v, want %v", tc.what, name, hooked, got, tc.want)
				}
			}
			if want := map[bool]int{true: 2, false: 0}[hooked && tc.want == filter.Accept]; ran-before != want {
				t.Errorf("%s (hooked before: %v): what was there before ran %d times, want %d", tc.what, hooked, ran-before, want)
			}
		}
	}
}

// An address outside the overlay's range is nobody's in interface mode,
// whatever the head calls its nodes.
func TestAnAddressOutsideTheOverlayIsNoPeers(t *testing.T) {
	for addr, want := range map[string]bool{
		"fd06:6e7:0:1::2":    true,
		"fd06:6e7::53":       true,
		"100.64.0.2":         false,
		"::ffff:100.64.0.2":  false,
		"2001:db8::2":        false,
		"fd06:6e8::1":        false,
		"fe80::1":            false,
		"::ffff:253.6.6.231": false,
		"fd06:6e7:0:ffff::":  true,
		"fd06:6e7:1::":       false,
	} {
		a := netip.MustParseAddr(addr)
		if got := inOverlay(netip.PrefixFrom(a, a.BitLen())); got != want {
			t.Errorf("inOverlay(%s) = %v, want %v", addr, got, want)
		}
	}
	// A range that holds the overlay's is not inside it.
	for _, wide := range []string{"fd06:6e7::/47", "fd00::/8", "::/0"} {
		if inOverlay(netip.MustParsePrefix(wide)) {
			t.Errorf("inOverlay(%s) = true", wide)
		}
	}
}
