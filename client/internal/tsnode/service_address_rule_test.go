package tsnode

import (
	"net/netip"
	"testing"

	"tailscale.com/net/packet"
	"tailscale.com/net/tstun"
	"tailscale.com/types/ipproto"
	"tailscale.com/wgengine/filter"
	"tailscale.com/wgengine/netstack/gro"
)

// The rule packet by packet: what is dropped, what goes on, and that a packet
// to any other address is none of its business.
func TestTheServiceAddressRulePacketByPacket(t *testing.T) {
	const passed = filter.Response(99) // an answer only the next hook gives
	peers := []netip.Addr{netip.MustParseAddr("100.64.0.7"), netip.MustParseAddr("fd06:6e7::7")}
	for i, service := range serviceAddresses() {
		for _, c := range []struct {
			to    netip.Addr
			proto ipproto.Proto
			port  uint16
			want  filter.Response
		}{
			{service, ipproto.UDP, 53, passed},
			{service, ipproto.TCP, 53, passed},
			{service, ipproto.UDP, 80, filter.DropSilently},
			{service, ipproto.TCP, 80, filter.DropSilently},
			{service, ipproto.SCTP, 53, filter.DropSilently},
			{service, ipproto.Fragment, 53, filter.DropSilently}, // the port is the packet's before it
			{service, ipproto.Unknown, 53, filter.DropSilently},
			{peers[i], ipproto.TCP, 443, passed},
			{peers[i], ipproto.UDP, 443, passed},
			{peers[i], ipproto.Fragment, 0, passed},
		} {
			tun := &tstun.Wrapper{PreFilterPacketOutboundToWireGuardNetstackIntercept: func(*packet.Parsed, *tstun.Wrapper, *gro.GRO) (filter.Response, *gro.GRO) {
				return passed, nil
			}}
			onlyNames(tun)
			p := &packet.Parsed{IPProto: c.proto, Dst: netip.AddrPortFrom(c.to, c.port)}
			if got, _ := tun.PreFilterPacketOutboundToWireGuardNetstackIntercept(p, tun, nil); got != c.want {
				t.Errorf("%v to %v port %d: %v, want %v", c.proto, c.to, c.port, got, c.want)
			}
		}
	}
}
