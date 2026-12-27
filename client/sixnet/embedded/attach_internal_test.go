package embedded

import (
	"context"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A running embedded node is given to a second organization by the
// application calling Attach, and by nothing else. It presents the enrollment
// with its own credential, stays the node it was, and takes the second
// organization's grant from the config document that follows.
func TestRunningNodeAttachesOnlyWhenAsked(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()

	const first, second, gateway = "fd06:6e7:0:1::a", "fd06:6e7:0:2::a", "fd06:6e7:0:1::1"
	const nonce, credential = "the-second-tenants-word", "the-nodes-own-credential"
	const phone, enrolled, added = "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6", "5e0b1c2d-3f4a-4b5c-8d6e-f0a1b2c3d4e5", "7a2d3e4f-5b6c-4d7e-9f8a-b2c3d4e5f6a7"
	const network2 = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
	// An enrollment is for this installation when it names the gateway
	// certificate the node holds.
	certified := httptest.NewTLSServer(nil)
	ca := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: certified.Certificate().Raw}))
	certified.Close()
	tsNode := tsnodetest.GatewayNode(t, ctx, []string{first, second}, []string{gateway})
	defer tsNode.Close()

	store := &state.Store{Dir: t.TempDir()}
	stored := state.Node{NodeID: phone, NodeCredential: credential, HeadURL: "https://head.example", Hostname: "iphone",
		LastRevision: state.NoRevision, GatewayAddr: gateway, GatewayPort: 443, CAPEM: ca}
	if err := store.SaveNode(stored); err != nil {
		t.Fatal(err)
	}
	if err := store.StartClaims(phone, state.Claim{Via: state.ViaEnrollment, EnrollmentID: enrolled}); err != nil {
		t.Fatal(err)
	}

	var attaches atomic.Int32
	attached := make(chan struct{})
	document := func(revision int64, grants ...tsnode.ConfigGrant) config.Document {
		return config.Document{RendererVersion: config.RendererVersion, Revision: revision, NodeID: phone,
			Gateway: config.Gateway{Address: gateway, Port: 443, CAPEM: ca}, Grants: grants}
	}
	inFirst := tsnode.ConfigGrant{OrgID: "org-1", Org: "acme", Address: first, Label: "iphone"}
	inSecond := tsnode.ConfigGrant{OrgID: "org-2", Org: "beta", Address: second, Label: "iphone"}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case report.Path:
			w.WriteHeader(http.StatusNoContent)
		case config.Path:
			switch r.URL.Query().Get("since") {
			case "":
				json.NewEncoder(w).Encode(document(1, inFirst))
			case "1":
				// The control plane renders the second grant once the claim is made.
				select {
				case <-attached:
					json.NewEncoder(w).Encode(document(2, inFirst, inSecond))
				case <-r.Context().Done():
				}
			default:
				<-r.Context().Done()
			}
		case enroll.AttachPath:
			var body map[string]string
			raw, _ := io.ReadAll(r.Body)
			_ = json.Unmarshal(raw, &body)
			if r.Header.Get("Authorization") != "Bearer "+credential || body["nonce"] != nonce || body["enrollment_id"] != added {
				t.Error("the enrollment was not presented with its nonce and the node's own credential")
			}
			if attaches.Add(1) == 1 {
				close(attached)
			}
			io.WriteString(w, `{"node_id":"`+phone+`","network_id":"`+network2+`"}`)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	base, hop := plaintextHop(t, srv)
	n, _, err := startNode(ctx, tsNode, []netip.Addr{netip.MustParseAddr(first)}, stored, store, base, hop,
		time.Now(), 0, 0, 5*time.Second, t.Logf, nil)
	if err != nil {
		t.Fatalf("startNode: %v", err)
	}
	defer n.Close()

	// Up, and in one organization. Coming up attached nothing.
	if grants := n.Grants(); len(grants) != 1 || grants[0].Org != "acme" {
		t.Fatalf("grants = %+v", grants)
	}
	if attaches.Load() != 0 {
		t.Fatal("the node attached without being asked")
	}

	enrollment := state.Enrollment{EnrollmentID: added, PreauthKey: "unused", Nonce: nonce, HeadURL: "https://head.example",
		ExpiresAt: time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339), GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, GatewayCA: ca}

	// Not presented at all when it is for somewhere else, or too old.
	elsewhere := enrollment
	elsewhere.HeadURL = "https://head.elsewhere.example"
	if _, err := n.Attach(ctx, elsewhere); !errors.Is(err, enroll.ErrOtherInstallation) {
		t.Fatalf("attach to another installation = %v", err)
	}
	stale := enrollment
	stale.ExpiresAt = time.Now().Add(-time.Minute).UTC().Format(time.RFC3339)
	if _, err := n.Attach(ctx, stale); !errors.Is(err, enroll.ErrAttachExpired) {
		t.Fatalf("attach with an expired enrollment = %v", err)
	}
	unnamed := enrollment
	unnamed.GatewayCA = ""
	if _, err := n.Attach(ctx, unnamed); !errors.Is(err, enroll.ErrUncheckedInstallation) {
		t.Fatalf("attach with an enrollment that names no certificate = %v", err)
	}
	if attaches.Load() != 0 {
		t.Fatal("a refused enrollment was presented")
	}

	network, err := n.Attach(ctx, enrollment)
	if err != nil || network != network2 {
		t.Fatalf("attach = %q, %v", network, err)
	}
	for len(n.Grants()) != 2 {
		select {
		case <-ctx.Done():
			t.Fatalf("the second organization's grant never arrived: %+v", n.Grants())
		case <-time.After(10 * time.Millisecond):
		}
	}
	if grants := n.Grants(); grants[0] != inFirst || grants[1] != inSecond {
		t.Fatalf("grants = %+v, want the one it had and the new one", grants)
	}
	// The same node, with the claim on record.
	if n.NodeID() != phone {
		t.Fatalf("node id = %s", n.NodeID())
	}
	after, err := store.LoadNode()
	if err != nil || after.NodeCredential != credential || after.Hostname != "iphone" {
		t.Fatalf("the identity changed: %v, %v", after, err)
	}
	claims, err := store.LoadClaims(phone)
	if err != nil || len(claims) != 2 || claims[1].EnrollmentID != added || claims[1].NetworkID != network2 || claims[1].Uncertain {
		t.Fatalf("claims = %+v, %v", claims, err)
	}
}
