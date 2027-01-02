package tsnode

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/wgengine/router"
)

// answeringRouter is a router that answers what it is told to, and says which kind
// of packet filter it was brought up with.
type answeringRouter struct {
	router.Router
	kind *string
	set  error
}

func (r answeringRouter) Up() error                { *r.kind = os.Getenv("TS_DEBUG_FIREWALL_MODE"); return nil }
func (r answeringRouter) Set(*router.Config) error { return r.set }

// The router may leave an address out without a word, and the engine runs on without
// it. The interface is asked, and what it has not is the start's to end on.
func TestAnInterfaceWithoutTheNodesAddressIsSaid(t *testing.T) {
	refused, unread := errors.New("the router refused"), errors.New("no such interface")
	for _, tc := range []struct {
		name   string
		want   []string // the addresses it is to have
		has    []string
		set    error
		unread error
		lacks  []string // what the error says, and nothing for none
		not    string   // what it does not
	}{
		{name: "it has them", want: []string{"fd06:6e7:0:1::a/128", "fd06:6e7:0:2::b/128"}, has: []string{"fd06:6e7:0:2::b", "fd06:6e7:0:1::a", "fe80::1"}},
		{name: "it has one", want: []string{"fd06:6e7:0:1::a/128", "fd06:6e7:0:2::b/128"}, has: []string{"fd06:6e7:0:2::b"}, lacks: []string{"fd06:6e7:0:1::a"}, not: "fd06:6e7:0:2::b"},
		{name: "it has none", want: []string{"fd06:6e7:0:1::a/128"}, lacks: []string{"fd06:6e7:0:1::a"}},
		{name: "the router says why", want: []string{"fd06:6e7:0:1::a/128"}, set: refused, lacks: []string{"fd06:6e7:0:1::a"}},
		{name: "it cannot be read", want: []string{"fd06:6e7:0:1::a/128"}, unread: unread, lacks: []string{unread.Error()}},
		{name: "the node has no place yet"},
		{name: "one outside the overlay is not for it", want: []string{"100.64.0.1/32"}},
		{name: "nor beside one of the overlay's", want: []string{"100.64.0.1/32", "fd06:6e7:0:1::a/128"}, has: []string{"fd06:6e7:0:1::a"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			said := 0
			r := &overlayRouter{
				Router: answeringRouter{set: tc.set}, logf: func(string, ...any) { said++ },
				has: func() ([]netip.Addr, error) { return addrs(tc.has...), tc.unread },
			}
			err := r.Set(&router.Config{LocalAddrs: prefixes(tc.want...)})
			lacks := r.Lacks()
			if (lacks != nil) != (tc.lacks != nil) || (said == 1) != (tc.lacks != nil) {
				t.Fatalf("lacks %v, and said so %d times", lacks, said)
			}
			if lacks == nil {
				if err != nil {
					t.Errorf("Set = %v", err)
				}
				return
			}
			if !errors.Is(err, ErrNoOverlayAddress) || !errors.Is(lacks, ErrNoOverlayAddress) {
				t.Errorf("Set = %v and lacks %v, want ErrNoOverlayAddress", err, lacks)
			}
			if noIPv6() == nil && tc.set != nil && !errors.Is(lacks, tc.set) {
				t.Errorf("lacks %v, without the router's %v", lacks, tc.set)
			}
			for _, piece := range tc.lacks {
				if !strings.Contains(lacks.Error(), piece) {
					t.Errorf("lacks %v, want it to name %s", lacks, piece)
				}
			}
			if tc.not != "" && strings.Contains(lacks.Error(), tc.not) {
				t.Errorf("lacks %v, and it has %s", lacks, tc.not)
			}
			// It is about the last it was given.
			tc.has, tc.unread = nil, nil
			for _, p := range prefixes(tc.want...) {
				tc.has = append(tc.has, p.Addr().String())
			}
			if r.Set(&router.Config{LocalAddrs: prefixes(tc.want...)}); r.Lacks() != nil {
				t.Errorf("with its addresses there it lacks %v", r.Lacks())
			}
		})
	}
}

// A router's own error is its own where the interface has the addresses.
func TestTheRoutersErrorIsAnsweredWhereTheAddressesAreThere(t *testing.T) {
	refused := errors.New("the router refused a route")
	r := &overlayRouter{Router: answeringRouter{set: refused}, logf: t.Logf, has: func() ([]netip.Addr, error) { return addrs("fd06:6e7:0:1::a"), nil }}
	if err := r.Set(&router.Config{LocalAddrs: prefixes("fd06:6e7:0:1::a/128")}); err != refused || r.Lacks() != nil {
		t.Errorf("Set = %v and lacks %v, want %v alone", err, r.Lacks(), refused)
	}
}

