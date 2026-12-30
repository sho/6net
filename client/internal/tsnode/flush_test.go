package tsnode

import (
	"net/netip"
	"testing"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"tailscale.com/net/packet"
	"tailscale.com/wgengine/netstack/gro"
)

// On Linux the netstack joins the segments that arrive together, connection
// by connection, and at the end of each batch it flushes them: every
// connection it holds a segment of is handed to the stack then. This is what
// fails when the gVisor pin is a version whose flush leaves one behind.
//
// It keeps connections in eight buckets, by a hash of their addresses and
// ports. 24 ports in a row are three connections in every bucket.
func TestAFlushHandsEveryConnectionToTheStack(t *testing.T) {
	const connections, first = 24, 20000

	var got delivered
	joins := gro.NewGRO()
	joins.SetDispatcher(&got)
	for i := range uint16(connections) {
		joins.Enqueue(segmentTo(first + i))
	}
	// One that was handed over before the flush was not held for it.
	if len(got) != 0 {
		t.Fatalf("%d segments reached the stack before the flush, so it does not hold %d connections", len(got), connections)
	}
	joins.Flush()

	times := map[uint16]int{}
	for _, port := range got {
		times[port]++
	}
	for i := range uint16(connections) {
		if n := times[first+i]; n != 1 {
			t.Errorf("the segment to port %d reached the stack %d times, want once", first+i, n)
		}
	}
}

// delivered is the ports of the segments a stack was handed.
type delivered []uint16

func (d *delivered) DeliverNetworkPacket(_ tcpip.NetworkProtocolNumber, pkt *stack.PacketBuffer) {
	raw := pkt.Data().AsRange().ToSlice()
	*d = append(*d, header.TCP(raw[header.IPv6MinimumSize:]).DestinationPort())
}

func (d *delivered) DeliverLinkPacket(tcpip.NetworkProtocolNumber, *stack.PacketBuffer) {}

// segmentTo is one segment of a connection that is open, with some data in
// it: one that carries none is not held to be joined.
func segmentTo(port uint16) *packet.Parsed {
	const data = 100
	from := tcpip.AddrFrom16(netip.MustParseAddr("fd06:6e7:0:1::9").As16())
	to := tcpip.AddrFrom16(netip.MustParseAddr("fd06:6e7:0:1::1").As16())

	raw := make([]byte, header.IPv6MinimumSize+header.TCPMinimumSize+data)
	header.IPv6(raw).Encode(&header.IPv6Fields{
		SrcAddr: from, DstAddr: to, HopLimit: 64,
		TransportProtocol: header.TCPProtocolNumber,
		PayloadLength:     header.TCPMinimumSize + data,
	})
	segment := header.TCP(raw[header.IPv6MinimumSize:])
	segment.Encode(&header.TCPFields{
		SrcPort: 443, DstPort: port, SeqNum: 1, AckNum: 1, WindowSize: 1024,
		DataOffset: header.TCPMinimumSize, Flags: header.TCPFlagAck,
	})
	segment.SetChecksum(^segment.CalculateChecksum(
		header.PseudoHeaderChecksum(header.TCPProtocolNumber, from, to, header.TCPMinimumSize+data)))

	p := new(packet.Parsed)
	p.Decode(raw)
	return p
}
