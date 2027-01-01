package tsnode

import (
	"net/netip"
	"slices"

	"tailscale.com/net/dns"
	"tailscale.com/net/packet"
	"tailscale.com/net/tsaddr"
	"tailscale.com/net/tstun"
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
// routes.
type overlayRouter struct{ router.Router }

func (r overlayRouter) Set(cfg *router.Config) error {
	return r.Router.Set(overlayConfig(cfg))
}

// overlayConfig is cfg without the addresses and routes that are outside the
// overlay's range. A nil cfg, which shuts the router down, stays nil.
func overlayConfig(cfg *router.Config) *router.Config {
	if cfg == nil {
		return nil
	}
	only := *cfg
	only.LocalAddrs = keepOverlay(cfg.LocalAddrs)
	only.Routes = keepOverlay(cfg.Routes)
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
