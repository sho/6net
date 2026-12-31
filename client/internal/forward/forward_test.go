package forward

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/listening"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

const (
	nodeAddress    = "fd06:6e7:0:a::5"
	gatewayAddress = "fd06:6e7:0:a::1"
	otherAddress   = "fd06:6e7:0:a::9"
)

func TestParseTakesAKindAndAnAbsoluteSocket(t *testing.T) {
	spec, err := Parse("vmrunner=/run/vmrunner/door.sock")
	if err != nil {
		t.Fatalf("Parse: %v", err)
	}
	if spec != (Spec{Kind: "vmrunner", Socket: "/run/vmrunner/door.sock"}) {
		t.Fatalf("Parse = %+v", spec)
	}
}

// There is no list of kinds: a word the server never marks is taken, and its
// forward binds nothing (TestAForwardIsForItsOwnKindWhateverTheWord).
func TestParseRefusesWhatItCannotCarry(t *testing.T) {
	for value, says := range map[string]string{
		"vmrunner":                   "wants <kind>=<socket>",
		"=/run/door.sock":            "wants <kind>=<socket>",
		"vmrunner=run/door.sock":     "wants <kind>=<socket>",
		"vmrunner=/run/../door.sock": "wants <kind>=<socket>",
		"vmrunner=":                  "wants <kind>=<socket>",
	} {
		_, err := Parse(value)
		if err == nil || !strings.Contains(err.Error(), says) {
			t.Errorf("Parse(%q) = %v, want a refusal saying %q", value, err, says)
			continue
		}
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
			t.Errorf("Parse(%q) exits (%d, %v), want (%d, true)", value, code, fatal, exitcodes.Usage)
		}
	}
}

// harness is a Forwarder over loopback: Listen binds 127.0.0.1 and records
// what it was asked for, Attribute answers whoever the test says the peer is,
// and the socket is a real unix socket that echoes in upper case.
type harness struct {
	t         *testing.T
	forwarder *Forwarder
	socket    string
	peer      atomic.Value // netip.Addr the next connection is attributed to
	dials     atomic.Int32

	// dialling is held while a connection is being made.
	dialling sync.Mutex

	mu    sync.Mutex
	asked []netip.AddrPort
	bound net.Listener
	lines []string
}

func newHarness(t *testing.T) *harness {
	t.Helper()

	// Short: a unix socket path is limited to about a hundred bytes, and
	// t.TempDir is longer than that on macOS.
	dir, err := os.MkdirTemp("", "fwd")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })

	h := &harness{t: t, socket: filepath.Join(dir, "door.sock")}
	h.peer.Store(netip.MustParseAddr(gatewayAddress))
	h.forwarder = &Forwarder{
		Spec: Spec{Kind: "vmrunner", Socket: h.socket},
		Listen: func(addr netip.Addr, port uint16) (net.Listener, error) {
			ln, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				return nil, err
			}
			h.mu.Lock()
			h.asked = append(h.asked, netip.AddrPortFrom(addr, port))
			h.bound = ln
			h.mu.Unlock()
			return afterTheDial{ln, &h.dialling}, nil
		},
		Attribute: func(ctx context.Context, remote netip.AddrPort, local netip.Addr) (netip.Addr, error) {
			return h.peer.Load().(netip.Addr), nil
		},
		Log: func(format string, args ...any) {
			h.mu.Lock()
			defer h.mu.Unlock()
			h.lines = append(h.lines, fmt.Sprintf(format, args...))
		},
	}
	h.forwarder.Dial = func(ctx context.Context, socket string) (net.Conn, error) {
		h.dials.Add(1)
		return dialUnix(ctx, socket)
	}
	t.Cleanup(h.forwarder.Stop)
	return h
}

// echo serves the socket: each line comes back in upper case.
func (h *harness) echo() {
	h.t.Helper()
	ln, err := net.Listen("unix", h.socket)
	if err != nil {
		h.t.Fatal(err)
	}
	h.t.Cleanup(func() { ln.Close() })
	go func() {
		arrivals := listening.Loop{Listener: ln}
		for {
			conn, err := arrivals.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				lines := bufio.NewScanner(conn)
				for lines.Scan() {
					if _, err := io.WriteString(conn, strings.ToUpper(lines.Text())+"\n"); err != nil {
						return
					}
				}
			}()
		}
	}()
}

