package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A revoked gateway exits 3 and says why, whoever says it first and however
// far the gateway had got. An outage of the head is waited out, and a
// cancelled gateway still exits 0.
func TestARevokedGatewayExitsEnrollRefused(t *testing.T) {
	for _, tc := range []struct {
		name string
		by   string // who says it
		at   string // the request the control plane is holding by then, if it got that far
		code int
		// The control plane answers the first poll after the document that it knows
		// no place at the gateway's address.
		refused bool
	}{
		{name: "by the head", by: "head", at: config.Path, code: exitcodes.EnrollRefused},
		{name: "by the head, after the control plane knew no place at its address", by: "head", at: config.Path, code: exitcodes.EnrollRefused, refused: true},
		{name: "by the head, while it waits for its certificate", by: "head", at: gateway.CertPath, code: exitcodes.EnrollRefused},
		{name: "by the head, before it starts", by: "head", code: exitcodes.EnrollRefused},
		{name: "by the config channel", by: "config channel", at: config.Path, code: exitcodes.EnrollRefused},
		{name: "not revoked", by: "nobody", at: config.Path, code: exitcodes.OK},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
			defer cancel()
			head := tsnodetest.NewHead(t)
			held, revoke := make(chan struct{}, 1), make(chan struct{})
			var refusals atomic.Int32
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				hold := func() {
					held <- struct{}{}
					select {
					case <-revoke:
						http.Error(w, `{"error":"node_revoked"}`, http.StatusUnauthorized)
					case <-r.Context().Done():
					}
				}
				switch r.URL.Path {
				case gateway.CertPath:
					var body struct {
						Addresses []netip.Addr `json:"addresses"`
					}
					if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
						t.Error(err)
					}
					if tc.at == gateway.CertPath {
						hold()
						return
					}
					json.NewEncoder(w).Encode(selfSigned(t, body.Addresses))
				case config.Path:
					if r.URL.Query().Has("since") {
						if tc.refused && refusals.Add(1) == 1 {
							http.Error(w, `{"error":"unknown_peer"}`, http.StatusForbidden)
							return
						}
						hold()
						return
					}
					json.NewEncoder(w).Encode(config.Document{
						RendererVersion: config.RendererVersion, Revision: 1, NodeID: "gateway",
						Grants: []tsnode.ConfigGrant{{Org: "acme", Address: r.Header.Get(gateway.PeerHeader)}},
					})
				default:
					w.WriteHeader(http.StatusNoContent)
				}
			}))
			defer upstream.Close()

			store := &state.Store{Dir: t.TempDir()}
			head.Enroll(t, ctx, filepath.Join(store.Dir, state.TSNetDir))
			seedNode(t, store.Dir)
			restartEnvironment(t, store.Dir)
			t.Setenv(enroll.VarHeadURL, head.URL)
			t.Setenv(gateway.VarUpstream, upstream.URL)
			// One of the gateways that gets as far as joining is told to leave
			// open a connection whose access is withdrawn, and says so as it
			// starts; the others are not, and say nothing of it.
			leavesOpen := tc.by == "nobody"
			if leavesOpen {
				t.Setenv(gateway.VarLeaveWithdrawnOpen, "1")
			}
			// Left by an earlier revocation that was undone: a served gateway
			// clears it.
			if err := store.MarkRevoked(time.Now(), "test"); err != nil {
				t.Fatal(err)
			}
			if tc.at == "" {
				head.Answer(tsnodetest.LateNodeNotFound)
			}

			stop, cancelRun := context.WithCancel(ctx)
			defer cancelRun()
			var stdout, stderr lockedBuffer
			done := make(chan int, 1)
			go func() { done <- run(stop, nil, &stdout, &stderr) }()
			if tc.at != "" {
				select {
				case <-held:
				case code := <-done:
					t.Fatalf("exit %d before it was running:\n%s", code, stderr.String())
				}
			}
			if tc.at == config.Path {
				if last, err := store.LoadStatus(); !state.IsNoStatus(err) {
					t.Fatalf("a served gateway kept the mark of a revocation: %+v, %v", last, err)
				}
			}
			before, err := store.LoadNode()
			if err != nil {
				t.Fatal(err)
			}

			switch {
			case tc.at == "":
			case tc.by == "head":
				head.Fails(t, 1, tsnodetest.Outages()["503 with the same words"])
				select {
				case code := <-done:
					t.Fatalf("an outage ended the gateway: exit %d:\n%s", code, stderr.String())
				default:
				}
				head.Answer(tsnodetest.NodeNotFound)
			case tc.by == "config channel":
				close(revoke)
			case tc.by == "nobody":
				cancelRun()
			}

			if code := <-done; code != tc.code {
				t.Fatalf("exit %d, want %d:\n%s", code, tc.code, stderr.String())
			}
			if said := strings.Contains(stdout.String(), gateway.VarLeaveWithdrawnOpen+" is set: "); said != leavesOpen {
				t.Fatalf("said that %s is set: %t, want %t:\n%s", gateway.VarLeaveWithdrawnOpen, said, leavesOpen, stdout.String())
			}
			last, err := store.LoadStatus()
			if tc.code == exitcodes.OK {
				if stderr.String() != "" || !state.IsNoStatus(err) {
					t.Fatalf("a cancelled gateway said %q and wrote %+v (%v)", stderr.String(), last, err)
				}
				return
			}
			if !strings.Contains(stderr.String(), tsnode.ErrNodeRevoked.Error()) {
				t.Fatalf("the exit does not say why:\n%s", stderr.String())
			}
			if joined := strings.Contains(stdout.String(), " joined as "); joined != (tc.at != "") {
				t.Fatalf("joined = %v:\n%s", joined, stdout.String())
			}
			if err != nil || last.State != state.StateRevoked {
				t.Fatalf("status = %+v, %v", last, err)
			}
			if after, err := store.LoadNode(); err != nil || after != before {
				t.Fatalf("node.json = %v, %v; want it untouched", after, err)
			}
		})
	}
}

// lockedBuffer is a buffer for a gateway's output, which its loops write to at
// once, and go on writing to for a moment after it has exited.
type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// selfSigned is the certificate endpoint's answer, with a leaf that is its own
// root.
func selfSigned(t *testing.T, addresses []netip.Addr) map[string]any {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Error(err)
		return nil
	}
	leaf := &x509.Certificate{
		SerialNumber: big.NewInt(1), NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	for _, address := range addresses {
		leaf.IPAddresses = append(leaf.IPAddresses, net.IP(address.AsSlice()))
	}
	der, err := x509.CreateCertificate(rand.Reader, leaf, leaf, &key.PublicKey, key)
	if err != nil {
		t.Error(err)
		return nil
	}
	sec1, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Error(err)
		return nil
	}
	certificate := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
	return map[string]any{
		"certificate_pem": certificate, "ca_pem": certificate,
		"private_key_pem": string(pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: sec1})),
		"not_before":      leaf.NotBefore, "not_after": leaf.NotAfter,
	}
}
