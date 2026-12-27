package enroll

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

const (
	attachNonce      = "the-tenants-word"
	attachCredential = "the-devices-own-credential"
)

var attachNow = time.Date(2026, 12, 28, 12, 0, 0, 0, time.UTC)

func attachIdentity() state.Node {
	return state.Node{
		NodeID: "node-1", NodeCredential: attachCredential, LastRevision: state.NoRevision,
		HeadURL: "https://head.example", Hostname: "box", Origin: "https://control.example",
		GatewayAddr: "fd06:6e7:0:1::1", GatewayPort: 443, CAPEM: "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n",
	}
}

func attachEnrollment() state.Enrollment {
	return state.Enrollment{
		EnrollmentID: "enrollment-2", PreauthKey: "unused-key", Nonce: attachNonce,
		HeadURL: "https://head.example/", ExpiresAt: attachNow.Add(10 * time.Minute).Format(time.RFC3339),
		// The gateway's address in the enrolment's own network, which is not
		// the one the node reaches 6net through.
		GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, GatewayCA: "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----",
	}
}

// The attach is the nonce and the credential together, on the node's own hop.
func TestAttachPresentsTheNonceWithTheNodesCredential(t *testing.T) {
	var seen *http.Request
	var body map[string]string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen = r
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &body)
		_ = json.NewEncoder(w).Encode(map[string]string{"node_id": "node-1", "network_id": "network-2"})
	}))
	defer server.Close()

	attached, err := Attach(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
	if err != nil {
		t.Fatal(err)
	}
	if attached != (Attached{NodeID: "node-1", NetworkID: "network-2"}) {
		t.Fatalf("attached = %+v", attached)
	}
	if seen.Method != http.MethodPost || seen.URL.Path != AttachPath {
		t.Fatalf("called %s %s", seen.Method, seen.URL.Path)
	}
	if got := seen.Header.Get("Authorization"); got != "Bearer "+attachCredential {
		t.Fatal("the attach did not present the node's credential")
	}
	if seen.Header.Get("X-Node-Capver") == "" {
		t.Fatal("the attach did not declare a capver")
	}
	if len(body) != 2 || body["enrollment_id"] != "enrollment-2" || body["nonce"] != attachNonce {
		t.Fatalf("the attach sent fields %d, want the enrolment id and the nonce and nothing else", len(body))
	}
}

// A device with no identity has nothing to attach, and an enrolment's nonce is
// never sent without a credential beside it.
func TestAttachIsNeverMadeWithANonceAlone(t *testing.T) {
	called := false
	server := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { called = true }))
	defer server.Close()

	for name, identity := range map[string]state.Node{
		"no identity":   {},
		"no credential": {NodeID: "node-1", HeadURL: "https://head.example"},
	} {
		t.Run(name, func(t *testing.T) {
			_, err := Attach(t.Context(), server.Client(), server.URL, identity, attachEnrollment())
			if err == nil || called {
				t.Fatalf("attach = %v, called %t: want a refusal before the network", err, called)
			}
		})
	}
}

func TestAttachRefusals(t *testing.T) {
	for name, tc := range map[string]struct {
		status   int
		body     string
		reason   string
		code     int
		fatal    bool
		definite bool
	}{
		"refused":             {403, `{"error":"refused"}`, "refused", exitcodes.EnrollRefused, true, true},
		"compromised":         {403, `{"error":"compromised"}`, "compromised", exitcodes.EnrollRefused, true, true},
		"already claimed":     {409, `{"error":"already_claimed"}`, "already_claimed", exitcodes.Usage, true, true},
		"organization closed": {409, `{"error":"organization_closed"}`, "organization_closed", exitcodes.Usage, true, true},
		"invalid request":     {422, `{"error":"invalid_request"}`, "invalid_request", exitcodes.Usage, true, true},
		"bad credential":      {401, `{"error":"bad_credential"}`, "bad_credential", 0, false, false},
		"revoked":             {401, `{"error":"node_revoked"}`, "node_revoked", 0, false, false},
		"gateway down":        {502, `<html>` + attachNonce + `</html>`, "", 0, false, false},
		// A response that echoes what was sent is not repeated to anyone.
		"an echo of the request": {403, `{"error":"` + attachNonce + `"}`, "", exitcodes.EnrollRefused, true, true},
	} {
		t.Run(name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, tc.body)
			}))
			defer server.Close()

			_, err := Attach(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
			var refused *AttachError
			if !errors.As(err, &refused) {
				t.Fatalf("attach = %v, want an AttachError", err)
			}
			if refused.StatusCode != tc.status || refused.Reason != tc.reason || refused.Definite() != tc.definite {
				t.Fatalf("refusal = %d %q definite %t", refused.StatusCode, refused.Reason, refused.Definite())
			}
			if code, fatal := exitcodes.Of(err); fatal != tc.fatal || code != tc.code {
				t.Fatalf("exit = %d fatal %t, want %d fatal %t", code, fatal, tc.code, tc.fatal)
			}
			for _, secret := range []string{attachNonce, attachCredential} {
				if strings.Contains(err.Error(), secret) {
					t.Fatalf("the refusal prints a secret: %v", err)
				}
			}
		})
	}

	t.Run("capver too old", func(t *testing.T) {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusUpgradeRequired)
			_, _ = io.WriteString(w, `{"error":"capver_too_old","floor":99}`)
		}))
		defer server.Close()
		_, err := Attach(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
		if code, _ := exitcodes.Of(err); code != exitcodes.CapverTooOld {
			t.Fatalf("attach = %v, want exit %d", err, exitcodes.CapverTooOld)
		}
	})

	t.Run("an answer for another node", func(t *testing.T) {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = io.WriteString(w, `{"node_id":"somebody-else","network_id":"network-2"}`)
		}))
		defer server.Close()
		if _, err := Attach(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment()); err == nil {
			t.Fatal("an answer naming another node was taken as this node's")
		}
	})

	t.Run("a transport failure names no secret", func(t *testing.T) {
		server := httptest.NewServer(http.NotFoundHandler())
		server.Close()
		_, err := Attach(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
		if err == nil || strings.Contains(err.Error(), attachNonce) || strings.Contains(err.Error(), attachCredential) {
			t.Fatalf("attach = %v", err)
		}
	})
}