func (h *harness) apply(document *config.Document) {
	h.forwarder.Apply(context.Background(), document)
}

// said is every line logged so far.
func (h *harness) said() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]string(nil), h.lines...)
}

func (h *harness) listener() net.Listener {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.bound
}

func (h *harness) binds() []netip.AddrPort {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]netip.AddrPort(nil), h.asked...)
}

func (h *harness) connect() net.Conn {
	h.t.Helper()
	ln := h.listener()
	if ln == nil {
		h.t.Fatal("nothing is bound")
	}
	h.dialling.Lock()
	defer h.dialling.Unlock()
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		h.t.Fatal(err)
	}
	h.t.Cleanup(func() { conn.Close() })
	return conn
}

// afterTheDial is a listener that hands a connection on once the dial that made
// it has returned. A peer that is turned away is reset, and a reset that comes
// first is what the dial fails with.
type afterTheDial struct {
	net.Listener
	dialling *sync.Mutex
}

func (l afterTheDial) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	l.dialling.Lock()
	defer l.dialling.Unlock()
	return conn, err
}

// roundTrip writes a line and answers what comes back, or the error.
func roundTrip(conn net.Conn, line string) (string, error) {
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.WriteString(conn, line+"\n"); err != nil {
		return "", err
	}
	return bufio.NewReader(conn).ReadString('\n')
}

// closed says whether the far end closed conn: a read that ends in EOF or a
// reset, rather than a timeout.
func closed(conn net.Conn) bool {
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	_, err := conn.Read(make([]byte, 1))
	var timeout net.Error
	return err != nil && !(errors.As(err, &timeout) && timeout.Timeout())
}

func document(services ...config.Service) *config.Document {
	return &config.Document{
		Grants: []tsnode.ConfigGrant{
			{Org: "elsewhere", Address: "fd06:6e7:0:b::5"},
			{Org: "platform", Address: nodeAddress},
		},
		Services: services,
		Gateway:  config.Gateway{Address: gatewayAddress, Port: 443},
	}
}

func vmrunner(state string, forwardable bool) config.Service {
	return config.Service{
		ID: "svc-1", Kind: "vmrunner", Org: "platform", Port: 7443, State: state,
		Address: nodeAddress, Forwardable: forwardable,
	}
}

// No document ends the process: a first document that does not carry exactly
// one marked entry binds nothing, and the entry arriving later binds.
func TestAFirstDocumentWithoutExactlyOneMarkedEntryWaits(t *testing.T) {
	for name, tc := range map[string]struct {
		services []config.Service
		says     string
	}{
		"no entry": {nil, "declares no forwardable vmrunner service"},
		"an entry without the mark": {
			[]config.Service{vmrunner("approved", false)},
			"declares no forwardable vmrunner service",
		},
		"a marked entry of another kind": {
			[]config.Service{{ID: "svc-2", Kind: "ssh", Org: "platform", Port: 22, State: "approved", Forwardable: true}},
			"declares no forwardable vmrunner service",
		},
		"two marked entries": {
			[]config.Service{vmrunner("approved", true), vmrunner("approved", true)},
			"marks 2 forwardable vmrunner services",
		},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			h.echo()

			h.apply(document(tc.services...))
			if binds := h.binds(); len(binds) != 0 {
				t.Fatalf("bound %v, want nothing", binds)
			}
			if said := h.said(); len(said) != 1 || !strings.Contains(said[0], tc.says) {
				t.Fatalf("log = %q, want one line saying %q", said, tc.says)
			}

			h.apply(document(vmrunner("approved", true)))
			if _, err := roundTrip(h.connect(), "arrived"); err != nil {
				t.Fatalf("the entry arriving later did not bind: %v", err)
			}
		})
	}
}

