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
	"fmt"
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

// A control plane that is busy answers 503 `retry` and has written nothing.
// The attach is sent again after the time the answer names, and the answer
// that follows is the attach's.
func TestAttachAsksAgainWhenTheControlPlaneIsBusy(t *testing.T) {
	const good = `{"node_id":"node-1","network_id":"00000000-0000-4000-8000-0000000000b2"}`
	busy := func(w http.ResponseWriter, retryAfter string) {
		if retryAfter != "" {
			w.Header().Set("Retry-After", retryAfter)
		}
		w.WriteHeader(http.StatusServiceUnavailable)
		_, _ = io.WriteString(w, `{"error":"retry"}`)
	}

	t.Run("busy twice and then done", func(t *testing.T) {
		var calls int
		var bodies []string
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls++
			raw, _ := io.ReadAll(r.Body)
			bodies = append(bodies, string(raw)+" "+r.Header.Get("Authorization"))
			if calls <= 2 {
				busy(w, "0")
				return
			}
			_, _ = io.WriteString(w, good)
		}))
		defer server.Close()

		attached, err := Attach(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
		if err != nil || attached.NodeID != "node-1" || calls != 3 {
			t.Fatalf("attach = %+v, %v after %d calls; want it attached on the third", attached, err, calls)
		}
		if bodies[0] != bodies[1] || bodies[1] != bodies[2] || !strings.Contains(bodies[2], attachNonce) {
			t.Fatal("the attach sent again was not the same attach")
		}
	})

	t.Run("busy every time", func(t *testing.T) {
		var calls int
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			calls++
			busy(w, "0")
		}))
		defer server.Close()

		_, err := Attach(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
		var refused *AttachError
		if !errors.As(err, &refused) || !refused.Busy() || calls != attachTries {
			t.Fatalf("attach = %v after %d calls; want the busy answer after %d", err, calls, attachTries)
		}
		// Nothing was written: the enrolment is unspent, and that is settled.
		if !refused.Definite() || !Unspent(err) {
			t.Fatalf("a busy answer is definite %t, unspent %t; want both", refused.Definite(), Unspent(err))
		}
		if code, _ := exitcodes.Of(err); code != exitcodes.Temporary {
			t.Fatalf("exit = %d, want the one to try again on (%d)", code, exitcodes.Temporary)
		}
		for _, want := range []string{"busy each time this machine asked", "the enrolment was not used", "run the same command again"} {
			if !strings.Contains(err.Error(), want) {
				t.Fatalf("said %q, want it to say %q", err, want)
			}
		}
		// How many times it asked is not the answer's to say: the same words
		// are a daemon's, written to a file, and a command's that was stopped
		// after one.
		if strings.Contains(err.Error(), strconv.Itoa(attachTries)) {
			t.Fatalf("said %q, which counts the asks", err)
		}
	})

	t.Run("it waits what the answer says", func(t *testing.T) {
		var at []time.Time
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			at = append(at, time.Now())
			if len(at) == 1 {
				busy(w, "1")
				return
			}
			_, _ = io.WriteString(w, good)
		}))
		defer server.Close()

		if _, err := Attach(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment()); err != nil {
			t.Fatal(err)
		}
		if len(at) != 2 || at[1].Sub(at[0]) < time.Second || at[1].Sub(at[0]) > 4*time.Second {
			t.Fatalf("asked again after %v, want about the second the answer named", at[1].Sub(at[0]))
		}
	})

	t.Run("a stopped command does not wait", func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		var calls int
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			calls++
			// Once the answer is read and the attach is waiting to ask again.
			time.AfterFunc(300*time.Millisecond, cancel)
			busy(w, "5")
		}))
		defer server.Close()

		began := time.Now()
		_, err := Attach(ctx, server.Client(), server.URL, attachIdentity(), attachEnrollment())
		var refused *AttachError
		if !errors.As(err, &refused) || !refused.Busy() || calls != 1 || time.Since(began) > 3*time.Second {
			t.Fatalf("attach = %v after %d calls and %v; want the busy answer at once", err, calls, time.Since(began))
		}
	})

	// The word is the control plane's, with its status. Neither alone is it.
	for name, answer := range map[string]struct {
		status int
		body   string
	}{
		"a 503 with no word":        {503, `<html>busy</html>`},
		"a 503 with another word":   {503, `{"error":"refused"}`},
		"the word on a 500":         {500, `{"error":"retry"}`},
		"the word on a 429":         {429, `{"error":"retry"}`},
		"the word on a bad gateway": {502, `{"error":"retry"}`},
	} {
		t.Run(name, func(t *testing.T) {
			var calls int
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				calls++
				w.Header().Set("Retry-After", "0")
				w.WriteHeader(answer.status)
				_, _ = io.WriteString(w, answer.body)
			}))
			defer server.Close()

			_, err := Attach(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
			var refused *AttachError
			if !errors.As(err, &refused) || refused.Busy() || refused.Definite() || calls != 1 {
				t.Fatalf("attach = %v after %d calls; want one call and an answer that settles nothing", err, calls)
			}
		})
	}
}