func TestSameInstallation(t *testing.T) {
	if err := SameInstallation(attachIdentity(), attachEnrollment()); err != nil {
		t.Fatalf("the same installation, by another network's gateway address, was refused: %v", err)
	}
	for name, change := range map[string]func(*state.Enrollment){
		"another head":   func(e *state.Enrollment) { e.HeadURL = "https://head.elsewhere.example" },
		"another origin": func(e *state.Enrollment) { e.Origin = "https://control.elsewhere.example" },
		"another gateway CA": func(e *state.Enrollment) {
			e.GatewayCA = "-----BEGIN CERTIFICATE-----\nBBBB\n-----END CERTIFICATE-----\n"
		},
		"another gateway port":   func(e *state.Enrollment) { e.GatewayPort = 8443 },
		"no head named":          func(e *state.Enrollment) { e.HeadURL = "" },
		"a head that only looks": func(e *state.Enrollment) { e.HeadURL = "https://head.example.evil.example" },
	} {
		t.Run(name, func(t *testing.T) {
			e := attachEnrollment()
			change(&e)
			if err := SameInstallation(attachIdentity(), e); !errors.Is(err, ErrOtherInstallation) {
				t.Fatalf("= %v, want %v", err, ErrOtherInstallation)
			}
		})
	}
	t.Run("a node with no head on record", func(t *testing.T) {
		identity := attachIdentity()
		identity.HeadURL = ""
		e := attachEnrollment()
		e.HeadURL = ""
		if err := SameInstallation(identity, e); !errors.Is(err, ErrOtherInstallation) {
			t.Fatalf("= %v, want %v", err, ErrOtherInstallation)
		}
	})
}

