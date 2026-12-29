package serve

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/egress/egresstest"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/internal/version"
)

// inAcme is this node's address in the organization the tests put it in.
const inAcme = "fd06:6e7:0:1::1"

// What the daemon does with a document is what its exits do with it.
func TestTheDaemonsExitsFollowItsDocuments(t *testing.T) {
	egresstest.Follow(t, func(t *testing.T, rig *egresstest.Rig) egresstest.Runner {
		return egresstest.Runner{
			Give: func(document *config.Document) {
				carryOut(t.Context(), nil, document, rig.Relays, &advertisement{}, rig.Logf)
			},
			Unchanged: rig.Relays.Retry,
		}
	})
}

// A node below the control plane's floor stops offering its exit, and offers
// it again when the floor is met.
func TestBelowTheFloorTheDaemonOffersNothing(t *testing.T) {
	rig := egresstest.New(t)
	advertised := &advertisement{services: []report.Service{{Kind: "egress", Port: 8443}}}

	asked := egresstest.Document(egresstest.Acme)
	asked.CapverFloor = version.NodeCapver + 1
	carryOut(t.Context(), nil, asked, rig.Relays, advertised, rig.Logf)
	if offered := advertised.offered(); offered != nil {
		t.Errorf("below the floor the node still offers %v", offered)
	}

	asked.CapverFloor = 0
	carryOut(t.Context(), nil, asked, rig.Relays, advertised, rig.Logf)
	if offered := advertised.offered(); len(offered) != 1 {
		t.Errorf("with the floor met again the node offers %v, want its exit", offered)
	}
}

// The daemon itself binds the exit its document names, on the node's own
// address, and closes it when the daemon stops: the address and port can be
// bound again as soon as the daemon has returned.
func TestTheDaemonBindsItsExitAndClosesItWhenItStops(t *testing.T) {
	daemon := exiting(t)
	stop := daemon.start()
	daemon.says("egress: serving first [" + inAcme + "]:8443")

	// While the daemon runs the exit holds its address and port, which is
	// what makes a second bind afterwards say anything.
	at := netip.MustParseAddr(inAcme)
	if second, err := daemon.node.Listen(at, 8443); err == nil {
		second.Close()
		t.Fatal("the exit's address and port could be bound a second time while the daemon served on them, so nothing is learned from binding them later")
	}

	stop()
	again, err := daemon.node.Listen(at, 8443)
	if err != nil {
		t.Fatalf("the exit was still bound after the daemon stopped: %v", err)
	}
	again.Close()
}

// An exit the daemon cannot bind does not keep it from its document: the
// document is applied, so the node is ready and beats, and the exit is bound
// on a poll that finds nothing new, once it can be.
func TestTheDaemonAppliesADocumentWhoseExitCannotBeBoundAndTriesTheExitAgain(t *testing.T) {
	daemon := exiting(t)
	held, err := daemon.node.Listen(netip.MustParseAddr(inAcme), 8443)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()

	daemon.start()
	daemon.says("egress: first [" + inAcme + "]:8443 is not bound")
	daemon.says("config rev 1 applied")
	held.Close()
	daemon.says("egress: serving first [" + inAcme + "]:8443")
}

// exitingDaemon is the daemon over an overlay and a gateway of the test's
// own, with one document that approves one exit and then nothing new.
type exitingDaemon struct {
	t    *testing.T
	ctx  context.Context
	node *tsnode.Node
	run  func(context.Context) error
	done chan error

	mu   sync.Mutex
	logs strings.Builder
}

func exiting(t *testing.T) *exitingDaemon {
	const gatewayAddr, own = "fd06:6e7:0:1::9", inAcme

	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	t.Cleanup(cancel)
	node := tsnodetest.GatewayNode(t, ctx, []string{own}, []string{gatewayAddr})
	t.Cleanup(func() { node.Close() })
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
					Services: []config.Service{{Kind: "egress", Org: "first", Port: 8443, State: "approved"}}})
				return
			}
			// Nothing new, a moment later.
			select {
			case <-r.Context().Done():
			case <-time.After(50 * time.Millisecond):
				w.WriteHeader(http.StatusNotModified)
			}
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

	daemon := &exitingDaemon{t: t, ctx: ctx, node: node, done: make(chan error, 1)}
	logf := func(format string, args ...any) {
		daemon.mu.Lock()
		defer daemon.mu.Unlock()
		fmt.Fprintf(&daemon.logs, format+"\n", args...)
	}
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
	}
	attendance := Attendance{Session: Session{Node: node}, Store: store, Identity: identity,
		Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + gatewayAddr + "]:443")}}
	daemon.run = func(ctx context.Context) error {
		return runDaemon(ctx, Options{Interface: true}, attendance, logf, always(dial), reportTicks{})
	}
	return daemon
}

// start runs the daemon, and answers what stops it and waits for its end.
func (d *exitingDaemon) start() (stop func()) {
	running, cancel := context.WithCancel(d.ctx)
	ended := make(chan struct{})
	go func() {
		defer close(ended)
		d.done <- d.run(running)
	}()
	stop = func() {
		cancel()
		<-ended
	}
	d.t.Cleanup(stop)
	return stop
}

// says waits for the daemon to have said the words.
func (d *exitingDaemon) says(words string) {
	d.t.Helper()
	told := func() string {
		d.mu.Lock()
		defer d.mu.Unlock()
		return d.logs.String()
	}
	for !strings.Contains(told(), words) {
		select {
		case err := <-d.done:
			d.t.Fatalf("the daemon stopped before it said %q: %v", words, err)
		case <-d.ctx.Done():
			d.t.Fatalf("the daemon never said %q:\n%s", words, told())
		case <-time.After(10 * time.Millisecond):
		}
	}
}
