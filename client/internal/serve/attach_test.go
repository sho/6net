package serve

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// The running daemon presents an enrolment the owner of its state directory
// left for it, on the session and through the gateway it already has, as the
// node it already is. It reads the handoff once, deletes it, and what it
// writes down afterwards holds no secret.
func TestDaemonPresentsAnEnrolmentLeftForItAndStaysTheSameNode(t *testing.T) {
	const gatewayAddr, own = "fd06:6e7:0:1::1", "fd06:6e7:0:1::a"
	const nonce, preauth, credential = "the-second-tenants-word", "an-unused-preauth-key", "the-nodes-own-credential"
	const device, first, second = "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6", "5e0b1c2d-3f4a-4b5c-8d6e-f0a1b2c3d4e5", "7a2d3e4f-5b6c-4d7e-9f8a-b2c3d4e5f6a7"
	const network2 = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"

	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	node := tsnodetest.GatewayNode(t, ctx, []string{own}, []string{gatewayAddr})
	defer node.Close()
	if _, err := node.AdoptAddresses(ctx); err != nil {
		t.Fatal(err)
	}

	type presented struct {
		bearer string
		body   map[string]string
	}
	attaches := make(chan presented, 4)
	var gateway config.Gateway
	gateway, server := testGateway(t, gatewayAddr, 443, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case config.Path:
			if r.URL.Query().Get("since") == "" {
				json.NewEncoder(w).Encode(config.Document{RendererVersion: config.RendererVersion, Revision: 1, Gateway: gateway,
					Grants: []tsnode.ConfigGrant{{Org: "first", Address: own}}})
				return
			}
			<-r.Context().Done()
		case enroll.AttachPath:
			var body map[string]string
			raw, _ := io.ReadAll(r.Body)
			_ = json.Unmarshal(raw, &body)
			attaches <- presented{r.Header.Get("Authorization"), body}
			io.WriteString(w, `{"node_id":"`+device+`","network_id":"`+network2+`"}`)
		default:
			w.WriteHeader(204)
		}
	})

	store := &state.Store{Dir: t.TempDir()}
	identity := state.Node{NodeID: device, NodeCredential: credential, HeadURL: "https://head.example", Hostname: "box",
		GatewayAddr: gatewayAddr, GatewayPort: 443, CAPEM: gateway.CAPEM}
	if err := store.SaveNode(identity); err != nil {
		t.Fatal(err)
	}
	if err := store.StartClaims(device, state.Claim{Via: state.ViaLogin, EnrollmentID: first}); err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	var logs strings.Builder
	logf := func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		fmt.Fprintf(&logs, format+"\n", args...)
	}
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
	}
	look := make(chan time.Time)
	attendance := Attendance{Session: Session{Node: node}, Store: store, Identity: identity,
		Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + gatewayAddr + "]:443")}}
	done := make(chan error, 1)
	go func() {
		done <- runDaemon(ctx, Options{Interface: true}, attendance, logf, always(dial), reportTicks{attach: look})
	}()

	// With nothing left for it, the daemon attaches nothing.
	look <- time.Now()
	look <- time.Now()
	select {
	case <-attaches:
		t.Fatal("the daemon attached with no enrolment handed to it")
	default:
	}

	request := state.AttachRequest{ID: "8b3e4f5a-6c7d-4e8f-8a9b-c3d4e5f6a7b8", NodeID: device, Via: state.ViaEnrollment,
		NotAfter: time.Now().Add(time.Minute).UTC().Format(time.RFC3339), Enrollment: state.Enrollment{
			EnrollmentID: second, PreauthKey: preauth, Nonce: nonce, HeadURL: "https://head.example",
			ExpiresAt:   time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339),
			GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, GatewayCA: gateway.CAPEM,
		}}
	if err := store.OfferAttach(request); err != nil {
		t.Fatal(err)
	}
	look <- time.Now()

	var got presented
	select {
	case got = <-attaches:
	case err := <-done:
		t.Fatalf("the daemon stopped: %v", err)
	case <-ctx.Done():
		t.Fatal("the daemon never presented the enrolment")
	}
	if got.bearer != "Bearer "+credential || got.body["enrollment_id"] != second || got.body["nonce"] != nonce {
		t.Fatal("the enrolment was not presented with its nonce and the node's own credential")
	}

	var outcome state.AttachOutcome
	for {
		var err error
		if outcome, err = store.LoadAttachOutcome(); err == nil {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("the daemon never said what happened")
		case <-time.After(10 * time.Millisecond):
		}
	}
	if outcome.ID != request.ID || outcome.Result != state.AttachAttached || outcome.NetworkID != network2 || outcome.NodeID != device {
		t.Fatalf("outcome = %+v", outcome)
	}

	// A second look finds nothing: the handoff was taken once.
	look <- time.Now()
	look <- time.Now()
	select {
	case <-attaches:
		t.Fatal("the enrolment was presented twice")
	default:
	}

	cancel()
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Fatalf("daemon exit: %v", err)
	}

	// The same node: its credential and name are what they were.
	after, err := store.LoadNode()
	if err != nil || after.NodeID != device || after.NodeCredential != credential || after.Hostname != "box" {
		t.Fatalf("the identity changed: %v, %v", after, err)
	}
	if store.OnlyLogin(device) {
		t.Fatal("the machine's record does not say an organization was added")
	}
	// The enrolment's secrets are in no file the daemon left, and no log line.
	entries, err := os.ReadDir(store.Dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		raw, err := os.ReadFile(filepath.Join(store.Dir, entry.Name()))
		if err != nil {
			continue
		}
		if bytes.Contains(raw, []byte(nonce)) || bytes.Contains(raw, []byte(preauth)) {
			t.Fatalf("%s holds the enrolment's secret", entry.Name())
		}
	}
	mu.Lock()
	defer mu.Unlock()
	for _, secret := range []string{nonce, preauth, credential} {
		if strings.Contains(logs.String(), secret) {
			t.Fatal("the daemon logged a secret")
		}
	}
}

