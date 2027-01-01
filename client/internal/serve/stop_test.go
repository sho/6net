package serve

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/egress/egresstest"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// answering is a node whose peers are asked, and which counts how often.
type answering struct {
	carrying
	asks atomic.Int32
}

func (n *answering) Ask(context.Context, netip.Addr, netip.Addr) bool {
	n.asks.Add(1)
	return true
}

// greets has a program say hello to whoever connects, and keep the connection.
func greets(t *testing.T, program net.Listener) {
	t.Cleanup(func() { _ = program.Close() })
	go func() {
		for {
			conn, err := program.Accept()
			if err != nil {
				return
			}
			t.Cleanup(func() { _ = conn.Close() })
			_, _ = io.WriteString(conn, "hello")
		}
	}()
}

// shared is a machine that shares one port of a program that greets, and where
// its peers connect.
func shared(t *testing.T, node interface {
	carrier
	listener(netip.AddrPort) net.Listener
}) (m *machine, tell context.CancelFunc, at string) {
	t.Helper()
	program, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	greets(t, program)
	port := program.Addr().(*net.TCPAddr).Port
	if m, err = serveMachine(Options{ForwardShares: true}, node, func(string, ...any) {}); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(m.stop)
	daemon, tell := context.WithCancel(t.Context())
	m.apply(daemon, forwardDocument(approved(port)))
	return m, tell, node.listener(netip.AddrPortFrom(netip.MustParseAddr(inAcme), uint16(port))).Addr().String()
}

func greeted(at string) (net.Conn, bool) {
	conn, err := net.Dial("tcp", at)
	if err != nil {
		return nil, false
	}
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	_, err = io.ReadFull(conn, make([]byte, len("hello")))
	return conn, err == nil
}

// The peers of a shared port are asked by the node whether they have heard.
func TestAStopAsksThePeersOfASharedPort(t *testing.T) {
	node := &answering{}
	m, _, at := shared(t, node)
	conn, ok := greeted(at)
	if !ok {
		t.Fatal("the shared port does not carry")
	}
	defer conn.Close()
	m.stop()
	if node.asks.Load() == 0 {
		t.Error("no peer was asked")
	}
}

// A daemon that is told to stop takes no new connections to a shared port, and
// goes on carrying those there are until it ends them.
func TestADaemonToldToStopTakesNoNewConnections(t *testing.T) {
	_, tell, at := shared(t, &answering{})
	open, ok := greeted(at)
	if !ok {
		t.Fatal("the shared port does not carry")
	}
	defer open.Close()
	tell()
	// Only a refusal says that nothing listens. A connection that ends some other
	// way may have met a listener that nobody accepts from.
	dialer := net.Dialer{Timeout: time.Second}
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		conn, err := dialer.Dial("tcp", at)
		if errors.Is(err, syscall.ECONNREFUSED) {
			break
		}
		if err == nil {
			_ = conn.Close()
		}
		if time.Now().After(deadline) {
			t.Fatalf("the port still listens: a new connection gave %v", err)
		}
	}
	_ = open.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
	if _, err := open.Read(make([]byte, 1)); err == nil || !err.(net.Error).Timeout() {
		t.Errorf("the open connection ended with the daemon's context: %v", err)
	}
}

// The daemon's forward asks its peers by the node too.
func TestADaemonsForwardAsksItsPeers(t *testing.T) {
	f := forwarding(Options{Forward: forward.Spec{Kind: forward.KindRunner, Socket: "/run/runner.sock"}},
		Attendance{Session: Session{Node: &tsnode.Node{}}}, func(string, ...any) {})
	if f.Ask == nil {
		t.Error("the forward has nobody to ask")
	}
}