// How long a busy answer is left alone: what its Retry-After says in seconds,
// a second where it does not say, and never long.
func TestRetryAfter(t *testing.T) {
	for header, want := range map[string]time.Duration{
		"":                              attachPause,
		"0":                             0,
		"1":                             time.Second,
		" 3 ":                           3 * time.Second,
		"5":                             attachPauseMost,
		"3600":                          attachPauseMost,
		"-1":                            attachPause,
		"soon":                          attachPause,
		"Wed, 21 Oct 2026 07:28:00 GMT": attachPause,
	} {
		response := &http.Response{Header: http.Header{}}
		if header != "" {
			response.Header.Set("Retry-After", header)
		}
		if got := retryAfter(response); got != want {
			t.Errorf("Retry-After %q waits %v, want %v", header, got, want)
		}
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
		// Answered before the attach is reached: nothing was spent, and that is
		// settled, though it is no refusal of the enrolment.
		"bad credential":     {401, `{"error":"bad_credential"}`, "bad_credential", 0, false, true},
		"revoked":            {401, `{"error":"node_revoked"}`, "node_revoked", 0, false, true},
		"an unverified peer": {401, `{"error":"peer_unverified"}`, "peer_unverified", 0, false, true},
		"a 401 with no word": {401, `<html>` + attachNonce + `</html>`, "", 0, false, true},
		"gateway down":       {502, `<html>` + attachNonce + `</html>`, "", 0, false, false},
		// A response that echoes what was sent is not repeated to anyone.
		"an echo of the request": {403, `{"error":"` + attachNonce + `"}`, "", exitcodes.EnrollRefused, true, true},
		// A control plane with no attach at all: nothing took the enrolment.
		"no such place":          {404, `{"error":"` + attachNonce + `"}`, "", exitcodes.Usage, true, true},
		"no such way of asking":  {405, ``, "", exitcodes.Usage, true, true},
		"not implemented":        {501, `{"error":"refused"}`, "", exitcodes.Usage, true, true},
		"a server that is wrong": {500, ``, "", 0, false, false},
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
			unsupported := tc.status == 404 || tc.status == 405 || tc.status == 501
			if refused.Unsupported() != unsupported || strings.Contains(err.Error(), "this 6net cannot add a machine") != unsupported {
				t.Fatalf("unsupported = %t, said %q", refused.Unsupported(), err)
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
		"another head":           func(e *state.Enrollment) { e.HeadURL = "https://head.elsewhere.example" },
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
	// The head is the same one however the enrolment writes it, and an install may
	// have written the node's anew.
	for _, head := range []string{"https://head.example", "HTTPS://Head.example:443/", "http://10.0.0.1:80", "HTTP://10.0.0.1", "https://Head.example:443/net/"} {
		t.Run("a head written as "+head, func(t *testing.T) {
			node, e := attachIdentity(), attachEnrollment()
			node.HeadURL, e.HeadURL = head, head
			if err := SameInstallation(node, e); err != nil {
				t.Fatalf("as it was: %v", err)
			}
			kept, err := keptHead(head)
			if err != nil {
				t.Fatal(err)
			}
			node.HeadURL = kept
			if err := SameInstallation(node, e); err != nil {
				t.Fatalf("with the node's written %s: %v", kept, err)
			}
			e.HeadURL = strings.Replace(head, "//", "//other.", 1)
			if err := SameInstallation(node, e); !errors.Is(err, ErrOtherInstallation) {
				t.Fatalf("with %s = %v, want %v", e.HeadURL, err, ErrOtherInstallation)
			}
		})
	}
	// The origin a person gave with the enrolment is not the enrolment's, and
	// says nothing about which 6net it is for: two tenants of one 6net have
	// two, and a device that logged in holds the accounts service's.
	for name, change := range map[string]func(*state.Node, *state.Enrollment){
		"given with another tenant's origin": func(_ *state.Node, e *state.Enrollment) { e.Origin = "https://control.elsewhere.example" },
		"given with the node's own origin":   func(n *state.Node, e *state.Enrollment) { e.Origin = n.Origin },
		"given with none":                    func(_ *state.Node, e *state.Enrollment) { e.Origin = "" },
		"a node that holds none yet":         func(n *state.Node, e *state.Enrollment) { n.Origin, e.Origin = "", "https://control.example" },
	} {
		t.Run(name, func(t *testing.T) {
			node, e := attachIdentity(), attachEnrollment()
			change(&node, &e)
			if err := SameInstallation(node, e); err != nil {
				t.Fatalf("= %v: the head and the gateway's certificates are this 6net's", err)
			}
			// And the head still decides, whatever origin comes with it.
			e.HeadURL = "https://head.elsewhere.example"
			if err := SameInstallation(node, e); !errors.Is(err, ErrOtherInstallation) {
				t.Fatalf("with another head = %v, want %v", err, ErrOtherInstallation)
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
	// The certificates are compared as sets, and the enrolment's must all be
	// ones the node holds. The node may hold more: it holds the old root and
	// the new one while 6net replaces its gateway's.
	for name, tc := range map[string]struct {
		ours, theirs string
		want         error
	}{
		"the same certificates in another order": {testCA(1) + testCA(2), testCA(2) + "\n\n" + testCA(1), nil},
		"some of the node's (a subset)":          {testCA(1) + testCA(2), testCA(2), nil},
		"the node's and one more (a superset)":   {testCA(1), testCA(1) + testCA(2), ErrOtherCertificates},
		"none of the node's (disjoint)":          {testCA(1), testCA(2), ErrOtherCertificates},
		"some of the node's and one that is not": {testCA(1) + testCA(2), testCA(2) + testCA(3), ErrOtherCertificates},
		"none at all (empty)":                    {testCA(1), "", ErrUncheckedInstallation},
		"nothing but space (empty)":              {testCA(1), " \n", ErrUncheckedInstallation},
	} {
		t.Run(name, func(t *testing.T) {
			identity, e := attachIdentity(), attachEnrollment()
			identity.CAPEM, e.GatewayCA = tc.ours, tc.theirs
			if err := SameInstallation(identity, e); !errors.Is(err, tc.want) {
				t.Fatalf("= %v, want %v", err, tc.want)
			}
		})
	}
	// The port is the gateway's in the enrolment's own network. It must be
	// named, and it is not compared.
	t.Run("another gateway port", func(t *testing.T) {
		e := attachEnrollment()
		e.GatewayPort = 8443
		if err := SameInstallation(attachIdentity(), e); err != nil {
			t.Fatalf("= %v, want a match", err)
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

	// Both are answered before the attach is reached, so nothing was spent and
	// the claim written down for it was never made.
	for name, tc := range map[string]struct {
		status int
		body   string
		code   int
	}{
		"a credential 6net does not accept (401)": {401, `{"error":"bad_credential"}`, 0},
		"a peer 6net cannot tell (401)":           {401, `{"error":"peer_unverified"}`, 0},
		"a 401 that says nothing":                 {401, ``, 0},
		"a connector that is too old (426)":       {426, `{"floor":99}`, exitcodes.CapverTooOld},
	} {
		t.Run(name+": the claim is taken back, and it is said that nothing was used", func(t *testing.T) {
			server, _ := answer(tc.status, tc.body)
			store := started(t)
			_, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow)
			if err == nil || !Unspent(err) {
				t.Fatalf("spend = %v, want an answer that settles that nothing was spent", err)
			}
			if code, _ := exitcodes.Of(err); code != tc.code {
				t.Fatalf("exit = %d, want %d: %v", code, tc.code, err)
			}
			if !strings.Contains(err.Error(), "nothing was added and the enrolment was not used") {
				t.Fatalf("it is not said that the enrolment was not used: %v", err)
			}
			if !store.OnlyLogin("node-1") {
				t.Fatal("an attach that never reached 6net left a claim nobody holds")
			}
		})
	}

	// A control plane with no attach took nothing, so nothing is claimed.
	for _, status := range []int{404, 405, 501} {
		t.Run(fmt.Sprintf("no attach here (%d): the claim is taken back", status), func(t *testing.T) {
			server, _ := answer(status, "")
			store := started(t)
			_, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow)
			var refused *AttachError
			if !errors.As(err, &refused) || !refused.Unsupported() {
				t.Fatalf("spend = %v, want it said that this 6net cannot", err)
			}
			if !store.OnlyLogin("node-1") {
				t.Fatal("an attach nothing could take left a claim nobody holds")
			}
		})
	}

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
		"other certificates":   {func(e *state.Enrollment) { e.GatewayCA = testCA(2) }, ErrOtherCertificates},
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

// A first join is not undone by a record that cannot be written: the
// enrolment is spent by then. The identity is one with no record, which is
// read as "another tenant may hold it", and nothing is added to it without
// one.
func TestExchangeSucceedsWhenTheClaimsRecordCannotBeWritten(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, `{"node_id":"node-1","node_credential":"cred","runtime_token":""}`)
	}))
	defer server.Close()
	store := &state.Store{Dir: t.TempDir()}
	// Something in the record's place that can be neither replaced nor removed.
	if err := os.MkdirAll(filepath.Join(store.Dir, "claims.json", "in-the-way"), 0o700); err != nil {
		t.Fatal(err)
	}
	var said []string
	ctx := WithLog(t.Context(), func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) })
	env := Env{HeadURL: "https://head.example", EnrollmentID: "enrollment-1", Nonce: "n", Hostname: "box", StateDir: store.Dir, Via: state.ViaLogin}

	node, err := Exchange(ctx, server.Client(), server.URL, env, store)
	if err != nil || node.NodeID != "node-1" {
		t.Fatalf("exchange = %+v, %v, want the join to stand", node, err)
	}
	if stored, err := store.LoadNode(); err != nil || stored.NodeID != "node-1" {
		t.Fatalf("stored = %+v, %v", stored, err)
	}
	if len(said) == 0 || !strings.Contains(said[0], "could not write down") {
		t.Fatalf("said %q, want it said that the record was not written", said)
	}
	if store.OnlyLogin("node-1") {
		t.Fatal("an identity with no record reads as held by login alone")
	}
	// An attach still wants the record first.
	attach := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		t.Error("an enrolment was presented with no record of the claim")
	}))
	defer attach.Close()
	if _, err := Spend(t.Context(), attach.Client(), attach.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow); !errors.Is(err, ErrClaimNotRecorded) {
		t.Fatalf("spend = %v, want %v", err, ErrClaimNotRecorded)
	}
}

// What is in the record's place and can be taken away is taken away, so that
// nothing an earlier identity left is read as this one's.
func TestExchangeRemovesWhatItCannotReplace(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, `{"node_id":"node-1","node_credential":"cred","runtime_token":""}`)
	}))
	defer server.Close()
	store := &state.Store{Dir: t.TempDir()}
	// In the record's place, not replaceable by a file, and removable.
	inTheWay := filepath.Join(store.Dir, "claims.json")
	if err := os.Mkdir(inTheWay, 0o700); err != nil {
		t.Fatal(err)
	}
	env := Env{HeadURL: "https://head.example", EnrollmentID: "enrollment-1", Nonce: "n", Hostname: "box", StateDir: store.Dir}
	if _, err := Exchange(t.Context(), server.Client(), server.URL, env, store); err != nil {
		t.Fatalf("exchange = %v, want the join to stand", err)
	}
	if _, err := os.Lstat(inTheWay); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("what was in the record's place is still there: %v", err)
	}
	if _, err := store.LoadClaims("node-1"); !errors.Is(err, state.ErrNoClaims) {
		t.Fatalf("claims = %v, want %v", err, state.ErrNoClaims)
	}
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