// A daemon that takes no enrolments looks for none once it is up, and writes that
// down with each status.
func TestADaemonThatTakesNoEnrolmentsLooksForNoneAndSaysSo(t *testing.T) {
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
		if r.URL.Path != config.Path {
			w.WriteHeader(204)
			return
		}
		if r.URL.Query().Get("since") == "" {
			json.NewEncoder(w).Encode(config.Document{RendererVersion: config.RendererVersion, Revision: 1, Gateway: gateway,
				Grants: []tsnode.ConfigGrant{{Org: "first", Address: own}}})
			return
		}
		<-r.Context().Done()
	})
	store := &state.Store{Dir: t.TempDir()}
	identity := state.Node{NodeID: "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6", NodeCredential: "cred", HeadURL: "https://head.example", Hostname: "box",
		GatewayAddr: gatewayAddr, GatewayPort: 443, CAPEM: gateway.CAPEM}
	if err := store.SaveNode(identity); err != nil {
		t.Fatal(err)
	}
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
	}
	look := make(chan time.Time)
	attendance := Attendance{Session: Session{Node: node}, Store: store, Identity: identity,
		Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + gatewayAddr + "]:443")}}
	done := make(chan error, 1)
	none := &state.EnrollmentsStatus{Reason: state.EnrollmentsNotAnnounced}
	go func() {
		done <- runDaemon(ctx, Options{Interface: true, Enrollments: none}, attendance, func(string, ...any) {}, always(dial), reportTicks{attach: look})
	}()
	for {
		if last, err := store.LoadStatus(); err == nil {
			if last.Enrollments == nil || *last.Enrollments != *none {
				t.Errorf("status.json says %+v of enrolments, want %+v", last.Enrollments, none)
			}
			break
		}
		select {
		case err := <-done:
			t.Fatalf("the daemon ended with %v before it wrote a status", err)
		case <-time.After(10 * time.Millisecond):
		}
	}
	// It is up, and its watcher would be there to be told to look.
	select {
	case look <- time.Now():
		t.Error("the daemon looks for enrolments")
	case <-time.After(200 * time.Millisecond):
	}
	cancel()
	<-done
}
