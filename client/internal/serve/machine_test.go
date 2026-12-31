package serve

import (
	"bufio"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/socks"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// carrying is the node as the proxy and the shared ports use it: it records
// what it was asked, binds on loopback what it was asked to bind on the
// overlay, and attributes every peer to the address it came from.
type carrying struct {
	mu       sync.Mutex
	dialled  []netip.AddrPort
	listened map[netip.AddrPort]net.Listener
	asked    int
	// own is whether every address is said to be this node's own, and held
	// what Holds was asked about.
	own  bool
	held []netip.Addr
}

func (n *carrying) Holds(_ context.Context, addr netip.Addr) (bool, error) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.held = append(n.held, addr)
	return n.own, nil
}

func (n *carrying) Ask(context.Context, netip.Addr, netip.Addr) bool { return true }

func (n *carrying) DialPeer(_ context.Context, dst netip.AddrPort) (net.Conn, error) {
	n.mu.Lock()
	n.dialled = append(n.dialled, dst)
	n.mu.Unlock()
	near, far := net.Pipe()
	go func() {
		defer far.Close()
		fmt.Fprintf(far, "a peer at %s\n", dst)
	}()
	return overlayConn{near}, nil
}

// overlayConn says where it left from, which the proxy tells its client.
type overlayConn struct{ net.Conn }

func (overlayConn) LocalAddr() net.Addr {
	return net.TCPAddrFromAddrPort(netip.MustParseAddrPort("[" + inAcme + "]:40000"))
}

func (n *carrying) Listen(addr netip.Addr, port uint16) (net.Listener, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.listened == nil {
		n.listened = map[netip.AddrPort]net.Listener{}
	}
	n.listened[netip.AddrPortFrom(addr, port)] = ln
	return ln, nil
}

func (n *carrying) WhoIs(_ context.Context, remote netip.AddrPort, _ netip.Addr) (tsnode.Peer, error) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.asked++
	return tsnode.Peer{Name: "a peer", Addresses: []netip.Addr{remote.Addr()}}, nil
}

func (n *carrying) dials() []netip.AddrPort {
	n.mu.Lock()
	defer n.mu.Unlock()
	return append([]netip.AddrPort(nil), n.dialled...)
}

func (n *carrying) whoWasAsked() int {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.asked
}

func (n *carrying) bound() []netip.AddrPort {
	n.mu.Lock()
	defer n.mu.Unlock()
	var bound []netip.AddrPort
	for at := range n.listened {
		bound = append(bound, at)
	}
	slices.SortFunc(bound, func(a, b netip.AddrPort) int { return a.Compare(b) })
	return bound
}

func (n *carrying) listener(at netip.AddrPort) net.Listener {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.listened[at]
}

func machineFor(t *testing.T, opts Options) (*machine, *carrying) {
	t.Helper()
	node := &carrying{}
	m, err := serveMachine(opts, node, func(string, ...any) {})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(m.stop)
	return m, node
}

var onLoopback = socks.Spec{Network: "tcp", Address: "127.0.0.1:0"}

func approved(port int) config.Service {
	return config.Service{Kind: "api", Org: "acme", Port: port, State: "approved"}
}

// viaProxy asks the proxy at port for target, and answers what the peer said.
func viaProxy(t *testing.T, port uint16, target netip.AddrPort) string {
	t.Helper()
	conn, err := net.Dial("tcp", netip.AddrPortFrom(netip.MustParseAddr("127.0.0.1"), port).String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))

	request := []byte{5, 1, 0 /* no password */, 5, 1 /* connect */, 0, 4}
	request = binary.BigEndian.AppendUint16(append(request, target.Addr().AsSlice()...), target.Port())
	if _, err := conn.Write(request); err != nil {
		t.Fatal(err)
	}
	reply := make([]byte, 2+4+16+2)
	if _, err := io.ReadFull(conn, reply); err != nil {
		t.Fatalf("the proxy's answer: %v", err)
	}
	if reply[1] != 0 || reply[3] != 0 {
		t.Fatalf("the proxy answered %v", reply)
	}
	said, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		t.Fatalf("through the proxy: %q, %v", said, err)
	}
	return said
}

func TestTheProxyIsStartedAndLeavesThroughTheNodesDialPeer(t *testing.T) {
	m, node := machineFor(t, Options{Socks5: onLoopback})
	if m.proxy == nil {
		t.Fatal("no proxy was started with --socks5 given")
	}

	target := netip.MustParseAddrPort("[fd06:6e7:0:1::9]:8080")
	if got := viaProxy(t, m.proxy.Port(), target); got != "a peer at [fd06:6e7:0:1::9]:8080\n" {
		t.Fatalf("through the proxy: %q", got)
	}
	if dialled := node.dials(); len(dialled) != 1 || dialled[0] != target {
		t.Fatalf("the node dialled %v", dialled)
	}

	port := m.proxy.Port()
	m.stop()
	if conn, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", port)); err == nil {
		conn.Close()
		t.Fatal("the proxy still listens after the daemon's part is stopped")
	}
}

func TestWithoutSocks5ThereIsNoProxy(t *testing.T) {
	if m, _ := machineFor(t, Options{ForwardShares: true}); m.proxy != nil {
		t.Fatal("a proxy was started without --socks5")
	}
}

func TestThePortTheProxyHoldsIsNotCarriedWhoeverSharesIt(t *testing.T) {
	m, node := machineFor(t, Options{Socks5: onLoopback, ForwardShares: true})
	held := int(m.proxy.Port())

	m.apply(context.Background(), forwardDocument(approved(held), approved(8080)))
	want := []netip.AddrPort{netip.MustParseAddrPort("[" + inAcme + "]:8080")}
	if bound := node.bound(); !slices.Equal(bound, want) {
		t.Fatalf("bound %v, want %v: port %d is the proxy's", bound, want, held)
	}
}

