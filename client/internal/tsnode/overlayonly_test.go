package tsnode

import (
	"errors"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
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
		// The router keeps the kind of packet filter it came up with.
		NetfilterKind: "nftables",
	}
	was := *asked
	was.LocalAddrs, was.Routes = slices.Clone(asked.LocalAddrs), slices.Clone(asked.Routes)

	var got *router.Config
	r := &overlayRouter{Router: recordingRouter{set: func(cfg *router.Config) { got = cfg }}}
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
	if got.NetfilterKind != "" {
		t.Errorf("the router is asked for the packet filter %q, want the one it has", got.NetfilterKind)
	}
	// The engine compares what it asked with what it asks next.
	if !slices.Equal(asked.LocalAddrs, was.LocalAddrs) || !slices.Equal(asked.Routes, was.Routes) || asked.NetfilterKind != was.NetfilterKind {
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

// A router that did not come up is closed all the same, by whoever gets to it
// first: what its Close trips over is an error, and not the end of the
// process. One that came up is closed as it is.
func TestARouterThatDidNotComeUpCanBeClosed(t *testing.T) {
	noFilter := errors.New("no packet filter")
	closes := errors.New("the close's own")
	for _, tc := range []struct {
		what      string
		start     bool // whether Up is asked for at all
		up, close error
		panics    bool
		want      string // of Close's error
		through   bool   // Close's panic is the caller's
	}{
		{what: "never asked to come up", panics: true, want: "did not come up: no runner"},
		{what: "failed to come up", start: true, up: noFilter, panics: true, want: "did not come up: no runner"},
		{what: "failed, and closes", start: true, up: noFilter, close: closes, want: closes.Error()},
		{what: "came up, and closes", start: true, close: closes, want: closes.Error()},
		{what: "came up, and panics", start: true, panics: true, through: true},
	} {
		t.Run(tc.what, func(t *testing.T) {
			var said atomic.Int32
			r := &overlayRouter{
				Router: startingRouter{up: tc.up, close: func() error {
					if tc.panics {
						panic("no runner")
					}
					return tc.close
				}},
				logf: func(string, ...any) { said.Add(1) },
			}
			if tc.start {
				if err := r.Up(); err != tc.up {
					t.Fatalf("Up = %v, want the router's own %v", err, tc.up)
				}
			}
			// The start that failed, and the engine on a goroutine of its own.
			var wg sync.WaitGroup
			for range 2 {
				wg.Go(func() {
					defer func() {
						if p := recover(); (p != nil) != tc.through {
							t.Errorf("Close panicked with %v, want it to: %t", p, tc.through)
						}
					}()
					if err := r.Close(); err == nil || !strings.Contains(err.Error(), tc.want) {
						t.Errorf("Close = %v, want %q", err, tc.want)
					}
				})
			}
			wg.Wait()
			if caught := tc.panics && !tc.through; (said.Load() == 2) != caught {
				t.Errorf("said %d times, want it said of each panic that was caught: %t", said.Load(), caught)
			}
		})
	}
}

// Close may come while Up is still being answered. For the race detector.
func TestARouterCanBeClosedAsItComesUp(t *testing.T) {
	r := &overlayRouter{Router: startingRouter{close: func() error { return nil }}, logf: t.Logf}
	var wg sync.WaitGroup
	wg.Go(func() { r.Up() })
	wg.Go(func() { r.Close() })
	wg.Wait()
}

type startingRouter struct {
	router.Router
	up    error
	close func() error
}

func (r startingRouter) Up() error    { return r.up }
func (r startingRouter) Close() error { return r.close() }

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
