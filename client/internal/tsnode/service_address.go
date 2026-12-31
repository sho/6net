package tsnode

// The engine has an address of its own on the machine it runs on, the service
// address: 100.100.100.100 and fd06:6e7::53. 6net uses it for names and for
// nothing else, so of what the machine sends there the node lets only DNS
// through to the engine.
//
// The rule is here and not in a build tag, so that it holds in every build:
// the client's, a plain one, and that of any product that starts its node
// through this package or client/sixnet.

import (
	"tailscale.com/net/packet"
	"tailscale.com/net/tsaddr"
	"tailscale.com/net/tstun"
	"tailscale.com/types/ipproto"
	"tailscale.com/wgengine/filter"
	"tailscale.com/wgengine/netstack/gro"
)

// onlyNames puts the rule in front of what the netstack takes from the
// machine (netstack.Impl.handleLocalPackets), so it comes after
// netstack.Create, which installs that. It is a plain write that the TUN's
// reader does not wait for, so it comes before the machine's first packet: in
// interface mode, before the TUN is started.
func onlyNames(tun *tstun.Wrapper) {
	next := tun.PreFilterPacketOutboundToWireGuardNetstackIntercept
	tun.PreFilterPacketOutboundToWireGuardNetstackIntercept = func(p *packet.Parsed, w *tstun.Wrapper, g *gro.GRO) (filter.Response, *gro.GRO) {
		if toServiceAddress(p) && !isDNS(p) {
			return filter.DropSilently, g
		}
		if next == nil {
			return filter.Accept, g
		}
		return next(p, w, g)
	}
}

func toServiceAddress(p *packet.Parsed) bool {
	dst := p.Dst.Addr()
	return dst == tsaddr.TailscaleServiceIP() || dst == tsaddr.TailscaleServiceIPv6()
}

// isDNS names what may pass, so that a packet whose ports cannot be read (a
// later fragment, an extension header) does not. The TUN answers a ping of the
// service address before it asks this.
func isDNS(p *packet.Parsed) bool {
	return (p.IPProto == ipproto.UDP || p.IPProto == ipproto.TCP) && p.Dst.Port() == 53
}