// Why nothing is bound is said once, and again only when the reason changes.
func TestTheReasonIsLoggedOnlyWhenItChanges(t *testing.T) {
	h := newHarness(t)

	h.apply(document())
	h.apply(document())
	h.apply(document(vmrunner("declared", true)))
	h.apply(document(vmrunner("declared", true)))
	h.apply(document(vmrunner("approved", true)))
	h.apply(document())

	want := []string{"declares no forwardable", "is declared, not approved", "serving", "declares no forwardable"}
	said := h.said()
	if len(said) != len(want) {
		t.Fatalf("log = %q, want %d lines", said, len(want))
	}
	for i := range want {
		if !strings.Contains(said[i], want[i]) {
			t.Errorf("line %d = %q, want it to say %q", i, said[i], want[i])
		}
	}
}

// A bind that fails is tried again on the same document, and says so once.
func TestAFailedBindIsTriedAgainOnTheSameDocument(t *testing.T) {
	h := newHarness(t)
	h.echo()
	listen, failures := h.forwarder.Listen, 2
	h.forwarder.Listen = func(addr netip.Addr, port uint16) (net.Listener, error) {
		if failures > 0 {
			failures--
			return nil, errors.New("the address is not up yet")
		}
		return listen(addr, port)
	}

	current := document(vmrunner("approved", true))
	h.apply(current)
	h.apply(current)
	if said := h.said(); len(said) != 1 || !strings.Contains(said[0], "could not bind") {
		t.Fatalf("log = %q, want the failed bind said once", said)
	}

	h.apply(current)
	if _, err := roundTrip(h.connect(), "bound"); err != nil {
		t.Fatalf("after the bind succeeded: %v", err)
	}
}

func TestADeclaredServiceBindsNothingUntilApproved(t *testing.T) {
	h := newHarness(t)

	h.apply(document(vmrunner("declared", true)))
	if binds := h.binds(); len(binds) != 0 {
		t.Fatalf("a declared service was bound on %v", binds)
	}

	h.apply(document(vmrunner("approved", true)))
	want := netip.AddrPortFrom(netip.MustParseAddr(nodeAddress), 7443)
	if binds := h.binds(); len(binds) != 1 || binds[0] != want {
		t.Fatalf("bound %v, want exactly [%s]: the node's own address in the service's organization", binds, want)
	}
}

// A node with a place in two organizations holds an address in each. The
// door is bound once, on its address in the service's own, whichever the
// document names first: the other organization's policy may open every port
// at the node's address there, and nothing of the door listens on it.
func TestTheDoorIsBoundOnlyAtTheAddressInTheServicesOrganization(t *testing.T) {
	const elsewhere = "fd06:6e7:0:b::5"
	for name, grants := range map[string][]tsnode.ConfigGrant{
		"the other organization first": {{Org: "elsewhere", Address: elsewhere}, {Org: "platform", Address: nodeAddress}},
		"the service's own first":      {{Org: "platform", Address: nodeAddress}, {Org: "elsewhere", Address: elsewhere}},
		"the other one twice":          {{Org: "elsewhere", Address: elsewhere}, {Org: "platform", Address: nodeAddress}, {Org: "elsewhere", Address: "fd06:6e7:0:c::5"}},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			d := document(vmrunner("approved", true))
			d.Grants = grants
			h.apply(d)
			h.apply(d)

			want := netip.AddrPortFrom(netip.MustParseAddr(nodeAddress), 7443)
			if binds := h.binds(); len(binds) != 1 || binds[0] != want {
				t.Fatalf("bound %v, want exactly [%s] and no address in another organization", binds, want)
			}
		})
	}
}

