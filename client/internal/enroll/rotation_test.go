package enroll

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/rotationtest"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

const (
	rotatedGateway = "[fd06:6e7:0:1::1]:443"
	rotatedNode    = "fd06:6e7:0:1::a"
)

func rotatedGrants() []tsnode.ConfigGrant {
	return []tsnode.ConfigGrant{{Org: "acme", OrgID: "org-acme", Address: rotatedNode, Label: "box"}}
}

// joinedUnder is a node that enrolled when root was the only one.
func joinedUnder(t *testing.T, root *rotationtest.Root) (*state.Store, state.Node) {
	t.Helper()
	store := &state.Store{Dir: t.TempDir()}
	node := state.Node{
		NodeID: "node", NodeCredential: "credential", LastRevision: state.NoRevision,
		GatewayAddr: netip.MustParseAddrPort(rotatedGateway).Addr().String(), GatewayPort: 443, CAPEM: root.PEM,
	}
	if err := store.SaveNode(node); err != nil {
		t.Fatal(err)
	}
	return store, node
}

// records is what every mode's apply does with a document's gateway, without
// the overlay node the rest of Document.Adopt needs.
func records(store *state.Store) func(*config.Document) error {
	return func(document *config.Document) error {
		return store.RecordGateway(document.Gateway.Address, document.Gateway.Port, document.Gateway.CAPEM)
	}
}

// One hop and one config loop, held for the whole of a rotation. This is what
// every long-lived mode but `serve` runs on.
func TestARootIsReplacedUnderOneHop(t *testing.T) {
	old, next := rotationtest.NewRoot(t, "old"), rotationtest.NewRoot(t, "next")
	gateway := rotationtest.NewGateway(t, rotatedGateway, rotatedGrants(), old)
	store, node := joinedUnder(t, old)

	base, hop, err := NewHop(gateway.Address, node.CAPEM, false, gateway.Dial, netip.Addr{})
	if err != nil {
		t.Fatal(err)
	}
	defer hop.CloseIdleConnections()

	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan error, 1)
	configs := config.New(base, node, store, hop)
	go func() { done <- configs.Run(ctx, records(store)) }()

	gateway.Walk(t, old, next)

	cancel()
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Fatalf("the config loop ended with %v", err)
	}

	// A restart: the hop is made again from what was written down, and it
	// verifies with the new root alone.
	restarted, err := store.LoadNode()
	if err != nil {
		t.Fatal(err)
	}
	_, again, err := NewHop(gateway.Address, restarted.CAPEM, false, gateway.Dial, netip.Addr{})
	if err != nil {
		t.Fatal(err)
	}
	if got := again.Trust(); got != rotationtest.Says(next) {
		t.Fatalf("after a restart the hop trusts %s, want the new root alone", got)
	}
}

// 6net should never hand a node roots it cannot read, or a document with
// none. A node that is handed either goes on verifying the gateway with the
// roots it has, and what it has written down is still those roots: stopped
// and started again with nothing but its state, it reaches the gateway.
//
// The running hop always kept its roots. The file did not, so the node worked
// until the restart and then had no way back but a fresh enrollment.
func TestADocumentWithoutReadableRootsCostsARestartNothing(t *testing.T) {
	old := rotationtest.NewRoot(t, "old")
	gateway := rotationtest.NewGateway(t, rotatedGateway, rotatedGrants(), old)
	store, node := joinedUnder(t, old)

	base, hop, err := NewHop(gateway.Address, node.CAPEM, false, gateway.Dial, netip.Addr{})
	if err != nil {
		t.Fatal(err)
	}
	defer hop.CloseIdleConnections()

	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	applied := make(chan error, 16)
	record := records(store)
	configs := config.New(base, node, store, hop)
	go func() {
		_ = configs.Run(ctx, func(document *config.Document) error {
			err := record(document)
			applied <- err
			return err
		})
	}()
	next := func() error {
		t.Helper()
		select {
		case err := <-applied:
			return err
		case <-ctx.Done():
			t.Fatal("the node was never handed the document")
			return nil
		}
	}
	// What a restart has: the state, and the gateway where it was.
	restarts := func(after string) {
		t.Helper()
		saved, err := store.LoadNode()
		if err != nil {
			t.Fatal(err)
		}
		if saved.CAPEM != old.PEM {
			t.Fatalf("after %s the node's state holds the roots %q", after, saved.CAPEM)
		}
		if got := hop.Trust(); got != rotationtest.Says(old) {
			t.Fatalf("after %s the running hop trusts %s", after, got)
		}
		base, again, err := NewHop(gateway.Address, saved.CAPEM, false, gateway.Dial, netip.Addr{})
		if err != nil {
			t.Fatalf("after %s the node could not start again: %v", after, err)
		}
		defer again.CloseIdleConnections()
		if _, err := config.New(base, saved, store, again).Pull(ctx); err != nil {
			t.Fatalf("after %s and a restart the node could not reach the gateway: %v", after, err)
		}
	}

	first := gateway.Render(old)
	if err := next(); err != nil {
		t.Fatalf("applying the first document: %v", err)
	}

	gateway.RenderPEM("not a certificate")
	if err := next(); err == nil {
		t.Fatal("the node took on a document whose roots it could not read")
	}
	if got := configs.Revision(); got != first {
		t.Fatalf("the node says it applied revision %d, a document it refused", got)
	}
	restarts("roots it could not read")

	none := gateway.RenderPEM("")
	for {
		// The refused document may be offered again before this one is.
		if err := next(); err == nil {
			break
		}
	}
	deadline := time.Now().Add(10 * time.Second)
	for configs.Revision() != none {
		if time.Now().After(deadline) {
			t.Fatalf("the node never applied revision %d", none)
		}
		time.Sleep(5 * time.Millisecond)
	}
	restarts("a document with no roots")
}