// A daemon that has stopped has ended what its forward carried. The node here is
// its own gateway, so that a connection of its own is let in.
func TestADaemonThatStopsEndsWhatItsForwardCarries(t *testing.T) {
	ctx, stop := context.WithTimeout(t.Context(), 60*time.Second)
	defer stop()
	const other = "fd06:6e7:0:1::9"
	// The gateway is another node: it alone may connect to what is forwarded.
	node, beyond, _ := tsnodetest.Pair(t, ctx, netip.MustParseAddr(inAcme), netip.MustParseAddr(other))
	for _, n := range []*tsnode.Node{node, beyond} {
		if _, err := n.AdoptAddresses(ctx); err != nil {
			t.Fatal(err)
		}
	}

	// A unix socket path is limited to about a hundred bytes, and t.TempDir is
	// longer than that on macOS.
	dir, err := os.MkdirTemp("", "fwd")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	socket := filepath.Join(dir, "door.sock")
	program, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	greets(t, program)

	var gateway config.Gateway
	gateway, server := testGateway(t, other, 443, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path != config.Path:
			w.WriteHeader(http.StatusNoContent)
		case r.URL.Query().Get("since") == "":
			document := forwardDocument(markedRunner)
			document.Gateway = gateway
			_ = json.NewEncoder(w).Encode(document)
		default:
			<-r.Context().Done()
		}
	})
	store := &state.Store{Dir: t.TempDir()}
	identity := state.Node{NodeID: "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6", NodeCredential: "the-nodes-own-credential",
		HeadURL: "https://head.example", Hostname: "box", GatewayAddr: other, GatewayPort: 443, CAPEM: gateway.CAPEM}
	if err := store.SaveNode(identity); err != nil {
		t.Fatal(err)
	}
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
	}
	attendance := Attendance{Session: Session{Node: node}, Store: store, Identity: identity,
		Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + other + "]:443")}}
	ended := make(chan error, 1)
	go func() {
		ended <- runDaemon(ctx, Options{Forward: forward.Spec{Kind: forward.KindRunner, Socket: socket}},
			attendance, t.Logf, always(dial), reportTicks{})
	}()

	var conn net.Conn
	for conn == nil {
		if conn, err = beyond.DialInOrg(ctx, netip.AddrPortFrom(netip.MustParseAddr(inAcme), forward.RunnerPort)); err != nil {
			conn = nil
			select {
			case err := <-ended:
				t.Fatalf("the daemon stopped before its forward was bound: %v", err)
			case <-ctx.Done():
				t.Fatalf("the forward was never bound: %v", err)
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
	defer conn.Close()
	_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
	if _, err := io.ReadFull(conn, make([]byte, len("hello"))); err != nil {
		t.Fatalf("the forward does not carry: %v", err)
	}

	stop()
	<-ended
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	_, err = conn.Read(make([]byte, 1))
	// The netstack's timeout is one of its own, and not os.ErrDeadlineExceeded.
	var late net.Error
	if err == nil || errors.Is(err, io.EOF) || errors.As(err, &late) && late.Timeout() {
		t.Errorf("once the daemon had stopped, a connection through its forward read %v, want a reset", err)
	}
}

// A node that stops takes nothing new at its exits from the first, though its
// shares are stopped before them. What the exits carry flows until it is their
// turn.
func TestANodesExitsTakeNothingNewWhileItsSharesStop(t *testing.T) {
	rig := egresstest.New(t)
	rig.Relays.Apply(egresstest.Document(egresstest.Beta))
	tunnel := rig.Open(egresstest.InBeta, 8443, "example.test:443")
	node := &slow{asked: make(chan struct{}, 10), on: make(chan struct{})}
	m, _, at := shared(t, node)
	conn, ok := greeted(at)
	if !ok {
		t.Fatal("the shared port does not carry")
	}
	defer conn.Close()

	over := make(chan struct{})
	go func() { defer close(over); end(rig.Relays, nil, m) }()
	select {
	case <-node.asked:
	case <-time.After(5 * time.Second):
		t.Fatal("the shares were not stopped")
	}
	rig.Gone(egresstest.InBeta, 8443, "the exit of a node that stops")
	tunnel.Flows("while the shares were stopped")
	close(node.on)
	<-over
	tunnel.Ends("once the node had stopped")
}

// slow is a node whose peers answer once they are let go on.
type slow struct {
	carrying
	asked, on chan struct{}
}

func (n *slow) Ask(ctx context.Context, _, _ netip.Addr) bool {
	n.asked <- struct{}{}
	select {
	case <-n.on:
	case <-ctx.Done():
	}
	return ctx.Err() == nil
}
