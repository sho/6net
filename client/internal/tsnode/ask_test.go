package tsnode

import (
	"net/netip"
	"testing"

	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"tailscale.com/net/packet"
	"tailscale.com/types/ipproto"
	"tailscale.com/wgengine/filter"
)

// An answer is taken from the node that was asked and from no other, and is
// passed on to the filters after it, as a "rejected" notice is.
func TestAnAnswerIsTakenFromTheNodeThatWasAsked(t *testing.T) {
	asked, answered := questions.begin(refusalCedar)
	defer questions.end(asked)
	hears := func(by netip.Addr, repeats [8]byte) bool {
		pong := packet.TSMPPongReply{
			IPHeader: packet.IP6Header{IPProto: ipproto.TSMP, Src: by, Dst: refusalMac}, Data: repeats,
		}
		p := parsed(packet.Generate(pong, nil))
		if res := rejectedLogger(nil)(&p, nil); res != filter.Accept {
			t.Fatalf("the answer was not passed on: %v", res)
		}
		select {
		case <-answered:
			return true
		default:
			return false
		}
	}
	other := asked
	other[0]++
	if hears(refusalCedar, other) {
		t.Error("the answer to another question was taken")
	}
	if hears(refusalMac, asked) {
		t.Error("another node's answer was taken")
	}
	if !hears(refusalCedar, asked) {
		t.Error("the answer was not heard")
	}
	// It can come twice, as the question can be asked twice.
	hears(refusalCedar, asked)
}

func TestNobodyIsAskedWithoutANetstackOrAnAddress(t *testing.T) {
	if (&Node{}).Ask(t.Context(), refusalMac, refusalCedar) {
		t.Error("a node with no netstack had an answer")
	}
	m := newInMemory(t)
	node := &Node{under: func() (*stack.Stack, error) { return m.stack, nil }}
	if node.Ask(t.Context(), netip.Addr{}, refusalCedar) || node.Ask(t.Context(), refusalMac, netip.Addr{}) {
		t.Error("an address that is none had an answer")
	}
}
