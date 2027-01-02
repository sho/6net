package tsnode

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"

	"tailscale.com/net/dns"
	"tailscale.com/net/packet"
	"tailscale.com/net/tsaddr"
	"tailscale.com/net/tstun"
	"tailscale.com/types/logger"
	"tailscale.com/wgengine/filter"
	"tailscale.com/wgengine/router"
)

// Interface mode puts the overlay on the machine and nothing else.
//
// 6net is IPv6 only, and its addresses are all in one range, which is the
// range the overlay ingress filter (ingress.go) is about. The engine carries
// whatever the head names. Here, between the engine and the machine, what is
// not the overlay's is taken out, whatever the head said:
//
//   - the interface gets only the node's addresses in the overlay's range;
//   - only routes inside that range point into it;
//   - the machine's resolver is the service address in that range
//     (fd06:6e7::53), and not 100.100.100.100, which has no route;
//   - and a packet crosses the interface, either way, only if it is IPv6 with
//     both its addresses in that range.
//
// 6net's own head names nothing else. In userspace mode the addresses are
// inside the process, on no interface of the machine's.

// inOverlay says whether p is an address or a route inside the overlay's
// range.
func inOverlay(p netip.Prefix) bool {
	overlay := tsaddr.TailscaleULARange()
	return p.IsValid() && p.Addr().Is6() && !p.Addr().Is4In6() &&
		p.Bits() >= overlay.Bits() && overlay.Contains(p.Addr())
}

// overlayRouter is the OS router, given only the overlay's addresses and
// routes. It can be closed whether or not it came up.
type overlayRouter struct {
	router.Router
	logf logger.Logf
	// up says that Up has succeeded. Close may come from another goroutine
	// than Up: the engine closes itself on one of its own when its device goes.
	up atomic.Bool
	// has is the addresses that the interface has, and nil where nobody asks.
	has func() ([]netip.Addr, error)
	// lacks is what Set found last: why the interface has not every address it was
	// to have, or nil.
	lacks atomic.Pointer[error]
}

// Up brings the router up with nftables for its kind of packet filter. The engine
// adds no rules to the machine's (interfacePrefs), so the kind decides one thing
// alone: how the router learns whether the machine has IPv6. This kind asks the
// kernel. The other wants ip6tables to be installed as well, and without it leaves
// the overlay's addresses and routes out.
//
// The engine takes the kind from the environment, and only here, where the router
// makes what it works with. Routers of one process come up one after the other, so
// that each puts back what the process had.
func (r *overlayRouter) Up() error {
	comingUp.Lock()
	defer comingUp.Unlock()
	defer setFor("TS_DEBUG_FIREWALL_MODE", "nftables")()
	err := r.Router.Up()
	if err == nil {
		r.up.Store(true)
	}
	return err
}

// comingUp is held while a router comes up.
var comingUp sync.Mutex

// setFor sets a variable of this process's environment until what it answers is
// called.
func setFor(name, value string) (restore func()) {
	was, had := os.LookupEnv(name)
	os.Setenv(name, value)
	return func() {
		if had {
			os.Setenv(name, was)
		} else {
			os.Unsetenv(name)
		}
	}
}

// ErrNoOverlayAddress is an overlay interface that has not an address of the node's.
var ErrNoOverlayAddress = errors.New("the overlay interface has not this node's address")

// Set is the router's, and then asks the interface itself for the addresses: the
// router leaves out without a word what it takes the machine not to support, and the
// engine goes on to Running whatever Set answers. Lacks has it for the start.
func (r *overlayRouter) Set(cfg *router.Config) error {
	only := overlayConfig(cfg)
	err := r.Router.Set(only)
	var lacks error
	if only != nil && len(only.LocalAddrs) != 0 && r.has != nil {
		lacks = r.missing(only.LocalAddrs, err)
	}
	if lacks == nil {
		r.lacks.Store(nil)
		return err
	}
	r.lacks.Store(&lacks)
	r.logf("tsnode: %v", lacks)
	return lacks
}

// Lacks is why the interface has not every address of the node's, or nil.
func (r *overlayRouter) Lacks() error {
	if lacks := r.lacks.Load(); lacks != nil {
		return *lacks
	}
	return nil
}

// missing is the error for those of want that the interface has not. set is what the
// router answered when it was given them.
func (r *overlayRouter) missing(want []netip.Prefix, set error) error {
	has, err := r.has()
	if err != nil {
		return errors.Join(fmt.Errorf("%w: what it has cannot be read: %w", ErrNoOverlayAddress, err), set)
	}
	var not []string
	for _, p := range want {
		if !slices.Contains(has, p.Addr()) {
			not = append(not, p.Addr().String())
		}
	}
	if len(not) == 0 {
		return nil
	}
	lacks := fmt.Errorf("%w %s", ErrNoOverlayAddress, strings.Join(not, ", "))
	switch why := CheckIPv6(); {
	case why != nil:
		return fmt.Errorf("%w: %w", lacks, why)
	case set != nil:
		return fmt.Errorf("%w: %w", lacks, set)
	}
	return lacks
}