// What a client that keeps the pool it built at start does, which is every
// client released before this one: it is handed both roots, writes them down,
// and goes on verifying with the first. It must not be able to name the new
// root, because the gateway it would then be shown is one it refuses.
func TestAClientThatKeepsItsPoolNeverNamesTheNewRoot(t *testing.T) {
	old, next := rotationtest.NewRoot(t, "old"), rotationtest.NewRoot(t, "next")
	gateway := rotationtest.NewGateway(t, rotatedGateway, rotatedGrants(), old)
	store, node := joinedUnder(t, old)

	base, hop, err := NewHop(gateway.Address, node.CAPEM, false, gateway.Dial, netip.Addr{})
	if err != nil {
		t.Fatal(err)
	}
	// The pool is the one built at start, for good.
	kept := overlayhttp.Unpinned(hop.Client())

	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	configs := config.New(base, node, store, kept)
	go func() { _ = configs.Run(ctx, records(store)) }()

	staged := gateway.Render(old, next)
	deadline := time.Now().Add(10 * time.Second)
	for configs.Revision() != staged {
		if time.Now().After(deadline) {
			t.Fatalf("the node never applied revision %d", staged)
		}
		time.Sleep(5 * time.Millisecond)
	}
	// It has the document, and the new root is on its disk.
	if held, err := store.LoadNode(); err != nil || !strings.Contains(held.CAPEM, next.PEM) {
		t.Fatalf("the node did not write the new root down: %v", err)
	}
	// One more poll, made holding the document.
	gateway.Render(old, next)
	for configs.Revision() != staged+1 {
		if time.Now().After(deadline) {
			t.Fatalf("the node never applied revision %d", staged+1)
		}
		time.Sleep(5 * time.Millisecond)
	}

	for _, poll := range gateway.Polls() {
		if poll.Trust != "" {
			t.Fatalf("a client that kept its pool said it trusts %s in %v", poll.Trust, poll)
		}
	}
}

// The name is the pool's own. Whatever a bundle holds that is not a
// certificate is in neither, and the same certificate twice is in each once.
func TestTheNameIsOfWhatIsInThePool(t *testing.T) {
	a, b := rotationtest.NewRoot(t, "a"), rotationtest.NewRoot(t, "b")
	junk := "-----BEGIN CERTIFICATE-----\nbm90IGEgY2VydGlmaWNhdGU=\n-----END CERTIFICATE-----\n" +
		"-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----\n"

	for _, c := range []struct {
		name, bundle, want string
	}{
		{"one root", a.PEM, rotationtest.Says(a)},
		{"two roots, in either order", b.PEM + a.PEM, rotationtest.Says(a, b)},
		{"a root twice", a.PEM + a.PEM, rotationtest.Says(a)},
		{"a root among what is not one", junk + b.PEM + "trailing words\n", rotationtest.Says(b)},
	} {
		t.Run(c.name, func(t *testing.T) {
			_, tlsConfig, trust, err := Pinned(netip.MustParseAddrPort(rotatedGateway), c.bundle, false)
			if err != nil {
				t.Fatal(err)
			}
			if trust != c.want {
				t.Errorf("trust = %s, want %s", trust, c.want)
			}
			if tlsConfig == nil || tlsConfig.RootCAs == nil {
				t.Fatal("no pool was pinned")
			}
		})
	}

	if _, _, trust, err := Pinned(netip.MustParseAddrPort(rotatedGateway), junk, false); err == nil {
		t.Fatalf("a bundle with no certificate was pinned, as %q", trust)
	}
	if _, _, trust, err := Pinned(netip.MustParseAddrPort(rotatedGateway), "", true); err != nil || trust != "" {
		t.Fatalf("a plaintext hop names %q (%v), want nothing", trust, err)
	}
}