func TestSharedPortsAreCarriedOnlyWithForwardShares(t *testing.T) {
	// A program on this machine, on a port nothing else holds.
	program, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer program.Close()
	go func() {
		for {
			conn, err := program.Accept()
			if err != nil {
				return
			}
			io.WriteString(conn, "the program on this machine\n")
			conn.Close()
		}
	}()
	port := program.Addr().(*net.TCPAddr).Port
	document := forwardDocument(approved(port))

	without, quiet := machineFor(t, Options{Socks5: onLoopback})
	without.apply(context.Background(), document)
	if bound := quiet.bound(); len(bound) != 0 {
		t.Fatalf("bound %v without --forward-shares", bound)
	}

	with, node := machineFor(t, Options{ForwardShares: true})
	with.apply(context.Background(), document)
	at := netip.MustParseAddrPort(fmt.Sprintf("[%s]:%d", inAcme, port))
	ln := node.listener(at)
	if ln == nil {
		t.Fatalf("bound %v, want %v", node.bound(), at)
	}
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	if said, err := bufio.NewReader(conn).ReadString('\n'); err != nil || !strings.HasPrefix(said, "the program on this machine") {
		t.Fatalf("through the share: %q, %v", said, err)
	}
	// The head was asked who the peer is before it was let in, and the node
	// whether the peer is itself.
	if asked := node.whoWasAsked(); asked != 1 {
		t.Fatalf("the node was asked who the peer is %d times, want once", asked)
	}
	from := netip.MustParseAddrPort(conn.LocalAddr().String()).Addr()
	node.mu.Lock()
	held := slices.Clone(node.held)
	node.own = true
	node.mu.Unlock()
	if !slices.Equal(held, []netip.Addr{from}) {
		t.Fatalf("the node was asked whether it holds %v, want the peer's address %s", held, from)
	}

	// A connection the node says is from itself is not carried, and is reset.
	// The node is not asked until the dial has returned: a reset that came
	// first is what the dial would fail with.
	node.mu.Lock()
	itself, err := net.Dial("tcp", ln.Addr().String())
	node.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	defer itself.Close()
	_ = itself.SetDeadline(time.Now().Add(5 * time.Second))
	if said, err := io.ReadAll(itself); err == nil || errors.Is(err, os.ErrDeadlineExceeded) || len(said) != 0 {
		t.Fatalf("a connection from the node's own address read %q and then %v (nil is the end of the stream), want a reset", said, err)
	}
	if asked := node.whoWasAsked(); asked != 1 {
		t.Fatalf("the head was asked about the node itself")
	}

	with.stop()
	if conn, err := net.Dial("tcp", ln.Addr().String()); err == nil {
		conn.Close()
		t.Fatal("a shared port still accepts after the daemon's part is stopped")
	}
}

// The daemon itself starts both and gives each document to the shares: the
// same node, the same loop, with nothing stood in for either.
func TestTheDaemonStartsTheProxyAndCarriesWhatTheDocumentShares(t *testing.T) {
	const gatewayAddr, own = "fd06:6e7:0:1::1", "fd06:6e7:0:1::a"

	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	node := tsnodetest.GatewayNode(t, ctx, []string{own}, []string{gatewayAddr})
	defer node.Close()
	if _, err := node.AdoptAddresses(ctx); err != nil {
		t.Fatal(err)
	}

	var gateway config.Gateway
	gateway, server := testGateway(t, gatewayAddr, 443, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case config.Path:
			if r.URL.Query().Get("since") == "" {
				json.NewEncoder(w).Encode(config.Document{RendererVersion: config.RendererVersion, Revision: 1, Gateway: gateway,
					Grants:   []tsnode.ConfigGrant{{Org: "first", Address: own}},
					Services: []config.Service{{Kind: "api", Org: "first", Port: 8080, State: "approved"}}})
				return
			}
			<-r.Context().Done()
		default:
			w.WriteHeader(204)
		}
	})

	const device = "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6"
	store := &state.Store{Dir: t.TempDir()}
	identity := state.Node{NodeID: device, NodeCredential: "the-nodes-own-credential", HeadURL: "https://head.example",
		Hostname: "box", GatewayAddr: gatewayAddr, GatewayPort: 443, CAPEM: gateway.CAPEM}
	if err := store.SaveNode(identity); err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	var logs strings.Builder
	logf := func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		fmt.Fprintf(&logs, format+"\n", args...)
	}
	said := func(what string) bool {
		mu.Lock()
		defer mu.Unlock()
		return strings.Contains(logs.String(), what)
	}
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
	}
	attendance := Attendance{Session: Session{Node: node}, Store: store, Identity: identity,
		Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + gatewayAddr + "]:443")}}
	done := make(chan error, 1)
	go func() {
		done <- runDaemon(ctx, Options{Socks5: onLoopback, ForwardShares: true}, attendance, logf, always(dial), reportTicks{})
	}()

	for _, want := range []string{
		"socks5: listening on 127.0.0.1:",
		"share: carrying [" + own + "]:8080 to port 8080 on this machine",
	} {
		for !said(want) {
			select {
			case err := <-done:
				t.Fatalf("the daemon stopped before it said %q: %v", want, err)
			case <-ctx.Done():
				mu.Lock()
				defer mu.Unlock()
				t.Fatalf("the daemon never said %q:\n%s", want, logs.String())
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
	cancel()
	<-done
}