// The wildcard is every address the node holds, the other organizations' too,
// and a door is bound on none of them but its own. An address that is not one
// of 6net's is not bound either. The node waits, says why once, and binds when
// a document names its address.
func TestTheDoorIsNeverBoundOnTheWildcardOrOutside6net(t *testing.T) {
	for _, address := range []string{
		"::", "0.0.0.0", "::ffff:0.0.0.0", "0:0:0:0:0:0:0:0", "::%eth0",
		"::1", "127.0.0.1", "192.0.2.7", "2001:db8::5", "fe80::1%eth0", nodeAddress + "%eth0",
	} {
		t.Run(address, func(t *testing.T) {
			h := newHarness(t)
			h.echo()
			d := document(vmrunner("approved", true))
			d.Grants = []tsnode.ConfigGrant{
				{Org: "elsewhere", Address: "fd06:6e7:0:b::5"},
				{Org: "platform", Address: address},
			}
			h.apply(d)
			h.apply(d)

			if binds := h.binds(); len(binds) != 0 {
				t.Fatalf("the door was bound on %v, for a document that gives the node %q", binds, address)
			}
			if said := h.said(); len(said) != 1 || !strings.Contains(said[0], "is not one of 6net's") {
				t.Fatalf("log = %q, want why nothing is bound, once", said)
			}

			h.apply(document(vmrunner("approved", true)))
			want := netip.AddrPortFrom(netip.MustParseAddr(nodeAddress), 7443)
			if binds := h.binds(); len(binds) != 1 || binds[0] != want {
				t.Fatalf("bound %v once the document named the node's address, want exactly [%s]", binds, want)
			}
			if got, err := roundTrip(h.connect(), "door"); err != nil || got != "DOOR\n" {
				t.Fatalf("the gateway's connection: %q, %v", got, err)
			}
		})
	}
}

func TestTheGatewayReachesTheSocket(t *testing.T) {
	h := newHarness(t)
	h.echo()
	h.apply(document(vmrunner("approved", true)))

	got, err := roundTrip(h.connect(), "inventory")
	if err != nil {
		t.Fatalf("the gateway's connection: %v", err)
	}
	if got != "INVENTORY\n" {
		t.Fatalf("the socket answered %q, want the bytes carried both ways", got)
	}
}

func TestAPeerThatIsNotTheGatewayIsClosedBeforeTheSocketIsDialled(t *testing.T) {
	h := newHarness(t)
	h.echo()
	h.apply(document(vmrunner("approved", true)))

	h.peer.Store(netip.MustParseAddr(otherAddress))
	if !closed(h.connect()) {
		t.Fatal("a peer that is not the gateway was left open")
	}
	if n := h.dials.Load(); n != 0 {
		t.Fatalf("the socket was dialled %d time(s) for a peer that is not the gateway", n)
	}
}

func TestAnUnattributablePeerIsClosed(t *testing.T) {
	h := newHarness(t)
	h.echo()
	h.forwarder.Attribute = func(context.Context, netip.AddrPort, netip.Addr) (netip.Addr, error) {
		return netip.Addr{}, errors.New("the head knows no such peer")
	}
	h.apply(document(vmrunner("approved", true)))

	if !closed(h.connect()) {
		t.Fatal("a peer the head could not attribute was left open")
	}
	if n := h.dials.Load(); n != 0 {
		t.Fatalf("the socket was dialled %d time(s)", n)
	}
}

func TestAMissingSocketClosesTheConnection(t *testing.T) {
	h := newHarness(t)
	h.apply(document(vmrunner("approved", true)))

	if !closed(h.connect()) {
		t.Fatal("a connection to a missing socket was left open")
	}
	if n := h.dials.Load(); n != 1 {
		t.Fatalf("the socket was dialled %d times, want once and no retry", n)
	}
}

// The gateway is read from the current document on every connection: a peer
// that was the gateway is closed once the document names another.
func TestAGatewayThatMovedIsReadFromTheCurrentDocument(t *testing.T) {
	h := newHarness(t)
	h.echo()
	h.apply(document(vmrunner("approved", true)))
	if _, err := roundTrip(h.connect(), "before"); err != nil {
		t.Fatalf("the gateway before it moved: %v", err)
	}

	moved := document(vmrunner("approved", true))
	moved.Gateway.Address = otherAddress
	h.apply(moved)

	if !closed(h.connect()) {
		t.Fatal("the old gateway was let in after the document named another")
	}
	h.peer.Store(netip.MustParseAddr(otherAddress))
	if _, err := roundTrip(h.connect(), "after"); err != nil {
		t.Fatalf("the moved gateway: %v", err)
	}
}

