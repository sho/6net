package serve

import (
	"context"
	"net"
	"net/http"
	"net/netip"
	"testing"

	"github.com/sho/6net/client/internal/tsnode"
)

// The client an extension is handed (Binding.HTTP) is the client of the
// gateway in the document in force. Its connection to that gateway is the
// node's own channel to the platform and is not held to the node's rules;
// its connection to anything else is held like any other the node opens. A
// document that names another gateway makes another client, and what is
// exempt is then the new address and no longer the old.
func TestADocumentThatMovesTheGatewayMovesWhatIsExemptAndExemptsNothingElse(t *testing.T) {
	const first, second, peer = "fd06:6e7:0:1::1", "fd06:6e7:0:1::2", "fd06:6e7:0:1::a"
	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer target.Close()
	go func() {
		for {
			c, err := target.Accept()
			if err != nil {
				return
			}
			t.Cleanup(func() { c.Close() })
		}
	}()
	node := tsnode.Seamed(func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		return net.Dial("tcp", target.Addr().String())
	}, nil, tsnode.Options{})
	defer node.Close()
	node.SetGrants([]tsnode.Grant{{Org: "org", Address: netip.MustParseAddr(peer)}})

	a, _ := testGateway(t, first, 443, func(http.ResponseWriter, *http.Request) {})
	b, _ := testGateway(t, second, 443, func(http.ResponseWriter, *http.Request) {})
	g := &liveGateway{dialTo: gatewayDial(node)}

	held := func(client *http.Client, addr string) bool {
		t.Helper()
		conn, err := client.Transport.(*http.Transport).DialContext(t.Context(), "tcp", addr)
		if err != nil {
			t.Fatalf("%s: %v", addr, err)
		}
		defer conn.Close()
		return tsnode.Held(conn)
	}
	check := func(when string, client *http.Client, want map[string]bool) {
		t.Helper()
		for addr, w := range want {
			if got := held(client, addr); got != w {
				t.Errorf("%s, a connection to %s: held to the node's rules %t, want %t", when, addr, got, w)
			}
		}
	}
	at := func(ip string, port string) string { return net.JoinHostPort(ip, port) }

	ep, err := g.prepare(a)
	if err != nil {
		t.Fatal(err)
	}
	g.publish(ep)
	check("under the first document", g.current.Load().client, map[string]bool{
		at(first, "443"):  false,
		at(second, "443"): true,
		at(peer, "443"):   true,
		at(first, "8443"): true,
	})

	next, err := g.prepare(b)
	if err != nil {
		t.Fatal(err)
	}
	g.publish(next)
	check("under a document that moved the gateway", g.current.Load().client, map[string]bool{
		at(second, "443"): false,
		at(first, "443"):  true,
		at(peer, "443"):   true,
	})
}