// addressesOf answers the addresses that the interface of that name has.
func addressesOf(name string) func() ([]netip.Addr, error) {
	return func() ([]netip.Addr, error) {
		iface, err := net.InterfaceByName(name)
		if err != nil {
			return nil, err
		}
		held, err := iface.Addrs()
		if err != nil {
			return nil, err
		}
		var out []netip.Addr
		for _, a := range held {
			if p, err := netip.ParsePrefix(a.String()); err == nil {
				out = append(out, p.Addr().WithZone("").Unmap())
			}
		}
		return out, nil
	}
}

// Close closes the router. A start that fails closes one that has not come up,
// and on Linux the engine's router makes what its Close works with in Up. So a
// Close that panics then is an error, and the start ends with what stopped it.
// Where it panics, Up stopped before it added a rule, an address or a route, and
// the interface goes with its device. One that did come up has what it needs,
// and its panic is not caught.
func (r *overlayRouter) Close() (err error) {
	if !r.up.Load() {
		defer func() {
			if p := recover(); p != nil {
				err = fmt.Errorf("closing a router that did not come up: %v", p)
				r.logf("tsnode: %v", err)
			}
		}()
	}
	return r.Router.Close()
}

// overlayConfig is cfg without the addresses and routes that are outside the
// overlay's range, and without a kind of packet filter: the engine adds no
// rules to the machine's (interfacePrefs), so the router keeps the kind it came
// up with. A nil cfg, which shuts the router down, stays nil.
func overlayConfig(cfg *router.Config) *router.Config {
	if cfg == nil {
		return nil
	}
	only := *cfg
	only.LocalAddrs = keepOverlay(cfg.LocalAddrs)
	only.Routes = keepOverlay(cfg.Routes)
	only.NetfilterKind = ""
	return &only
}

func keepOverlay(prefixes []netip.Prefix) []netip.Prefix {
	if prefixes == nil {
		return nil
	}
	kept := make([]netip.Prefix, 0, len(prefixes))
	for _, p := range prefixes {
		if inOverlay(p) {
			kept = append(kept, p)
		}
	}
	return kept
}

// overlayDNS is the OS DNS configurator, told of the service address in the
// overlay's range wherever the engine names the IPv4 one.
type overlayDNS struct{ dns.OSConfigurator }

func (d overlayDNS) SetDNS(cfg dns.OSConfig) error {
	cfg.Nameservers = overlayResolvers(cfg.Nameservers)
	return d.OSConfigurator.SetDNS(cfg)
}

// overlayResolvers is nameservers with the engine's IPv4 service address
// replaced by its IPv6 one, once. The engine answers both with the same
// resolver, and only the second has a route. Any other nameserver is some
// resolver elsewhere, reached as the machine reaches anything, and is kept.
func overlayResolvers(nameservers []netip.Addr) []netip.Addr {
	four, six := tsaddr.TailscaleServiceIP(), tsaddr.TailscaleServiceIPv6()
	if !slices.Contains(nameservers, four) {
		return nameservers
	}
	out := make([]netip.Addr, 0, len(nameservers))
	for _, ns := range nameservers {
		if ns == four {
			ns = six
		}
		if !slices.Contains(out, ns) {
			out = append(out, ns)
		}
	}
	return out
}

// crossesOverlay says whether p may cross the overlay interface: IPv6, from
// an address in the overlay's range to another.
func crossesOverlay(p *packet.Parsed) bool {
	overlay := tsaddr.TailscaleULARange()
	return p.IPVersion == 6 && overlay.Contains(p.Src.Addr()) && overlay.Contains(p.Dst.Addr())
}

// overlayOnly has tun drop every packet that is not the overlay's: what a
// peer sent, before the engine's filter and before the kernel sees it, and
// what this machine sent, after the filter and before it is sealed for a
// peer. What the engine had there before still runs, after this.
//
// The engine's own packets are not judged here: its pings and its key
// announcements are handled before the first hook, and what it sends itself
// passes neither.
func overlayOnly(tun *tstun.Wrapper) {
	guard := func(next tstun.FilterFunc) tstun.FilterFunc {
		return func(p *packet.Parsed, w *tstun.Wrapper) filter.Response {
			if !crossesOverlay(p) {
				return filter.Drop
			}
			if next != nil {
				return next(p, w)
			}
			return filter.Accept
		}
	}
	tun.PreFilterPacketInboundFromWireGuard = guard(tun.PreFilterPacketInboundFromWireGuard)
	tun.PostFilterPacketOutboundToWireGuard = guard(tun.PostFilterPacketOutboundToWireGuard)
}