// A later document without the entry unbinds and closes what is open, and
// the connector runs on; the entry returning binds again.
func TestALaterDocumentWithoutTheMarkUnbindsAndTheMarkReturningBindsAgain(t *testing.T) {
	h := newHarness(t)
	h.echo()
	h.apply(document(vmrunner("approved", true)))
	open := h.connect()
	if _, err := roundTrip(open, "open"); err != nil {
		t.Fatal(err)
	}
	first := h.listener()

	h.apply(document(vmrunner("approved", false)))
	if !closed(open) {
		t.Fatal("an open forwarded connection outlived the mark")
	}
	if _, err := net.Dial("tcp", first.Addr().String()); err == nil {
		t.Fatal("the listener outlived the mark")
	}

	h.apply(document(vmrunner("approved", true)))
	if len(h.binds()) != 2 {
		t.Fatalf("binds = %v, want a second bind once the mark returned", h.binds())
	}
	if _, err := roundTrip(h.connect(), "again"); err != nil {
		t.Fatalf("after the mark returned: %v", err)
	}
}

func TestApprovedGoingBackToDeclaredUnbinds(t *testing.T) {
	h := newHarness(t)
	h.echo()
	h.apply(document(vmrunner("approved", true)))
	open := h.connect()

	h.apply(document(vmrunner("declared", true)))
	if !closed(open) {
		t.Fatal("a connection outlived its service's approval")
	}
}

func TestALaterDocumentWithTwoMarkedEntriesUnbinds(t *testing.T) {
	h := newHarness(t)
	h.echo()
	h.apply(document(vmrunner("approved", true)))
	open := h.connect()

	h.apply(document(vmrunner("approved", true), vmrunner("approved", true)))
	if !closed(open) {
		t.Fatal("two marked entries left the forward bound; neither is to be picked")
	}
}

func belowTheFloor(services ...config.Service) *config.Document {
	d := document(services...)
	d.CapverFloor = version.NodeCapver + 1
	return d
}

func TestBelowTheCapverFloorNothingNewIsBound(t *testing.T) {
	h := newHarness(t)
	h.echo()

	h.apply(belowTheFloor(vmrunner("approved", true)))
	h.apply(belowTheFloor(vmrunner("approved", true)))
	if binds := h.binds(); len(binds) != 0 {
		t.Fatalf("bound %v below the capver floor", binds)
	}
	if said := h.said(); len(said) != 1 || !strings.Contains(said[0], "below the server's capver floor") {
		t.Fatalf("log = %q, want the floor said once", said)
	}

	h.apply(document(vmrunner("approved", true)))
	if _, err := roundTrip(h.connect(), "raised"); err != nil {
		t.Fatalf("after the floor fell again: %v", err)
	}
}

// What is already carried goes on being carried, until its target changes:
// then the old one ends, as it does above the floor, and no new one begins.
func TestBelowTheCapverFloorAnUnchangedBindingIsKept(t *testing.T) {
	h := newHarness(t)
	h.echo()
	h.apply(document(vmrunner("approved", true)))
	open := h.connect()
	if _, err := roundTrip(open, "above"); err != nil {
		t.Fatal(err)
	}

	h.apply(belowTheFloor(vmrunner("approved", true)))
	if _, err := roundTrip(open, "below"); err != nil {
		t.Fatalf("an unchanged binding ended below the floor: %v", err)
	}

	moved := vmrunner("approved", true)
	moved.Port++
	h.apply(belowTheFloor(moved))
	if !closed(open) {
		t.Fatal("a connection outlived its target")
	}
	if binds := h.binds(); len(binds) != 1 {
		t.Fatalf("binds = %v, want no new bind below the floor", binds)
	}
}

// The same document again is no rebind: the open connection carries on.
func TestTheSameDocumentAgainKeepsTheBinding(t *testing.T) {
	h := newHarness(t)
	h.echo()
	h.apply(document(vmrunner("approved", true)))
	open := h.connect()
	if _, err := roundTrip(open, "one"); err != nil {
		t.Fatal(err)
	}

	h.apply(document(vmrunner("approved", true)))
	if _, err := roundTrip(open, "two"); err != nil {
		t.Fatalf("the same document again broke an open connection: %v", err)
	}
	if len(h.binds()) != 1 {
		t.Fatalf("binds = %v, want one", h.binds())
	}
}

