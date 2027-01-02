package enroll

import (
	"context"
	"net"
	"net/netip"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// reached is a node whose engine dials a listener on this machine whatever
// it is asked for, and says what it was asked for.
func reached(t *testing.T) (*tsnode.Node, *[]netip.AddrPort) {
	t.Helper()
	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { target.Close() })
	go func() {
		for {
			c, err := target.Accept()
			if err != nil {
				return
			}
			t.Cleanup(func() { c.Close() })
		}
	}()
	var asked []netip.AddrPort
	node := tsnode.Seamed(func(_ context.Context, _ netip.Addr, dst netip.AddrPort) (net.Conn, error) {
		asked = append(asked, dst)
		return net.Dial("tcp", target.Addr().String())
	}, nil, tsnode.Options{})
	t.Cleanup(node.Close)
	node.SetGrants([]tsnode.Grant{{Org: "org", Address: netip.MustParseAddr("fd06:6e7:0:1:1::2")}})
	return node, &asked
}

// The dial of a client made for a gateway reaches that gateway by the node's
// own channel to the platform, which is not held to the node's rules, and
// reaches anything else by a connection that is. The client is handed to
// embedding programs: a request one of them makes with it to a peer is a
// connection like any other the node opens.
func TestTheDialerExemptsTheGatewayItWasMadeForAndNothingElse(t *testing.T) {
	const gateway, peer, otherPort = "[fd06:6e7:0:1:1::1]:443", "[fd06:6e7:0:1:1::3]:443", "[fd06:6e7:0:1:1::1]:8443"
	node, asked := reached(t)
	dial := Dialer(node, netip.MustParseAddrPort(gateway))

	for _, c := range []struct {
		name, addr string
		held       bool
	}{
		{"the gateway", gateway, false},
		{"a peer on the gateway's port", peer, true},
		{"the gateway's address on another port", otherPort, true},
	} {
		conn, err := dial(context.Background(), "tcp", c.addr)
		if err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		defer conn.Close()
		if got := tsnode.Held(conn); got != c.held {
			t.Errorf("%s: held to the node's rules %t, want %t", c.name, got, c.held)
		}
	}
	if len(*asked) != 3 {
		t.Fatalf("the engine was asked for %v", *asked)
	}

	// The exemption is the address the dial was made with, and moves with
	// it: the same node's dial for another gateway holds the first.
	moved := Dialer(node, netip.MustParseAddrPort(peer))
	for addr, held := range map[string]bool{gateway: true, peer: false} {
		conn, err := moved(context.Background(), "tcp", addr)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		if got := tsnode.Held(conn); got != held {
			t.Errorf("a dial made for %s, to %s: held %t, want %t", peer, addr, got, held)
		}
	}

	if _, err := dial(context.Background(), "udp", gateway); err == nil || !strings.Contains(err.Error(), "tcp") {
		t.Errorf("a network that is not tcp: %v", err)
	}
	if _, err := dial(context.Background(), "tcp", "gateway.example:443"); err == nil {
		t.Error("a name was dialled")
	}
}

// Mothership's hop is made for the gateway the node was enrolled through, and
// its dial exempts that address.
func TestMothershipsHopExemptsTheGatewayOfItsEnvironment(t *testing.T) {
	const gateway, peer = "[fd06:6e7:0:1:1::1]:443", "[fd06:6e7:0:1:1::3]:443"
	node, _ := reached(t)
	at := netip.MustParseAddrPort(gateway)
	node = tsnode.SeamedNaming(node, []netip.Addr{at.Addr().Next()}, func() []netip.Addr { return []netip.Addr{at.Addr()} })
	_, hop, err := Mothership(t.Context(), &Env{GatewayAddr: at, GatewayInsecure: true}, state.Node{}, node, nil)
	if err != nil {
		t.Fatal(err)
	}
	for addr, held := range map[string]bool{gateway: false, peer: true} {
		conn, err := hop.dial(context.Background(), "tcp", addr)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		if got := tsnode.Held(conn); got != held {
			t.Errorf("the hop's dial to %s: held %t, want %t", addr, got, held)
		}
	}
}
