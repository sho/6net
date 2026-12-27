package selfupdate

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/sho/6net/client/internal/contracttest"
)

// The control plane's start-up check reads the same file: an address is a
// manifest's to both, or to neither.
func TestManifestAddressesAreTheOnesTheControlPlaneAccepts(t *testing.T) {
	var cases struct {
		Accepted []struct{ URL, Signature string }
		Rejected []struct{ URL, Why string }
	}
	if err := json.Unmarshal(contracttest.Read(t, "connector/manifest_urls.json"), &cases); err != nil {
		t.Fatal(err)
	}
	if len(cases.Accepted) == 0 || len(cases.Rejected) == 0 {
		t.Fatal("the fixture names no cases")
	}
	for _, c := range cases.Accepted {
		got, err := signatureAddress(c.URL)
		if err != nil || got != c.Signature {
			t.Errorf("signatureAddress(%q) = %q, %v; want %q", c.URL, got, err, c.Signature)
		}
	}
	for _, c := range cases.Rejected {
		if got, err := signatureAddress(c.URL); err == nil {
			t.Errorf("signatureAddress(%q) = %q; want a refusal, for %s", c.URL, got, c.Why)
		}
	}
}

// A query string used to be fetched, and its signature asked for at
// "?track=stable.sig": the suffix landed on the query, not the path.
func TestARefusedManifestAddressIsNeverAsked(t *testing.T) {
	public, private := newKey(t)
	var asked atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked.Add(1)
		if strings.HasSuffix(r.URL.Path, ".sig") || strings.HasSuffix(r.URL.RawQuery, ".sig") {
			w.Write(sign(private, manifestJSON))
			return
		}
		w.Write([]byte(manifestJSON))
	}))
	defer server.Close()

	checker := Checker{Verify: Pinned(public), HTTP: server.Client()}
	if _, err := checker.Manifest(t.Context(), server.URL+"/manifest.json"); err != nil {
		t.Fatalf("the plain address was refused: %v", err)
	}
	asked.Store(0)

	host := strings.TrimPrefix(server.URL, "https://")
	for _, address := range []string{
		server.URL + "/manifest.json?track=stable",
		server.URL + "/manifest.json?",
		server.URL + "/manifest.json#stable",
		server.URL + "/manifest.json#",
		"https://user:secret@" + host + "/manifest.json",
		server.URL,
		server.URL + "/",
	} {
		_, err := checker.Manifest(t.Context(), address)
		if err == nil || !strings.Contains(err.Error(), "the manifest address is not https://HOST[:PORT]/PATH") {
			t.Errorf("Manifest(%q): %v, want a refusal", address, err)
		}
		if err != nil && strings.Contains(err.Error(), "secret") {
			t.Errorf("the refusal repeats the address's credentials: %v", err)
		}
	}
	if asked.Load() != 0 {
		t.Fatalf("%d request(s) were made for an address that is refused", asked.Load())
	}
}