func siteDocument() *config.Document {
	return document(config.Service{
		ID: "site-1", Kind: "site_runtime", Org: "platform", Address: nodeAddress,
		Port: 7471, State: "approved", Forwardable: true,
	})
}

func TestSiteRuntimeRequiresItsOwnApprovedServiceAndGateway(t *testing.T) {
	for name, change := range map[string]func(*config.Document){
		"directory only":    func(d *config.Document) { d.Leasable, d.Services = d.Services, nil },
		"runner instead":    func(d *config.Document) { d.Services[0].Kind = "vmrunner" },
		"unmarked":          func(d *config.Document) { d.Services[0].Forwardable = false },
		"declared":          func(d *config.Document) { d.Services[0].State = "declared" },
		"ambiguous":         func(d *config.Document) { d.Services = append(d.Services, d.Services[0]) },
		"wrong port":        func(d *config.Document) { d.Services[0].Port-- },
		"not our address":   func(d *config.Document) { d.Services[0].Address = otherAddress },
		"wrong org":         func(d *config.Document) { d.Services[0].Org = "elsewhere" },
		"no grant":          func(d *config.Document) { d.Grants = nil },
		"no gateway":        func(d *config.Document) { d.Gateway.Address = "" },
		"other org gateway": func(d *config.Document) { d.Gateway.Address = "fd06:6e7:0:b::1" },
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			h.forwarder.Spec = SiteRuntime()
			d := siteDocument()
			change(d)
			h.apply(d)
			if binds := h.binds(); len(binds) != 0 {
				t.Fatalf("bound %v", binds)
			}
		})
	}
}

func siteHarness(t *testing.T) *harness {
	t.Helper()
	h := newHarness(t)
	h.echo()
	h.forwarder.Spec = SiteRuntime()
	h.forwarder.Dial = func(ctx context.Context, socket string) (net.Conn, error) {
		h.dials.Add(1)
		if socket != "/run/6net-sites/http.sock" {
			t.Errorf("wrong watchdog socket %q", socket)
		}
		return dialUnix(ctx, h.socket)
	}
	return h
}

func TestSiteRuntimeOnlyCarriesTheGatewayUntilWithdrawal(t *testing.T) {
	h := siteHarness(t)
	h.apply(siteDocument())
	want := netip.AddrPortFrom(netip.MustParseAddr(nodeAddress), 7471)
	if binds := h.binds(); len(binds) != 1 || binds[0] != want {
		t.Fatalf("bound %v, want only %s", binds, want)
	}
	for _, peer := range []string{otherAddress, "fd06:6e7:0:b::1"} {
		h.peer.Store(netip.MustParseAddr(peer))
		if !closed(h.connect()) || h.dials.Load() != 0 {
			t.Fatalf("allowed %s or dialled the socket %d times", peer, h.dials.Load())
		}
	}

	h.peer.Store(netip.MustParseAddr(gatewayAddress))
	conn := h.connect()
	if got, err := roundTrip(conn, "site"); err != nil || got != "SITE\n" {
		t.Fatalf("gateway round trip = %q, %v", got, err)
	}
	h.apply(document())
	if !closed(conn) {
		t.Fatal("connection outlived removal")
	}
	if after, err := net.Dial("tcp", h.listener().Addr().String()); err == nil {
		after.Close()
		t.Fatal("listener outlived removal")
	}
}

func TestSiteRuntimeCannotRedirectToAnotherSocket(t *testing.T) {
	h := newHarness(t)
	h.forwarder.Spec = Spec{Kind: "site_runtime", Socket: "/run/vmrunner/door.sock"}
	h.apply(siteDocument())
	if len(h.binds()) != 0 {
		t.Fatal("bound a guest forward to the runner socket")
	}
}