func TestInstallKeepsWhatItHasUnlessHandedRootsItCanRead(t *testing.T) {
	old, next := rotationtest.NewRoot(t, "old"), rotationtest.NewRoot(t, "next")
	addr := netip.MustParseAddrPort(rotatedGateway)

	_, hop, err := NewHop(addr, old.PEM, false, nil, netip.Addr{})
	if err != nil {
		t.Fatal(err)
	}
	first := hop.Client()

	// A document that carries no roots, and one that carries the same ones.
	for _, same := range []string{"", old.PEM} {
		if err := hop.Install(same); err != nil {
			t.Fatal(err)
		}
		if hop.Client() != first || hop.Trust() != rotationtest.Says(old) {
			t.Fatalf("installing %q changed the hop", same)
		}
	}

	// Roots that cannot be read are refused, retryably, and nothing changes.
	err = hop.Install("not a certificate")
	if err == nil {
		t.Fatal("unreadable roots were installed")
	}
	if _, fatal := exitcodes.Of(err); fatal {
		t.Fatalf("unreadable roots in a document would end the process: %v", err)
	}
	if hop.Client() != first || hop.Trust() != rotationtest.Says(old) {
		t.Fatal("a refused install changed the hop")
	}

	if err := hop.Install(old.PEM + next.PEM); err != nil {
		t.Fatal(err)
	}
	if hop.Client() == first || hop.Trust() != rotationtest.Says(old, next) {
		t.Fatalf("after installing both roots the hop trusts %s", hop.Trust())
	}

	// A plaintext hop stays plaintext, and names nothing.
	base, plain, err := NewHop(addr, "", true, nil, netip.Addr{})
	if err != nil {
		t.Fatal(err)
	}
	if err := plain.Install(next.PEM); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(base, "http://") || plain.Trust() != "" {
		t.Fatalf("a plaintext hop at %s names %q after an install", base, plain.Trust())
	}
}

// The control service and this connector each name a root by themselves, and
// 6net counts a node only where the two names are the same. So the control
// service's own tests write down what they expect a node to say at each step
// of a rotation, and this reads it back against what the connector would say
// of the same roots.
//
// The file is not kept in the repository; CI makes it on every change to
// either side (.github/workflows/ca-rotation.yml):
//
//	cd control && SIXNET_CA_ROTATION_FIXTURE=/tmp/rotation.json mix test test/sixnet/overlay/ca_rotation_test.exs
//	cd client && SIXNET_CA_ROTATION_FIXTURE=/tmp/rotation.json go test ./internal/enroll -run TestARootIsReplacedAndNamedAsControlNamesIt
func TestARootIsReplacedAndNamedAsControlNamesIt(t *testing.T) {
	path := os.Getenv("SIXNET_CA_ROTATION_FIXTURE")
	if path == "" {
		t.Skip("SIXNET_CA_ROTATION_FIXTURE is not set; see the comment above this test")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var recorded struct {
		Steps []struct {
			Step  string `json:"step"`
			Trust string `json:"trust"`
			Says  string `json:"says"`
		} `json:"steps"`
	}
	if err := json.Unmarshal(raw, &recorded); err != nil {
		t.Fatal(err)
	}
	if len(recorded.Steps) != 4 {
		t.Fatalf("%s holds %d steps, want the four of a rotation", path, len(recorded.Steps))
	}

	for _, step := range recorded.Steps {
		if step.Says == "" {
			t.Fatalf("step %q does not say what a node names; the file was made by an older control service", step.Step)
		}
		_, _, trust, err := Pinned(netip.MustParseAddrPort(rotatedGateway), step.Trust, false)
		if err != nil {
			t.Fatalf("step %q: %v", step.Step, err)
		}
		if trust != step.Says {
			t.Errorf("step %q: the connector names its roots %s, and the control service expects %s", step.Step, trust, step.Says)
		}
	}
}
