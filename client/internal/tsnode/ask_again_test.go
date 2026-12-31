package tsnode

import (
	"context"
	"net/netip"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv6"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// A question that is lost is asked again.
func TestAQuestionThatIsLostIsAskedAgain(t *testing.T) {
	here, far := netip.MustParseAddr("fd06:6e7:0:1::1"), netip.MustParseAddr("fd06:6e7:0:1::9")
	link := channel.New(4, 1280, "")
	s := stack.New(stack.Options{NetworkProtocols: []stack.NetworkProtocolFactory{ipv6.NewProtocol}})
	defer s.Destroy()
	if err := s.CreateNIC(overlayNIC, link); err != nil {
		t.Fatal(err)
	}
	if err := s.AddProtocolAddress(overlayNIC, tcpip.ProtocolAddress{
		Protocol: header.IPv6ProtocolNumber, AddressWithPrefix: tcpip.AddrFrom16(here.As16()).WithPrefix(),
	}, stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv6EmptySubnet, NIC: overlayNIC}})

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	go func() {
		for sent := 1; ; sent++ {
			pkt := link.ReadContext(ctx)
			if pkt == nil {
				return
			}
			raw := pkt.ToView().AsSlice()
			if sent == 2 {
				questions.answered(far, [8]byte(raw[len(raw)-8:]))
			}
			pkt.DecRef()
		}
	}()
	node := &Node{under: func() (*stack.Stack, error) { return s, nil }}
	if !node.Ask(ctx, here, far) {
		t.Error("the question was not asked again")
	}
}
