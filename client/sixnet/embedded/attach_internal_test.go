package embedded

import (
	"context"
	"encoding/json"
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
	tsNode := tsnodetest.GatewayNode(t, ctx, []string{first, second}, []string{gateway})
	defer tsNode.Close()

	store := &state.Store{Dir: t.TempDir()}
	stored := state.Node{NodeID: "phone-1", NodeCredential: credential, HeadURL: "https://head.example", Hostname: "iphone",
		LastRevision: state.NoRevision, GatewayAddr: gateway, GatewayPort: 443}
	if err := store.SaveNode(stored); err != nil {
		t.Fatal(err)
	}
	if err := store.StartClaims("phone-1", state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enrollment-1"}); err != nil {
		t.Fatal(err)
	}

	var attaches atomic.Int32
	attached := make(chan struct{})
	document := func(revision int64, grants ...tsnode.ConfigGrant) config.Document {
		return config.Document{RendererVersion: config.RendererVersion, Revision: revision, NodeID: "phone-1",
			Gateway: config.Gateway{Address: gateway, Port: 443}, Grants: grants}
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
			if r.Header.Get("Authorization") != "Bearer "+credential || body["nonce"] != nonce || body["enrollment_id"] != "enrollment-2" {
				t.Error("the enrollment was not presented with its nonce and the node's own credential")
			}
			if attaches.Add(1) == 1 {
				close(attached)
			}
			io.WriteString(w, `{"node_id":"phone-1","network_id":"org-2"}`)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	n, _, err := startNode(ctx, tsNode, []netip.Addr{netip.MustParseAddr(first)}, stored, store, srv.URL, srv.Client(),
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

	enrollment := state.Enrollment{EnrollmentID: "enrollment-2", PreauthKey: "unused", Nonce: nonce, HeadURL: "https://head.example",
		ExpiresAt: time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339), GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443}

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
	if attaches.Load() != 0 {
		t.Fatal("a refused enrollment was presented")
	}

	network, err := n.Attach(ctx, enrollment)
	if err != nil || network != "org-2" {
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
	if n.NodeID() != "phone-1" {
		t.Fatalf("node id = %s", n.NodeID())
	}
	after, err := store.LoadNode()
	if err != nil || after.NodeCredential != credential || after.Hostname != "iphone" {
		t.Fatalf("the identity changed: %v, %v", after, err)
	}
	claims, err := store.LoadClaims("phone-1")
	if err != nil || len(claims) != 2 || claims[1].EnrollmentID != "enrollment-2" || claims[1].NetworkID != "org-2" {
		t.Fatalf("claims = %+v, %v", claims, err)
	}
}
