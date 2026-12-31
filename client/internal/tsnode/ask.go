package tsnode

import (
	"context"
	"crypto/rand"
	"net/netip"
	"sync"
	"time"

	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"tailscale.com/net/packet"
	"tailscale.com/types/ipproto"
)

// askAgain is how often a question is repeated until it is answered: a question
// can be lost as anything else can.
const askAgain = 250 * time.Millisecond

// overlayNIC is the one interface of the node's netstack (netstack.Create).
const overlayNIC tcpip.NICID = 1

// Ask reports whether the node at far answered before ctx ended. The question
// leaves from from, which is this node's address in an organization that far is
// in too, and by the netstack, behind whatever the netstack had queued for far
// before it. So an answer says that all of that has had its turn.
//
// The question is a TSMP ping, which a node's engine answers itself: before it
// asks its rules, so no rule has to let this node in there, and whatever that
// node runs.
//
// The engine has a ping of its own (LocalBackend.Ping), and it is not used. It
// leaves from the node's first address whoever is asked, and a peer in another
// organization is not told of that address, so its engine drops it. And it does
// not go by the netstack, so it can overtake what is queued there.
//
// A node with an interface has no connections in a netstack, and nobody answers
// it.
func (n *Node) Ask(ctx context.Context, from, far netip.Addr) bool {
	if n.under == nil || !from.Is6() || !far.Is6() {
		return false
	}
	under, err := n.under()
	if err != nil {
		return false
	}
	question, answered := questions.begin(far)
	defer questions.end(question)
	again := time.NewTicker(askAgain)
	defer again.Stop()
	for {
		if err := sendPing(under, from, far, question); err != nil {
			return false
		}
		select {
		case <-answered:
			return true
		case <-ctx.Done():
			return false
		case <-again.C:
		}
	}
}

// sendPing has s send one TSMP ping: the type, and the eight bytes that the
// answer repeats.
func sendPing(s *stack.Stack, from, far netip.Addr, question [8]byte) tcpip.Error {
	route, err := s.FindRoute(overlayNIC, tcpip.AddrFrom16(from.As16()), tcpip.AddrFrom16(far.As16()), header.IPv6ProtocolNumber, false)
	if err != nil {
		return err
	}
	defer route.Release()
	pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{
		ReserveHeaderBytes: int(route.MaxHeaderLength()),
		Payload:            buffer.MakeWithData(append([]byte{byte(packet.TSMPTypePing)}, question[:]...)),
	})
	defer pkt.DecRef()
	return route.WritePacket(stack.NetworkHeaderParams{
		Protocol: tcpip.TransportProtocolNumber(ipproto.TSMP), TTL: route.DefaultTTL(),
	}, pkt)
}

// questions is every question of this process that waits for its answer. It is
// one for all its nodes: a question is eight random bytes, and the hook that
// hears the answers (rejectedLogger) is the engine's and knows no Node.
var questions asking

type asking struct {
	mu   sync.Mutex
	open map[[8]byte]question
}

type question struct {
	of       netip.Addr
	answered chan struct{}
}

func (a *asking) begin(far netip.Addr) (asked [8]byte, answered <-chan struct{}) {
	_, _ = rand.Read(asked[:])
	q := question{of: far, answered: make(chan struct{})}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.open == nil {
		a.open = map[[8]byte]question{}
	}
	a.open[asked] = q
	return asked, q.answered
}

func (a *asking) end(asked [8]byte) {
	a.mu.Lock()
	defer a.mu.Unlock()
	delete(a.open, asked)
}

// answered hears an answer from an address. One that nobody waits for, or that
// another address gives, is nothing.
func (a *asking) answered(by netip.Addr, asked [8]byte) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if q, ok := a.open[asked]; ok && q.of == by {
		delete(a.open, asked)
		close(q.answered)
	}
}