// Spend keeps the machine's record of who holds it true on either side of the
// call: it can err only towards "another tenant may hold it".
func TestSpendKeepsTheClaimsRecord(t *testing.T) {
	answer := func(status int, body string) (*httptest.Server, *int) {
		calls := 0
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			calls++
			w.WriteHeader(status)
			_, _ = io.WriteString(w, body)
		}))
		t.Cleanup(server.Close)
		return server, &calls
	}
	started := func(t *testing.T) *state.Store {
		store := &state.Store{Dir: t.TempDir()}
		if err := store.StartClaims("node-1", state.Claim{Via: state.ViaLogin, EnrollmentID: "enrollment-1"}); err != nil {
			t.Fatal(err)
		}
		return store
	}
	ok := `{"node_id":"node-1","network_id":"network-2"}`

	t.Run("attached: the claim and its network are on record", func(t *testing.T) {
		server, _ := answer(200, ok)
		store := started(t)
		attached, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), attachEnrollment(), state.ViaEnrollment, attachNow)
		if err != nil || attached.NetworkID != "network-2" {
			t.Fatalf("spend = %+v, %v", attached, err)
		}
		claims, err := store.LoadClaims("node-1")
		if err != nil || len(claims) != 2 || claims[1].Via != state.ViaEnrollment || claims[1].NetworkID != "network-2" {
			t.Fatalf("claims = %+v, %v", claims, err)
		}
		if store.OnlyLogin("node-1") {
			t.Fatal("a device given to an organization still reads as held by login alone")
		}
	})

	t.Run("no answer: the claim stays, because it may have been made", func(t *testing.T) {
		server, _ := answer(502, "")
		store := started(t)
		if _, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), attachEnrollment(), state.ViaEnrollment, attachNow); err == nil {
			t.Fatal("spend succeeded on a 502")
		}
		if store.OnlyLogin("node-1") {
			t.Fatal("an attach that may have happened was forgotten")
		}
	})

	t.Run("refused: the claim is taken back", func(t *testing.T) {
		server, _ := answer(403, `{"error":"refused"}`)
		store := started(t)
		if _, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), attachEnrollment(), state.ViaEnrollment, attachNow); err == nil {
			t.Fatal("spend succeeded on a refusal")
		}
		if !store.OnlyLogin("node-1") {
			t.Fatal("a refused attach left a claim nobody holds")
		}
	})

	t.Run("already claimed: the tenant does hold it, so the claim stays", func(t *testing.T) {
		server, _ := answer(409, `{"error":"already_claimed"}`)
		store := started(t)
		_, _ = Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), attachEnrollment(), state.ViaEnrollment, attachNow)
		if store.OnlyLogin("node-1") {
			t.Fatal("a tenant that already holds the device was forgotten")
		}
	})

	t.Run("an identity with no record stays without one", func(t *testing.T) {
		server, _ := answer(200, ok)
		store := &state.Store{Dir: t.TempDir()}
		if _, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), attachEnrollment(), state.ViaLogin, attachNow); err != nil {
			t.Fatal(err)
		}
		if store.OnlyLogin("node-1") {
			t.Fatal("a login added to an identity of unknown origin reads as its only holder")
		}
	})

	for name, tc := range map[string]struct {
		change func(*state.Enrollment)
		want   error
	}{
		"expired":              {func(e *state.Enrollment) { e.ExpiresAt = attachNow.Add(-time.Second).Format(time.RFC3339) }, ErrAttachExpired},
		"unreadable expiry":    {func(e *state.Enrollment) { e.ExpiresAt = "soon" }, ErrAttachExpired},
		"another installation": {func(e *state.Enrollment) { e.HeadURL = "https://head.elsewhere.example" }, ErrOtherInstallation},
	} {
		t.Run(name+": not presented, and not recorded", func(t *testing.T) {
			server, calls := answer(200, ok)
			store := started(t)
			e := attachEnrollment()
			tc.change(&e)
			_, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), e, state.ViaEnrollment, attachNow)
			if !errors.Is(err, tc.want) || *calls != 0 {
				t.Fatalf("spend = %v after %d call(s), want %v and none", err, *calls, tc.want)
			}
			if !store.OnlyLogin("node-1") {
				t.Fatal("an enrolment that was never presented was recorded as a claim")
			}
		})
	}

	t.Run("a record that cannot be read already says the careful thing, so the attach goes on", func(t *testing.T) {
		server, calls := answer(200, ok)
		store := &state.Store{Dir: t.TempDir()}
		if err := os.Mkdir(filepath.Join(store.Dir, "claims.json"), 0o700); err != nil {
			t.Fatal(err)
		}
		if _, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), attachEnrollment(), state.ViaLogin, attachNow); err != nil || *calls != 1 {
			t.Fatalf("spend = %v after %d call(s)", err, *calls)
		}
		if store.OnlyLogin("node-1") {
			t.Fatal("an unreadable record reads as login alone")
		}
	})

	t.Run("how the claim is made must be said", func(t *testing.T) {
		server, calls := answer(200, ok)
		if _, err := Spend(context.Background(), server.Client(), server.URL, started(t), attachIdentity(), attachEnrollment(), "", attachNow); err == nil || *calls != 0 {
			t.Fatalf("spend = %v after %d call(s)", err, *calls)
		}
	})
}

// The exchange is where an identity's record begins.
func TestExchangeBeginsTheClaimsRecord(t *testing.T) {
	for via, onlyLogin := range map[string]bool{state.ViaLogin: true, "": false, state.ViaEnrollment: false} {
		t.Run("via "+via, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = io.WriteString(w, `{"node_id":"node-1","node_credential":"cred","runtime_token":""}`)
			}))
			defer server.Close()
			store := &state.Store{Dir: t.TempDir()}
			// What an earlier identity left behind.
			if err := store.StartClaims("node-0", state.Claim{Via: state.ViaLogin}); err != nil {
				t.Fatal(err)
			}
			env := Env{HeadURL: "https://head.example", EnrollmentID: "enrollment-1", Nonce: "n", Hostname: "box", StateDir: store.Dir, Via: via}
			if _, err := Exchange(t.Context(), server.Client(), server.URL, env, store); err != nil {
				t.Fatal(err)
			}
			if got := store.OnlyLogin("node-1"); got != onlyLogin {
				t.Fatalf("OnlyLogin = %t, want %t", got, onlyLogin)
			}
			claims, err := store.LoadClaims("node-1")
			if err != nil || len(claims) != 1 || claims[0].EnrollmentID != "enrollment-1" {
				t.Fatalf("claims = %+v, %v", claims, err)
			}
		})
	}
}