// The router is brought up with the kind of packet filter that asks the kernel,
// whatever the process was started with, and the process's environment is as it was.
func TestTheRouterComesUpWithNftables(t *testing.T) {
	const name = "TS_DEBUG_FIREWALL_MODE"
	for _, was := range []string{"", "iptables"} {
		t.Setenv(name, was)
		if was == "" {
			os.Unsetenv(name)
		}
		var kind string
		if err := (&overlayRouter{Router: answeringRouter{kind: &kind}, logf: t.Logf}).Up(); err != nil || kind != "nftables" {
			t.Errorf("with %q set it came up with %q (%v)", was, kind, err)
		}
		if got, had := os.LookupEnv(name); got != was || had != (was != "") {
			t.Errorf("%s was %q and is %q (%t)", name, was, got, had)
		}
	}
}

// The addresses are the interface's own, as this system lists them.
func TestAnInterfacesAddressesAreReadFromTheSystem(t *testing.T) {
	all, err := net.Interfaces()
	if err != nil {
		t.Fatal(err)
	}
	i := slices.IndexFunc(all, func(i net.Interface) bool { return i.Flags&net.FlagLoopback != 0 && i.Flags&net.FlagUp != 0 })
	if i < 0 {
		t.Skip("no loopback interface is up")
	}
	if got, err := addressesOf(all[i].Name)(); err != nil || !slices.Contains(got, netip.MustParseAddr("127.0.0.1")) {
		t.Errorf("%s has %v (%v), want 127.0.0.1 among them", all[i].Name, got, err)
	}
	if got, err := addressesOf("6net-none0")(); err == nil {
		t.Errorf("an interface that is not there has %v", got)
	}
}

// The system's IPv6 is the reason that is given where it cannot be used, before the
// router's own, which is what comes of it. Where the interface cannot be read, what the
// router answered is said beside that.
func TestWhyTheAddressIsNotThere(t *testing.T) {
	was := checkIPv6
	t.Cleanup(func() { checkIPv6 = was })
	off, refused, unread := errors.New("turned off by the test"), errors.New("the router refused"), errors.New("no such interface")
	var has error
	r := &overlayRouter{Router: answeringRouter{set: refused}, logf: t.Logf, has: func() ([]netip.Addr, error) { return nil, has }}
	given := func() error {
		r.Set(&router.Config{LocalAddrs: prefixes("fd06:6e7:0:1::a/128")})
		return r.Lacks()
	}
	checkIPv6 = func() error { return off }
	if err := given(); !errors.Is(err, off) || errors.Is(err, refused) {
		t.Errorf("without IPv6 it lacks %v, want %v for the reason", err, off)
	}
	checkIPv6 = func() error { return nil }
	if err := given(); !errors.Is(err, refused) {
		t.Errorf("with IPv6 it lacks %v, want %v for the reason", err, refused)
	}
	has = unread
	if err := given(); !errors.Is(err, ErrNoOverlayAddress) || !errors.Is(err, unread) || !errors.Is(err, refused) {
		t.Errorf("unread it lacks %v, want %v and %v in it", err, unread, refused)
	}
}

// A node that came up with no address and is given one has it once its interface has:
// until then the address is no grant, and the start that waited for it ends.
func TestAnAddressTheInterfaceDidNotTakeIsNotAdopted(t *testing.T) {
	lacks := ErrNoOverlayAddress
	n := &Node{iface: "6net0", lacks: func() error { return lacks }, status: func(context.Context) (*ipnstate.Status, error) {
		return &ipnstate.Status{Self: &ipnstate.PeerStatus{TailscaleIPs: addrs("fd06:6e7:0:1::a")}}, nil
	}}
	if got, err := n.AdoptAddresses(t.Context()); !errors.Is(err, ErrNoOverlayAddress) || errors.Is(err, ErrNoAddress) || got != nil || len(n.grants) != 0 {
		t.Errorf("AdoptAddresses = %v, %v, with the grants %v, want ErrNoOverlayAddress and none", got, err, n.grants)
	}
	lacks = nil
	if got, err := n.AdoptAddresses(t.Context()); err != nil || len(got) != 1 || len(n.grants) != 1 {
		t.Errorf("with the address there AdoptAddresses = %v, %v, with the grants %v", got, err, n.grants)
	}
}

// heldRouter comes up when it is let.
type heldRouter struct {
	router.Router
	in, let chan struct{}
}

func (r heldRouter) Up() error { close(r.in); <-r.let; return nil }

// Two routers that come up at once leave the process's environment as it was.
func TestTwoRoutersAtOnceLeaveTheEnvironmentAsItWas(t *testing.T) {
	const name = "TS_DEBUG_FIREWALL_MODE"
	t.Setenv(name, "")
	os.Unsetenv(name)
	var held [2]heldRouter
	var up [2]chan error
	for i := range held {
		held[i], up[i] = heldRouter{in: make(chan struct{}), let: make(chan struct{})}, make(chan error, 1)
		go func() { up[i] <- (&overlayRouter{Router: held[i], logf: t.Logf}).Up() }()
		select {
		case <-held[i].in:
		case <-time.After(200 * time.Millisecond): // the second waits for the first
		}
	}
	for i := range held {
		close(held[i].let)
		if err := <-up[i]; err != nil {
			t.Error(err)
		}
	}
	if got, had := os.LookupEnv(name); had {
		t.Errorf("%s was not set and is %q", name, got)
	}
}
