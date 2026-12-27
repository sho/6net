package enroll

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

const (
	attachNonce        = "the-tenants-word"
	attachCredential   = "the-devices-own-credential"
	attachEnrollmentID = "00000000-0000-4000-8000-0000000000e2"
)

// testCA is a trust root of its own for each n, made once.
var testCAs = map[int]string{}

func testCA(n int) string {
	if text, ok := testCAs[n]; ok {
		return text
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		panic(err)
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(int64(n)), Subject: pkix.Name{CommonName: "gateway root " + strconv.Itoa(n)},
		NotBefore: attachNow.Add(-time.Hour), NotAfter: attachNow.Add(24 * time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		panic(err)
	}
	testCAs[n] = string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
	return testCAs[n]
}

var attachNow = time.Date(2026, 12, 28, 12, 0, 0, 0, time.UTC)

func attachIdentity() state.Node {
	return state.Node{
		NodeID: "node-1", NodeCredential: attachCredential, LastRevision: state.NoRevision,
		HeadURL: "https://head.example", Hostname: "box", Origin: "https://control.example",
		GatewayAddr: "fd06:6e7:0:1::1", GatewayPort: 443, CAPEM: testCA(1),
	}
}

func attachEnrollment() state.Enrollment {
	return state.Enrollment{
		EnrollmentID: attachEnrollmentID, PreauthKey: "unused-key", Nonce: attachNonce,
		HeadURL: "https://head.example/", ExpiresAt: attachNow.Add(10 * time.Minute).Format(time.RFC3339),
		// The gateway's address in the enrolment's own network, which is not
		// the one the node reaches 6net through.
		GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, GatewayCA: "\n" + strings.ReplaceAll(testCA(1), "\n", "\r\n"),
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
		_ = json.NewEncoder(w).Encode(map[string]string{"node_id": "node-1", "network_id": "00000000-0000-4000-8000-0000000000b2"})
	}))
	defer server.Close()

	attached, err := Attach(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
	if err != nil {
		t.Fatal(err)
	}
	if attached != (Attached{NodeID: "node-1", NetworkID: "00000000-0000-4000-8000-0000000000b2"}) {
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
	if len(body) != 2 || body["enrollment_id"] != attachEnrollmentID || body["nonce"] != attachNonce {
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
			_, _ = io.WriteString(w, `{"node_id":"somebody-else","network_id":"00000000-0000-4000-8000-0000000000b2"}`)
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
			e.GatewayCA = testCA(2)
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
	// Neither side may leave the gateway out: an enrolment that names no
	// certificate or port has not been shown to be for this 6net.
	for name, change := range map[string]func(*state.Node, *state.Enrollment){
		"the enrolment names no gateway CA":   func(_ *state.Node, e *state.Enrollment) { e.GatewayCA = "" },
		"the enrolment names no gateway port": func(_ *state.Node, e *state.Enrollment) { e.GatewayPort = 0 },
		"the node has no gateway CA":          func(n *state.Node, _ *state.Enrollment) { n.CAPEM = "" },
		"the node has no gateway port":        func(n *state.Node, _ *state.Enrollment) { n.GatewayPort = 0 },
		"a CA that is not a certificate": func(_ *state.Node, e *state.Enrollment) {
			e.GatewayCA = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
		},
	} {
		t.Run(name, func(t *testing.T) {
			identity, e := attachIdentity(), attachEnrollment()
			change(&identity, &e)
			if err := SameInstallation(identity, e); !errors.Is(err, ErrUncheckedInstallation) {
				t.Fatalf("= %v, want %v", err, ErrUncheckedInstallation)
			}
		})
	}
	// The certificates are compared as sets: the same ones in another order
	// match, and one more or one fewer does not.
	t.Run("the same certificates in another order", func(t *testing.T) {
		identity, e := attachIdentity(), attachEnrollment()
		identity.CAPEM, e.GatewayCA = testCA(1)+testCA(2), testCA(2)+"\n\n"+testCA(1)
		if err := SameInstallation(identity, e); err != nil {
			t.Fatalf("= %v, want a match", err)
		}
	})
	t.Run("one certificate more", func(t *testing.T) {
		identity, e := attachIdentity(), attachEnrollment()
		e.GatewayCA = testCA(1) + testCA(2)
		if err := SameInstallation(identity, e); !errors.Is(err, ErrOtherInstallation) {
			t.Fatalf("= %v, want %v", err, ErrOtherInstallation)
		}
	})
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
	ok := `{"node_id":"node-1","network_id":"00000000-0000-4000-8000-0000000000b2"}`

	t.Run("attached: the claim and its network are on record", func(t *testing.T) {
		server, _ := answer(200, ok)
		store := started(t)
		attached, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow)
		if err != nil || attached.NetworkID != "00000000-0000-4000-8000-0000000000b2" {
			t.Fatalf("spend = %+v, %v", attached, err)
		}
		claims, err := store.LoadClaims("node-1")
		if err != nil || len(claims) != 2 || claims[1].Via != state.ViaEnrollment || claims[1].Uncertain ||
			claims[1].NetworkID != "00000000-0000-4000-8000-0000000000b2" {
			t.Fatalf("claims = %+v, %v", claims, err)
		}
		if store.OnlyLogin("node-1") {
			t.Fatal("a device given to an organization still reads as held by login alone")
		}
	})

	t.Run("no answer: the claim stays, because it may have been made", func(t *testing.T) {
		server, _ := answer(502, "")
		store := started(t)
		if _, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow); err == nil {
			t.Fatal("spend succeeded on a 502")
		}
		if store.OnlyLogin("node-1") {
			t.Fatal("an attach that may have happened was forgotten")
		}
	})

	t.Run("refused: the claim is taken back", func(t *testing.T) {
		server, _ := answer(403, `{"error":"refused"}`)
		store := started(t)
		if _, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow); err == nil {
			t.Fatal("spend succeeded on a refusal")
		}
		if !store.OnlyLogin("node-1") {
			t.Fatal("a refused attach left a claim nobody holds")
		}
	})

	t.Run("already claimed: the tenant does hold it, so the claim stays", func(t *testing.T) {
		server, _ := answer(409, `{"error":"already_claimed"}`)
		store := started(t)
		_, _ = Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow)
		if store.OnlyLogin("node-1") {
			t.Fatal("a tenant that already holds the device was forgotten")
		}
	})

	// The first attempt attached and its answer was lost, or it was simply
	// made before. Asking again is refused, for whatever reason: the tenant
	// took the device back and gave it again by another enrolment, say. The
	// refusal is about this attempt, and the claim on record is not its to
	// take back.
	t.Run("refused on a retry: a claim that was on record already stays", func(t *testing.T) {
		store := started(t)
		first, _ := answer(200, ok)
		if _, err := Spend(t.Context(), first.Client(), first.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow); err != nil {
			t.Fatal(err)
		}
		again, _ := answer(403, `{"error":"refused"}`)
		if _, err := Spend(t.Context(), again.Client(), again.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow); err == nil {
			t.Fatal("spend succeeded on a refusal")
		}
		if store.OnlyLogin("node-1") {
			t.Fatal("a refused retry erased a claim an earlier attempt made")
		}
	})

	t.Run("refused on a retry after no answer: the unconfirmed claim stays too", func(t *testing.T) {
		store := started(t)
		lost, _ := answer(502, "")
		_, _ = Spend(t.Context(), lost.Client(), lost.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow)
		again, _ := answer(403, `{"error":"refused"}`)
		_, _ = Spend(t.Context(), again.Client(), again.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow)
		claims, err := store.LoadClaims("node-1")
		if err != nil || len(claims) != 2 || !claims[1].Uncertain {
			t.Fatalf("claims = %+v, %v, want the unconfirmed claim still there", claims, err)
		}
	})

	// The claim is on disk before the enrolment leaves this machine.
	t.Run("the claim is written down before the enrolment is presented", func(t *testing.T) {
		store := started(t)
		var seen []state.Claim
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			seen, _ = store.LoadClaims("node-1")
			_, _ = io.WriteString(w, ok)
		}))
		t.Cleanup(server.Close)
		if _, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow); err != nil {
			t.Fatal(err)
		}
		if len(seen) != 2 || seen[1].EnrollmentID != attachEnrollmentID || !seen[1].Uncertain {
			t.Fatalf("on record when the control plane was asked = %+v, want the claim, unconfirmed", seen)
		}
	})

	// Agreement to add one node is not agreement to add the node the
	// directory holds by the time the enrolment is used.
	for name, approved := range map[string]string{"another node was agreed to": "node-0", "no node was agreed to": ""} {
		t.Run(name+": not presented, and not recorded", func(t *testing.T) {
			server, calls := answer(200, ok)
			store := started(t)
			_, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), approved, attachEnrollment(), state.ViaEnrollment, attachNow)
			if !errors.Is(err, ErrOtherIdentity) || *calls != 0 {
				t.Fatalf("spend = %v after %d call(s), want %v and none", err, *calls, ErrOtherIdentity)
			}
			if !store.OnlyLogin("node-1") {
				t.Fatal("an enrolment that was never presented was recorded as a claim")
			}
		})
	}

	t.Run("an identity with no record gets one that says its making is not known", func(t *testing.T) {
		server, _ := answer(200, ok)
		store := &state.Store{Dir: t.TempDir()}
		if _, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaLogin, attachNow); err != nil {
			t.Fatal(err)
		}
		if store.OnlyLogin("node-1") {
			t.Fatal("a login added to an identity of unknown origin reads as its only holder")
		}
		claims, err := store.LoadClaims("node-1")
		if err != nil || len(claims) != 2 || claims[0].Via != state.ViaUnknown || claims[1].Uncertain {
			t.Fatalf("claims = %+v, %v, want an unknown origin and the login, confirmed", claims, err)
		}
	})

	for name, tc := range map[string]struct {
		change func(*state.Enrollment)
		want   error
	}{
		"expired":              {func(e *state.Enrollment) { e.ExpiresAt = attachNow.Add(-time.Second).Format(time.RFC3339) }, ErrAttachExpired},
		"unreadable expiry":    {func(e *state.Enrollment) { e.ExpiresAt = "soon" }, ErrAttachExpired},
		"another installation": {func(e *state.Enrollment) { e.HeadURL = "https://head.elsewhere.example" }, ErrOtherInstallation},
		"no gateway named":     {func(e *state.Enrollment) { e.GatewayCA, e.GatewayPort = "", 0 }, ErrUncheckedInstallation},
	} {
		t.Run(name+": not presented, and not recorded", func(t *testing.T) {
			server, calls := answer(200, ok)
			store := started(t)
			e := attachEnrollment()
			tc.change(&e)
			_, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", e, state.ViaEnrollment, attachNow)
			if !errors.Is(err, tc.want) || *calls != 0 {
				t.Fatalf("spend = %v after %d call(s), want %v and none", err, *calls, tc.want)
			}
			if !store.OnlyLogin("node-1") {
				t.Fatal("an enrolment that was never presented was recorded as a claim")
			}
		})
	}

	t.Run("a record that cannot be written: the enrolment is not presented", func(t *testing.T) {
		server, calls := answer(200, ok)
		store := &state.Store{Dir: t.TempDir()}
		if err := os.Mkdir(filepath.Join(store.Dir, "claims.json"), 0o700); err != nil {
			t.Fatal(err)
		}
		_, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaLogin, attachNow)
		if !errors.Is(err, ErrClaimNotRecorded) || *calls != 0 {
			t.Fatalf("spend = %v after %d call(s), want %v and none", err, *calls, ErrClaimNotRecorded)
		}
	})

	t.Run("how the claim is made must be said", func(t *testing.T) {
		server, calls := answer(200, ok)
		if _, err := Spend(context.Background(), server.Client(), server.URL, started(t), attachIdentity(), "node-1", attachEnrollment(), "", attachNow); err == nil || *calls != 0 {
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