func TestSiteRuntimeWithdrawsTheOldGatewaysConnections(t *testing.T) {
	h := siteHarness(t)
	d := siteDocument()
	h.apply(d)
	old := h.connect()
	if _, err := roundTrip(old, "before"); err != nil {
		t.Fatal(err)
	}

	d.Gateway.Address = otherAddress
	h.apply(d)
	if !closed(old) || !closed(h.connect()) {
		t.Fatal("the previous gateway can still reach the watchdog")
	}
	h.peer.Store(netip.MustParseAddr(otherAddress))
	if _, err := roundTrip(h.connect(), "after"); err != nil {
		t.Fatal(err)
	}
}

func TestSiteRuntimeCustomTrustedSocketBindsAndRejectsMismatchedSocket(t *testing.T) {
	const gentilitySocket = "/run/gentility-sites/http.sock"
	spec, err := SiteRuntimeFor(gentilitySocket)
	if err != nil {
		t.Fatalf("SiteRuntimeFor valid: %v", err)
	}
	if spec != (Spec{Kind: KindSiteRuntime, Socket: gentilitySocket}) {
		t.Fatalf("SiteRuntimeFor = %+v", spec)
	}

	if def, err := SiteRuntimeFor(""); err != nil || def != SiteRuntime() {
		t.Fatalf("SiteRuntimeFor(\"\") = (%+v, %v), want %+v", def, err, SiteRuntime())
	}
	for _, bad := range []string{"relative/http.sock", "/run/../etc/passwd", "/run/bad\nsock"} {
		if _, err := SiteRuntimeFor(bad); err == nil {
			t.Fatalf("SiteRuntimeFor(%q) unexpectedly succeeded", bad)
		} else if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
			t.Fatalf("SiteRuntimeFor(%q) code=(%d,%v), want Usage", bad, code, fatal)
		}
	}

	// Custom trusted socket binds and carries gateway traffic.
	h := newHarness(t)
	h.echo()
	h.forwarder.Spec = spec
	h.forwarder.SiteRuntimeSocket = gentilitySocket
	// Written by the forwarder's goroutine and read by this one.
	var dialledSocket atomic.Value
	h.forwarder.Dial = func(ctx context.Context, socket string) (net.Conn, error) {
		h.dials.Add(1)
		dialledSocket.Store(socket)
		return dialUnix(ctx, h.socket)
	}
	h.apply(siteDocument())
	want := netip.AddrPortFrom(netip.MustParseAddr(nodeAddress), SiteRuntimePort)
	if binds := h.binds(); len(binds) != 1 || binds[0] != want {
		t.Fatalf("bound %v, want [%s]", binds, want)
	}
	if got, err := roundTrip(h.connect(), "gentility"); err != nil || got != "GENTILITY\n" {
		t.Fatalf("roundTrip = (%q, %v)", got, err)
	}
	if dialled, _ := dialledSocket.Load().(string); dialled != gentilitySocket {
		t.Fatalf("dialled socket = %q, want %q", dialled, gentilitySocket)
	}

	// A mismatched Spec.Socket must still be rejected even when SiteRuntimeSocket is set.
	for _, mismatch := range []string{DefaultSiteRuntimeSocket, "/run/vmrunner/door.sock"} {
		mh := newHarness(t)
		mh.forwarder.SiteRuntimeSocket = gentilitySocket
		mh.forwarder.Spec = Spec{Kind: KindSiteRuntime, Socket: mismatch}
		mh.apply(siteDocument())
		if len(mh.binds()) != 0 {
			t.Fatalf("bound mismatched socket %q when trusted socket is %q", mismatch, gentilitySocket)
		}
	}
}

func TestCheckAllowedSiteRuntimeRequiresRestrictedBuild(t *testing.T) {
	spec, err := SiteRuntimeFor("/run/gentility-sites/http.sock")
	if err != nil {
		t.Fatal(err)
	}
	err = CheckAllowed(spec)
	if tsnode.HasPeerAPIServer {
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
			t.Fatalf("CheckAllowed(site_runtime) with PeerAPI enabled = %v (code %d, fatal %v), want Usage", err, code, fatal)
		}
	} else if err != nil {
		t.Fatalf("CheckAllowed(site_runtime) with ts_omit_peerapiserver = %v, want nil", err)
	}
}
