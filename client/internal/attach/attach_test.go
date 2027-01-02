package attach

import (
	"bytes"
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
	"reflect"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"golang.org/x/sys/unix"
)

const (
	nonce      = "the-tenants-word-kept-off-disk"
	credential = "the-devices-own-credential"
	preauth    = "the-unused-preauth-key"
	nodeID     = "00000000-0000-4000-8000-0000000000a1"
)

// testCA is the gateway's trust root, and otherCA another 6net's: both are
// certificates, since that is what an enrolment's is compared with.
var testCA, otherCA = newCA(1), newCA(2)

func newCA(n int64) string {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		panic(err)
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(n), Subject: pkix.Name{CommonName: "gateway root"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		panic(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
}

func identity() state.Node {
	return state.Node{
		NodeID: "00000000-0000-4000-8000-0000000000a1", NodeCredential: credential, LastRevision: state.NoRevision,
		HeadURL: "https://head.example", Hostname: "box",
		GatewayAddr: "fd06:6e7:0:1::1", GatewayPort: 443, CAPEM: testCA,
	}
}

func enrollment() state.Enrollment {
	return state.Enrollment{
		EnrollmentID: "00000000-0000-4000-8000-0000000000e2", PreauthKey: preauth, Nonce: nonce,
		HeadURL: "https://head.example", ExpiresAt: time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339),
		GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, GatewayCA: testCA,
	}
}

// control is the overlay listener's attach endpoint, counting what it is asked.
type control struct {
	*httptest.Server
	calls  atomic.Int32
	status int
	body   string
	bearer atomic.Value
	sent   atomic.Value
	// What it answers when asked what the enrolment is for, and how often it
	// was asked.
	asked          atomic.Int32
	describeStatus int
	describeBody   string
}

func newControl(t *testing.T) *control {
	c := &control{
		status: 200, body: `{"node_id":"00000000-0000-4000-8000-0000000000a1","network_id":"00000000-0000-4000-8000-0000000000b2"}`,
		describeStatus: 200, describeBody: `{"network_id":"00000000-0000-4000-8000-0000000000b2","network_name":"Acme Robotics","network_slug":"acme",` +
			`"person":true,"networks":[{"id":"00000000-0000-4000-8000-0000000000b2","name":"Acme Robotics","slug":"acme"},` +
			`{"id":"00000000-0000-4000-8000-0000000000b3","name":"Beta Works","slug":"beta"}]}`,
	}
	c.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == enroll.DescribePath {
			c.asked.Add(1)
			w.WriteHeader(c.describeStatus)
			_, _ = io.WriteString(w, c.describeBody)
			return
		}
		if r.URL.Path != enroll.AttachPath {
			t.Errorf("unexpected %s", r.URL.Path)
		}
		c.calls.Add(1)
		c.bearer.Store(r.Header.Get("Authorization"))
		raw, _ := io.ReadAll(r.Body)
		c.sent.Store(string(raw))
		w.WriteHeader(c.status)
		_, _ = io.WriteString(w, c.body)
	}))
	t.Cleanup(c.Close)
	return c
}

func joined(t *testing.T) *state.Store {
	t.Helper()
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(identity()); err != nil {
		t.Fatal(err)
	}
	if err := store.StartClaims("00000000-0000-4000-8000-0000000000a1", state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enrollment-1"}); err != nil {
		t.Fatal(err)
	}
	return store
}

// hold takes the state directory the way a running daemon does: the
// directory's lock, and the lock that says it takes handoffs.
func hold(t *testing.T, dir string) {
	t.Helper()
	occupy(t, dir)
	release, err := (&state.Store{Dir: dir}).LockWatch()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(release)
}

// occupy takes the state directory the way a program does that runs the
// device and takes no handoffs: an application that embeds the client, a
// relay, a daemon from before there was a lock to say so. What it returns
// lets the directory go.
func occupy(t *testing.T, dir string) (release func()) {
	t.Helper()
	d, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	if err := unix.Flock(int(d.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { d.Close() })
	return func() { d.Close() }
}

func sessionAt(c *control, opened *atomic.Int32) func(context.Context, enroll.Env, state.Node) (Session, error) {
	return func(context.Context, enroll.Env, state.Node) (Session, error) {
		opened.Add(1)
		return Session{Base: c.URL, Client: c.Client(), Close: func() { opened.Add(-1) }}, nil
	}
}

// noSecretOnDisk reads every file under dir, bar the node's own identity, and
// wants neither the nonce nor the pre-auth key in any of them.
func noSecretOnDisk(t *testing.T, dir string) {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		raw, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if err != nil {
			continue
		}
		if bytes.Contains(raw, []byte(nonce)) || bytes.Contains(raw, []byte(preauth)) {
			t.Fatalf("%s holds the enrolment's secret", entry.Name())
		}
	}
}

func TestNoDaemon_TheCommandBringsTheNodeUpAndPresentsTheEnrolment(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	var opened atomic.Int32

	result, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaLogin}, Deps{Session: sessionAt(c, &opened)})
	if err != nil {
		t.Fatal(err)
	}
	if result != (Result{NodeID: "00000000-0000-4000-8000-0000000000a1", NetworkID: "00000000-0000-4000-8000-0000000000b2"}) {
		t.Fatalf("result = %+v", result)
	}
	if c.calls.Load() != 1 || c.bearer.Load() != "Bearer "+credential {
		t.Fatalf("control was asked %d time(s), with the node's credential: %t", c.calls.Load(), c.bearer.Load() == "Bearer "+credential)
	}
	if opened.Load() != 0 {
		t.Fatal("the session brought up for the attach was left open")
	}
	// The device is what it was: same identity, and nothing staged to join on.
	after, err := store.LoadNode()
	if err != nil || after != identity() {
		t.Fatalf("the identity changed: %v, %v", after, err)
	}
	if _, err := store.LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("an enrolment was staged: %v", err)
	}
	claims, err := store.LoadClaims("00000000-0000-4000-8000-0000000000a1")
	if err != nil || len(claims) != 2 || claims[1].Via != state.ViaLogin || claims[1].NetworkID != "00000000-0000-4000-8000-0000000000b2" {
		t.Fatalf("claims = %+v, %v", claims, err)
	}
	noSecretOnDisk(t, store.Dir)
}

func TestNoDaemon_RefusalsThatNeverReachTheNetwork(t *testing.T) {
	for name, tc := range map[string]struct {
		prepare func(t *testing.T, store *state.Store, opts *Options)
		code    int
	}{
		"a machine that is not on 6net": {
			prepare: func(t *testing.T, store *state.Store, _ *Options) {
				if err := store.ClearNode(); err != nil {
					t.Fatal(err)
				}
			},
			code: exitcodes.Usage,
		},
		"an enrolment for another installation": {
			prepare: func(_ *testing.T, _ *state.Store, opts *Options) {
				opts.Enrollment.HeadURL = "https://head.elsewhere.example"
			},
			code: exitcodes.Usage,
		},
		"an expired enrolment": {
			prepare: func(_ *testing.T, _ *state.Store, opts *Options) {
				opts.Enrollment.ExpiresAt = time.Now().Add(-time.Minute).UTC().Format(time.RFC3339)
			},
			code: exitcodes.MaterialExpired,
		},
		"an enrolment with no nonce": {
			prepare: func(_ *testing.T, _ *state.Store, opts *Options) { opts.Enrollment.Nonce = "" },
			code:    exitcodes.Usage,
		},
		"no word on how the claim is made": {
			prepare: func(_ *testing.T, _ *state.Store, opts *Options) { opts.Via = "" },
			code:    exitcodes.Usage,
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := newControl(t)
			store := joined(t)
			var opened atomic.Int32
			opts := Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment}
			tc.prepare(t, store, &opts)

			_, err := Run(t.Context(), opts, Deps{Session: sessionAt(c, &opened)})
			if code, _ := exitcodes.Of(err); err == nil || code != tc.code {
				t.Fatalf("run = %v (exit %d), want exit %d", err, code, tc.code)
			}
			if c.calls.Load() != 0 {
				t.Fatal("the enrolment was presented")
			}
			noSecretOnDisk(t, store.Dir)
		})
	}
}

func TestNoDaemon_ARefusalFromControlIsTheAnswer(t *testing.T) {
	c := newControl(t)
	c.status, c.body = 403, `{"error":"refused"}`
	store := joined(t)
	var opened atomic.Int32

	_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment}, Deps{Session: sessionAt(c, &opened)})
	var refused *enroll.AttachError
	if !errors.As(err, &refused) || refused.Reason != "refused" {
		t.Fatalf("run = %v", err)
	}
	if code, _ := exitcodes.Of(err); code != exitcodes.EnrollRefused {
		t.Fatalf("exit = %d", code)
	}
	claims, _ := store.LoadClaims("00000000-0000-4000-8000-0000000000a1")
	if len(claims) != 1 {
		t.Fatalf("a refused enrolment was left on record: %+v", claims)
	}
}

// daemon runs the daemon's half against a state directory this test holds.
func daemon(t *testing.T, store *state.Store, c *control) (tick chan<- time.Time, logs *narration) {
	t.Helper()
	ticks := make(chan time.Time)
	out := &narration{}
	watcher := Watcher{Store: store, HTTP: c.Client(), BaseURL: c.URL, Ticks: ticks, Log: out.logf}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { defer close(done); watcher.Run(ctx) }()
	t.Cleanup(func() { cancel(); <-done })
	// It has started once it looks.
	select {
	case ticks <- time.Now():
	case <-time.After(10 * time.Second):
		t.Fatal("the daemon never looked")
	}
	return ticks, out
}

// narration is what a daemon logged, read while it is still running.
type narration struct {
	mu   sync.Mutex
	text strings.Builder
}

func (n *narration) logf(format string, args ...any) {
	n.mu.Lock()
	defer n.mu.Unlock()
	fmt.Fprintf(&n.text, format+"\n", args...)
}

func (n *narration) String() string {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.text.String()
}

func TestDaemon_TheEnrolmentIsHandedOverSpentOnceAndAnswered(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	hold(t, store.Dir)
	ticks, logs := daemon(t, store, c)

	// The daemon looks while the command waits.
	go func() {
		for {
			select {
			case ticks <- time.Now():
				time.Sleep(5 * time.Millisecond)
			case <-t.Context().Done():
				return
			}
		}
	}()

	result, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 20 * time.Second},
		Deps{Poll: 5 * time.Millisecond, Session: func(context.Context, enroll.Env, state.Node) (Session, error) {
			t.Error("a second session was brought up beside the daemon's")
			return Session{}, errors.New("no")
		}})
	if err != nil {
		t.Fatal(err)
	}
	if result != (Result{NodeID: "00000000-0000-4000-8000-0000000000a1", NetworkID: "00000000-0000-4000-8000-0000000000b2", Daemon: true}) {
		t.Fatalf("result = %+v", result)
	}
	if c.calls.Load() != 1 {
		t.Fatalf("the enrolment was presented %d time(s)", c.calls.Load())
	}
	if c.bearer.Load() != "Bearer "+credential || !strings.Contains(c.sent.Load().(string), nonce) {
		t.Fatal("the daemon did not present the nonce with the node's credential")
	}
	// Nothing of the handoff is left, and the answer was collected.
	for _, name := range []string{"attach.json", ".attach.taken", ".attach.offer", "attach-outcome.json"} {
		if _, err := os.Lstat(filepath.Join(store.Dir, name)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("%s was left behind: %v", name, err)
		}
	}
	noSecretOnDisk(t, store.Dir)
	if strings.Contains(logs.String(), nonce) || strings.Contains(logs.String(), preauth) || strings.Contains(logs.String(), credential) {
		t.Fatalf("the daemon logged a secret: %s", logs.String())
	}
	if claims := mustClaims(t, store); len(claims) != 2 || claims[1].EnrollmentID != "00000000-0000-4000-8000-0000000000e2" {
		t.Fatalf("claims = %+v, want the new claim on record", claims)
	}
}

func mustClaims(t *testing.T, store *state.Store) []state.Claim {
	t.Helper()
	claims, err := store.LoadClaims("00000000-0000-4000-8000-0000000000a1")
	if err != nil {
		t.Fatal(err)
	}
	return claims
}

// What the daemon writes down never holds the nonce, whatever it was handed.
func TestDaemon_TheOutcomeNeverHoldsTheNonce(t *testing.T) {
	for name, tc := range map[string]struct {
		request func() state.AttachRequest
		status  int
		body    string
		result  string
		reason  string
		calls   int32
	}{
		"attached": {
			request: func() state.AttachRequest { return request() },
			status:  200, body: `{"node_id":"00000000-0000-4000-8000-0000000000a1","network_id":"00000000-0000-4000-8000-0000000000b2"}`,
			result: state.AttachAttached, calls: 1,
		},
		"refused": {
			request: func() state.AttachRequest { return request() },
			status:  403, body: `{"error":"compromised"}`,
			result: state.AttachRefused, reason: "compromised", calls: 1,
		},
		"control echoes the nonce back as its reason": {
			request: func() state.AttachRequest { return request() },
			status:  403, body: `{"error":"` + nonce + `"}`,
			result: state.AttachRefused, reason: "no reason given", calls: 1,
		},
		"control answers with the nonce as the network": {
			request: func() state.AttachRequest { return request() },
			status:  200, body: `{"node_id":"00000000-0000-4000-8000-0000000000a1","network_id":"` + nonce + `"}`,
			result: state.AttachFailed, reason: reasonUnanswered, calls: 1,
		},
		"no answer": {
			request: func() state.AttachRequest { return request() },
			status:  502, body: nonce,
			result: state.AttachFailed, reason: reasonUnanswered, calls: 1,
		},
		// Busy every time it was asked: nothing was written, which settles it,
		// and the daemon asked as often as an attach asks.
		"control is busy": {
			request: func() state.AttachRequest { return request() },
			status:  503, body: `{"error":"retry"}`,
			result: state.AttachRefused, reason: "retry", calls: 4,
		},
		"a 503 that is not control's word": {
			request: func() state.AttachRequest { return request() },
			status:  503, body: `<html>retry</html>`,
			result: state.AttachFailed, reason: reasonUnanswered, calls: 1,
		},
		"the nonce where the request's id goes": {
			request: func() state.AttachRequest { r := request(); r.ID = nonce; return r },
			result:  state.AttachDiscarded, reason: reasonInvalid,
		},
		"the nonce where the enrolment's id goes": {
			request: func() state.AttachRequest { r := request(); r.Enrollment.EnrollmentID = nonce; return r },
			result:  state.AttachDiscarded, reason: reasonInvalid,
		},
		"expired while it waited": {
			request: func() state.AttachRequest {
				r := request()
				r.Enrollment.ExpiresAt = time.Now().Add(-time.Second).UTC().Format(time.RFC3339)
				return r
			},
			result: state.AttachDiscarded, reason: reasonExpired,
		},
		"another installation's head": {
			request: func() state.AttachRequest {
				r := request()
				r.Enrollment.HeadURL = "https://head.elsewhere.example"
				return r
			},
			result: state.AttachDiscarded, reason: reasonOtherInstallation,
		},
		"gateway certificates the node does not hold": {
			request: func() state.AttachRequest { r := request(); r.Enrollment.GatewayCA = otherCA; return r },
			result:  state.AttachDiscarded, reason: reasonOtherCertificates,
		},
		"the node's gateway certificates and one more": {
			request: func() state.AttachRequest { r := request(); r.Enrollment.GatewayCA = testCA + otherCA; return r },
			result:  state.AttachDiscarded, reason: reasonOtherCertificates,
		},
		"another gateway port, which is not compared": {
			request: func() state.AttachRequest { r := request(); r.Enrollment.GatewayPort = 8443; return r },
			status:  200, body: `{"node_id":"00000000-0000-4000-8000-0000000000a1","network_id":"00000000-0000-4000-8000-0000000000b2"}`,
			result: state.AttachAttached, calls: 1,
		},
		// A handoff is acted on while its command waits, and not after.
		"taken after its command stopped waiting": {
			request: func() state.AttachRequest {
				r := request()
				r.NotAfter = time.Now().Add(-time.Second).UTC().Format(time.RFC3339)
				return r
			},
			result: state.AttachDiscarded, reason: reasonLate,
		},
		"no word on how long its command waits": {
			request: func() state.AttachRequest { r := request(); r.NotAfter = ""; return r },
			result:  state.AttachDiscarded, reason: reasonLate,
		},
		"a wait that cannot be read": {
			request: func() state.AttachRequest { r := request(); r.NotAfter = "later"; return r },
			result:  state.AttachDiscarded, reason: reasonLate,
		},
		// And for no longer than any command waits, whatever the handoff says.
		"a wait longer than any command's": {
			request: func() state.AttachRequest {
				r := request()
				r.NotAfter = time.Now().Add(MaxWait + handoffMargin + time.Minute).UTC().Format(time.RFC3339)
				return r
			},
			result: state.AttachDiscarded, reason: reasonInvalid,
		},
		"the longest wait a command has": {
			request: func() state.AttachRequest {
				r := request()
				r.NotAfter = time.Now().Add(MaxWait).UTC().Format(time.RFC3339)
				return r
			},
			status: 200, body: `{"node_id":"00000000-0000-4000-8000-0000000000a1","network_id":"00000000-0000-4000-8000-0000000000b2"}`,
			result: state.AttachAttached, calls: 1,
		},
		// Answered before the attach is reached: nothing was spent, and the
		// outcome says a refusal and not that it may have been.
		"a credential 6net does not accept": {
			request: func() state.AttachRequest { return request() },
			status:  401, body: `{"error":"bad_credential"}`,
			result: state.AttachRefused, reason: "bad_credential", calls: 1,
		},
		"a 401 that echoes the nonce": {
			request: func() state.AttachRequest { return request() },
			status:  401, body: `{"error":"` + nonce + `"}`,
			result: state.AttachRefused, reason: "no reason given", calls: 1,
		},
		"a daemon that is too old for this 6net": {
			request: func() state.AttachRequest { return request() },
			status:  426, body: `{"error":"capver_too_old","floor":99}`,
			result: state.AttachRefused, reason: reasonCapver, calls: 1,
		},
		// A control plane with no attach: said as that, and settled.
		"a 6net with no attach": {
			request: func() state.AttachRequest { return request() },
			status:  404, body: `{"error":"` + nonce + `"}`,
			result: state.AttachRefused, reason: reasonUnsupported, calls: 1,
		},
		"no gateway named, so nothing to compare": {
			request: func() state.AttachRequest { r := request(); r.Enrollment.GatewayCA = ""; return r },
			result:  state.AttachDiscarded, reason: reasonUnchecked,
		},
		"a node that is not the one agreed to": {
			request: func() state.AttachRequest {
				r := request()
				r.NodeID = "00000000-0000-4000-8000-0000000000a0"
				return r
			},
			result: state.AttachDiscarded, reason: reasonOtherIdentity,
		},
		"a question about an enrolment, for a node that is not the one agreed to": {
			request: func() state.AttachRequest {
				r := request()
				r.Kind, r.NodeID = state.AttachKindDescribe, "00000000-0000-4000-8000-0000000000a0"
				return r
			},
			result: state.AttachDiscarded, reason: reasonOtherIdentity,
		},
		"no node agreed to": {
			request: func() state.AttachRequest { r := request(); r.NodeID = ""; return r },
			result:  state.AttachDiscarded, reason: reasonInvalid,
		},
		"an id that is a piece of the nonce": {
			request: func() state.AttachRequest { r := request(); r.ID = nonce[:16]; return r },
			result:  state.AttachDiscarded, reason: reasonInvalid,
		},
		"an enrolment id that is a piece of the nonce": {
			request: func() state.AttachRequest { r := request(); r.Enrollment.EnrollmentID = nonce[:16]; return r },
			result:  state.AttachDiscarded, reason: reasonInvalid,
		},
		// The nonce after something that reads like an id, which is not in
		// the nonce and has the nonce in it.
		"an id with the nonce after a real one": {
			request: func() state.AttachRequest { r := request(); r.ID += nonce; return r },
			result:  state.AttachDiscarded, reason: reasonInvalid,
		},
		"an enrolment id with the nonce after a real one": {
			request: func() state.AttachRequest { r := request(); r.Enrollment.EnrollmentID += nonce; return r },
			result:  state.AttachDiscarded, reason: reasonInvalid,
		},
		"a node with the nonce after a real one": {
			request: func() state.AttachRequest { r := request(); r.NodeID += nonce; return r },
			result:  state.AttachDiscarded, reason: reasonInvalid,
		},
		"a kind of request this daemon does not know": {
			request: func() state.AttachRequest { r := request(); r.Kind = "spend-twice"; return r },
			result:  state.AttachDiscarded, reason: reasonInvalid,
		},
		"no word on how the claim is made": {
			request: func() state.AttachRequest { r := request(); r.Via = ""; return r },
			result:  state.AttachDiscarded, reason: reasonInvalid,
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := newControl(t)
			if tc.status != 0 {
				c.status, c.body = tc.status, tc.body
			}
			store := joined(t)
			if err := store.OfferAttach(tc.request()); err != nil {
				t.Fatal(err)
			}
			var logs bytes.Buffer
			Watcher{Store: store, HTTP: c.Client(), BaseURL: c.URL, Log: func(format string, args ...any) {
				logs.WriteString(fmt.Sprintf(format, args...))
			}}.Once(t.Context())

			outcome, err := store.LoadAttachOutcome()
			if err != nil {
				t.Fatal(err)
			}
			if outcome.Result != tc.result || outcome.Reason != tc.reason {
				t.Fatalf("outcome = %s %q, want %s %q", outcome.Result, outcome.Reason, tc.result, tc.reason)
			}
			if c.calls.Load() != tc.calls {
				t.Fatalf("the enrolment was presented %d time(s), want %d", c.calls.Load(), tc.calls)
			}
			raw, err := json.Marshal(outcome)
			if err != nil {
				t.Fatal(err)
			}
			if bytes.Contains(raw, []byte(nonce)) || strings.Contains(logs.String(), nonce) {
				t.Fatalf("the nonce reached the outcome or the log: %s / %s", raw, logs.String())
			}
			// Taken and deleted before anything was written about it.
			if _, found, _ := store.TakeAttach(); found {
				t.Fatal("the handoff was still there to be taken again")
			}
			noSecretOnDisk(t, store.Dir)
		})
	}
}

func request() state.AttachRequest {
	return state.AttachRequest{
		ID: "00000000-0000-4000-8000-00000000d001", NodeID: nodeID, Via: state.ViaEnrollment,
		NotAfter: time.Now().Add(time.Minute).UTC().Format(time.RFC3339), Enrollment: enrollment(),
	}
}

// The handoff says how long its command waits, and holds no more of the
// enrolment than an attach uses.
func TestDaemon_TheHandoffHasADeadlineAndNoKey(t *testing.T) {
	store := joined(t)
	hold(t, store.Dir)

	type seen struct {
		raw     []byte
		request state.AttachRequest
		at      time.Time
	}
	taken := make(chan seen, 1)
	go func() {
		for t.Context().Err() == nil {
			raw, err := os.ReadFile(filepath.Join(store.Dir, "attach.json"))
			if err != nil {
				time.Sleep(2 * time.Millisecond)
				continue
			}
			if request, found, _ := store.TakeAttach(); found {
				taken <- seen{raw, request, time.Now()}
				return
			}
		}
	}()

	const wait = 300 * time.Millisecond
	started, brought := time.Now(), enrollment()
	// Brought with an origin, as `6net join --origin` brings one.
	brought.Origin = "https://control.example"
	_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: brought, Via: state.ViaEnrollment, Wait: wait}, Deps{Poll: 10 * time.Millisecond})
	if !errors.Is(err, ErrUnsettled) {
		t.Fatalf("run = %v, want %v", err, ErrUnsettled)
	}
	got := <-taken

	if bytes.Contains(got.raw, []byte(preauth)) || bytes.Contains(got.raw, []byte("fd06:6e7:0:2::1")) {
		t.Fatal("the handoff holds the pre-auth key or the gateway's address, which an attach does not use")
	}
	if bytes.Contains(got.raw, []byte("origin")) || bytes.Contains(got.raw, []byte("control.example")) {
		t.Fatalf("the handoff names an origin, which an attach does not use and an older daemon would compare: %s", bytes.ReplaceAll(got.raw, []byte(nonce), []byte("NONCE")))
	}
	want := brought.ForAttach()
	if got.request.Enrollment != want || got.request.Enrollment.Nonce != nonce {
		t.Fatalf("the handoff's enrolment = %+v, want %+v", got.request.Enrollment, want)
	}
	notAfter, err := time.Parse(time.RFC3339, got.request.NotAfter)
	if err != nil {
		t.Fatalf("not after = %q: %v", got.request.NotAfter, err)
	}
	// The command's own wait and a margin, to the second it is written in.
	earliest, latest := started.Add(wait+handoffMargin).Truncate(time.Second), got.at.Add(wait+handoffMargin)
	if notAfter.Before(earliest) || notAfter.After(latest) {
		t.Fatalf("not after = %s, want between %s and %s", notAfter, earliest, latest)
	}
}

// left waits for a command to have left its handoff in dir.
func left(t *testing.T, dir string) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(2 * time.Millisecond) {
		if _, err := os.Lstat(filepath.Join(dir, "attach.json")); err == nil {
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("the command left nothing for the daemon")
		}
	}
}

// A daemon that starts and finds a handoff waiting was not the one it was left
// for. It takes it, presents nothing, and says so to a command that may still
// be waiting.
func TestDaemon_AStartingDaemonDiscardsAHandoffLeftForAnEarlierOne(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	occupy(t, store.Dir)
	stopped, err := store.LockWatch()
	if err != nil {
		t.Fatal(err)
	}

	done := make(chan error, 1)
	go func() {
		_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 10 * time.Second},
			Deps{Poll: 5 * time.Millisecond})
		done <- err
	}()
	left(t, store.Dir)
	stopped()

	// Another daemon starts, and then looks as it always does.
	var started narration
	Watcher{Store: store, Log: started.logf}.DiscardWaiting()
	release, err := store.LockWatch()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(release)
	ticks, _ := daemon(t, store, c)
	looking(t, ticks)

	err = <-done
	if code, _ := exitcodes.Of(err); err == nil || code != exitcodes.Temporary || !strings.Contains(err.Error(), "was starting") || !strings.Contains(err.Error(), "not spent") {
		t.Fatalf("run = %v (exit %d), want it said that a starting daemon did not take it up", err, code)
	}
	if c.calls.Load() != 0 || c.asked.Load() != 0 {
		t.Fatal("a daemon presented a handoff that was waiting before it started")
	}
	if claims := mustClaims(t, store); len(claims) != 1 {
		t.Fatalf("claims = %+v, want nothing recorded", claims)
	}
	if !strings.Contains(started.String(), reasonDaemonStarted) || strings.Contains(started.String(), nonce) {
		t.Fatalf("the daemon logged %q", started.String())
	}
	noSecretOnDisk(t, store.Dir)
}

// A handoff left once the daemon says it takes them, and before its node is
// up, is that daemon's: it is there when the watcher starts, and is presented
// once.
func TestDaemon_AHandoffLeftWhileTheNodeComesUpIsPresentedOnce(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	hold(t, store.Dir)

	type ended struct {
		result Result
		err    error
	}
	done := make(chan ended, 1)
	go func() {
		result, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 10 * time.Second},
			Deps{Poll: 5 * time.Millisecond})
		done <- ended{result, err}
	}()
	left(t, store.Dir)

	// The node is up, and the watcher starts.
	ticks, _ := daemon(t, store, c)
	looking(t, ticks)

	got := <-done
	if got.err != nil || got.result.NetworkID != "00000000-0000-4000-8000-0000000000b2" {
		t.Fatalf("run = %+v, %v; want the enrolment presented once the node was up", got.result, got.err)
	}
	// The daemon has looked again and again since.
	for range 3 {
		ticks <- time.Now()
	}
	if c.calls.Load() != 1 {
		t.Fatalf("the enrolment was presented %d times, want once", c.calls.Load())
	}
	nothingLeft(t, store.Dir)
}

// A state directory that is another account's: the daemon's own, where it runs
// as a service user and the command was run as root. The command says whose it
// is and what to run, and has written nothing there.
func TestAStateDirectoryThatIsAnotherAccountsIsLeftAlone(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	before, err := os.ReadDir(store.Dir)
	if err != nil {
		t.Fatal(err)
	}
	var opened atomic.Int32
	owner := func(dir string) error { return &state.OtherOwnerError{Dir: dir, UID: 4294967000} }

	_, err = Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment,
		Confirm: func(Description) error { t.Error("asked about an attach that cannot be made from here"); return nil }},
		Deps{Session: sessionAt(c, &opened), Owner: owner})
	var other *state.OtherOwnerError
	if code, _ := exitcodes.Of(err); err == nil || code != exitcodes.Usage || errors.As(err, &other) {
		t.Fatalf("run = %v (exit %d), want what to run instead", err, code)
	}
	for _, said := range []string{store.Dir, "sudo -u '#4294967000' 6net", "Nothing was added"} {
		if !strings.Contains(err.Error(), said) {
			t.Fatalf("run = %q, want it to say %q", err, said)
		}
	}
	after, err := os.ReadDir(store.Dir)
	if err != nil || len(after) != len(before) {
		t.Fatalf("the directory holds %d file(s), had %d: something was written to another account's directory", len(after), len(before))
	}
	if c.calls.Load() != 0 || c.asked.Load() != 0 || opened.Load() != 0 {
		t.Fatal("6net was asked something")
	}
}

// A state directory named by a symbolic link: the link is whoever made it's,
// and says nothing about whose the directory is. Nothing is written through
// it, and nothing is asked of 6net.
func TestAStateDirectoryNamedByALinkIsLeftAlone(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	link := filepath.Join(t.TempDir(), "state")
	if err := os.Symlink(store.Dir, link); err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadDir(store.Dir)
	if err != nil {
		t.Fatal(err)
	}
	var opened atomic.Int32

	_, err = Run(t.Context(), Options{Dir: link, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment,
		Confirm: func(Description) error { t.Error("asked about an attach that cannot be made from here"); return nil }},
		Deps{Session: sessionAt(c, &opened)})
	if code, _ := exitcodes.Of(err); code != exitcodes.Usage || !errors.Is(err, state.ErrLinkedDir) || !strings.Contains(err.Error(), "Nothing was added") {
		t.Fatalf("run = %v (exit %d), want %v and exit %d", err, code, state.ErrLinkedDir, exitcodes.Usage)
	}
	after, err := os.ReadDir(store.Dir)
	if err != nil || len(after) != len(before) {
		t.Fatalf("the directory holds %d file(s), had %d: something was written through the link", len(after), len(before))
	}
	if c.calls.Load() != 0 || c.asked.Load() != 0 || opened.Load() != 0 {
		t.Fatal("6net was asked something")
	}
}

// A 6net that has no attach says so once it is asked, by either path, and the
// claim written down for the asking is taken back.
func TestA6netWithNoAttachIsSaidSoAndNothingIsClaimed(t *testing.T) {
	for name, withDaemon := range map[string]bool{"no daemon": false, "a daemon": true} {
		t.Run(name, func(t *testing.T) {
			c := newControl(t)
			c.status, c.body = 404, ``
			store := joined(t)
			var opened atomic.Int32
			if withDaemon {
				hold(t, store.Dir)
				ticks, _ := daemon(t, store, c)
				looking(t, ticks)
			}
			// As a login adds a machine: its caller knows what it is adding
			// it to, and 6net is not asked first.
			opts := Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaLogin, Wait: 10 * time.Second}
			_, err := Run(t.Context(), opts, Deps{Poll: 5 * time.Millisecond, Session: sessionAt(c, &opened)})
			var refused *enroll.AttachError
			if code, _ := exitcodes.Of(err); code != exitcodes.Usage || !errors.As(err, &refused) || !refused.Unsupported() ||
				!strings.Contains(err.Error(), "this 6net cannot add a machine") {
				t.Fatalf("run = %v (exit %d), want it said that this 6net cannot", err, code)
			}
			if c.calls.Load() != 1 {
				t.Fatalf("asked %d time(s)", c.calls.Load())
			}
			if claims := mustClaims(t, store); len(claims) != 1 {
				t.Fatalf("claims = %+v, want the claim nothing took to be gone", claims)
			}
			noSecretOnDisk(t, store.Dir)
		})
	}
}

// An answer from 6net that leaves out part of what would be agreed to is not
// put to anybody as a description of less, by either path, and nothing is
// presented.
func TestAnAnswerThatLeavesSomethingOutIsNotAskedAbout(t *testing.T) {
	for name, withDaemon := range map[string]bool{"no daemon": false, "a daemon": true} {
		t.Run(name, func(t *testing.T) {
			c := newControl(t)
			// The enrolment's own organisation, and no word on the rest.
			c.describeBody = `{"network_id":"00000000-0000-4000-8000-0000000000b2","network_name":"Acme Robotics","network_slug":"acme"}`
			store := joined(t)
			var opened atomic.Int32
			if withDaemon {
				hold(t, store.Dir)
				ticks, _ := daemon(t, store, c)
				looking(t, ticks)
			}
			opts := Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 10 * time.Second,
				Confirm: func(d Description) error { t.Errorf("asked about %+v", d); return nil }}
			_, err := Run(t.Context(), opts, Deps{Poll: 5 * time.Millisecond, Session: sessionAt(c, &opened)})
			if err == nil || c.calls.Load() != 0 {
				t.Fatalf("run = %v after %d attach(es), want a failure and none", err, c.calls.Load())
			}
			if withDaemon {
				if code, _ := exitcodes.Of(err); code != exitcodes.Temporary || !strings.Contains(err.Error(), reasonBadDescription) || !strings.Contains(err.Error(), "not spent") {
					t.Fatalf("run = %v (exit %d)", err, code)
				}
			} else if !errors.Is(err, enroll.ErrDescription) {
				t.Fatalf("run = %v, want %v", err, enroll.ErrDescription)
			}
			if claims := mustClaims(t, store); len(claims) != 1 {
				t.Fatalf("claims = %+v, want nothing recorded", claims)
			}
			noSecretOnDisk(t, store.Dir)
		})
	}
}

// What a daemon wrote down as a description is held to what 6net's own answer
// must be: everything, or it is not one.
func TestDaemon_ADescriptionThatLeavesSomethingOutIsNotOne(t *testing.T) {
	const home, other = "00000000-0000-4000-8000-0000000000b2", "00000000-0000-4000-8000-0000000000b3"
	whole := state.AttachOutcome{
		Result: state.AttachDescribed, NetworkID: home, NetworkName: "Acme " + nonce, Person: true,
		Networks: []state.AttachNetwork{{ID: home, Name: "Acme"}, {ID: other, Name: "Beta\x1b[2J", Slug: "beta"}},
	}
	got, err := descriptionOf(whole, nonce)
	want := Description{NetworkID: home, Person: true, Networks: []Network{{ID: home, Name: "Acme"}, {ID: other, Slug: "beta"}}}
	if err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("description = %+v, %v, want %+v", got, err, want)
	}
	for name, change := range map[string]func(*state.AttachOutcome){
		"no networks":                      func(o *state.AttachOutcome) { o.Networks = nil },
		"networks without the enrolment's": func(o *state.AttachOutcome) { o.Networks = o.Networks[1:] },
		"a network that is no identifier":  func(o *state.AttachOutcome) { o.Networks[1].ID = nonce },
		"a machine's in more than its own": func(o *state.AttachOutcome) { o.Person = false },
		"an enrolment's own no identifier": func(o *state.AttachOutcome) { o.NetworkID = "acme" },
	} {
		t.Run(name, func(t *testing.T) {
			outcome := whole
			outcome.Networks = append([]state.AttachNetwork(nil), whole.Networks...)
			change(&outcome)
			_, err := descriptionOf(outcome, nonce)
			if code, _ := exitcodes.Of(err); !errors.Is(err, enroll.ErrDescription) || code != exitcodes.Temporary {
				t.Fatalf("description = %v (exit %d), want %v", err, code, enroll.ErrDescription)
			}
		})
	}
}

// A daemon that never looks, or one too old to know how, leaves the enrolment
// unspent, and the command says so within its bound.
func TestDaemon_NobodyTakesIt_TheEnrolmentIsWithdrawnUnspent(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	hold(t, store.Dir)

	started := time.Now()
	_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 150 * time.Millisecond}, Deps{Poll: 10 * time.Millisecond})
	if !errors.Is(err, ErrNotTaken) {
		t.Fatalf("run = %v, want %v", err, ErrNotTaken)
	}
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Fatalf("the wait was not bounded: %s", elapsed)
	}
	if !strings.Contains(err.Error(), "not spent") {
		t.Fatalf("the timeout does not say the enrolment is unspent: %v", err)
	}
	if c.calls.Load() != 0 {
		t.Fatal("the enrolment was presented")
	}
	noSecretOnDisk(t, store.Dir)
	// And nothing is left for a daemon that starts later to find.
	Watcher{Store: store, HTTP: c.Client(), BaseURL: c.URL}.Once(t.Context())
	if c.calls.Load() != 0 {
		t.Fatal("a withdrawn enrolment was presented by a daemon that looked later")
	}
}

// A daemon that takes the enrolment and then says nothing leaves the command
// unable to say whether it was spent, and the command says exactly that.
func TestDaemon_TakenAndUnanswered_TheCommandSaysItMayBeSpent(t *testing.T) {
	store := joined(t)
	hold(t, store.Dir)

	taken := make(chan struct{})
	go func() {
		defer close(taken)
		for t.Context().Err() == nil {
			if _, found, _ := store.TakeAttach(); found {
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
	}()

	_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 300 * time.Millisecond}, Deps{Poll: 10 * time.Millisecond, AnswerWait: 100 * time.Millisecond})
	<-taken
	if !errors.Is(err, ErrUnsettled) {
		t.Fatalf("run = %v, want %v", err, ErrUnsettled)
	}
	if !strings.Contains(err.Error(), "may have been spent") {
		t.Fatalf("the timeout does not say the enrolment may be spent: %v", err)
	}
	noSecretOnDisk(t, store.Dir)
}

// A daemon whose node came up late in the command's wait is still presenting
// the enrolment when that wait ends. The command waits for its answer, and
// says what the control plane said: here that it was busy each time, which
// spent nothing.
func TestDaemon_TakenLateInTheWait_TheCommandIsToldTheAnswer(t *testing.T) {
	c := newControl(t)
	c.status, c.body = 503, `{"error":"retry"}`
	store := joined(t)
	hold(t, store.Dir)

	const wait = time.Second
	began := time.Now()
	done := make(chan error, 1)
	go func() {
		_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: wait},
			Deps{Poll: 5 * time.Millisecond, AnswerWait: 30 * time.Second})
		done <- err
	}()
	left(t, store.Dir)
	// The node is up, and the daemon takes it. The control plane is asked four
	// times with a second between, which outlasts the wait.
	Watcher{Store: store, HTTP: c.Client(), BaseURL: c.URL}.Once(t.Context())
	if elapsed := time.Since(began); elapsed < wait {
		t.Fatalf("the daemon had its answer after %s, inside the command's wait of %s", elapsed, wait)
	}

	err := <-done
	var refused *enroll.AttachError
	if errors.Is(err, ErrUnsettled) || !errors.As(err, &refused) || !refused.Busy() {
		t.Fatalf("run = %v, want it said that 6net was busy and the enrolment was not used", err)
	}
	if code, _ := exitcodes.Of(err); code != exitcodes.Temporary {
		t.Fatalf("exit = %d, want %d", code, exitcodes.Temporary)
	}
}

func TestDaemon_TheCommandIsInterrupted_TheEnrolmentIsWithdrawn(t *testing.T) {
	store := joined(t)
	hold(t, store.Dir)
	ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
	defer cancel()

	_, err := Run(ctx, Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: time.Minute}, Deps{Poll: 10 * time.Millisecond})
	if !errors.Is(err, context.DeadlineExceeded) || !strings.Contains(err.Error(), "not spent") {
		t.Fatalf("run = %v", err)
	}
	if _, found, _ := store.TakeAttach(); found {
		t.Fatal("an interrupted command left its enrolment for the daemon")
	}
}

// looking makes the daemon look, again and again, until the test ends.
func looking(t *testing.T, ticks chan<- time.Time) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			select {
			case ticks <- time.Now():
				time.Sleep(5 * time.Millisecond)
			case <-ctx.Done():
				return
			}
		}
	}()
	t.Cleanup(func() { cancel(); <-done })
}

// A command that stopped after leaving its enrolment, with nobody waiting for
// the answer, left it behind. The next command holds the attach lock, so the
// handoff is nobody's: it is withdrawn, unspent, and not presented.
func TestDaemon_AnEnrolmentLeftByACommandThatStoppedIsWithdrawnUnspent(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	hold(t, store.Dir)
	left := request()
	left.Enrollment.EnrollmentID = "00000000-0000-4000-8000-0000000000e9"
	if err := store.OfferAttach(left); err != nil {
		t.Fatal(err)
	}

	_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 100 * time.Millisecond}, Deps{Poll: 10 * time.Millisecond})
	if !errors.Is(err, ErrNotTaken) {
		t.Fatalf("run = %v, want %v", err, ErrNotTaken)
	}
	if _, found, err := store.TakeAttach(); found || err != nil {
		t.Fatalf("a handoff was left for the daemon: %t, %v", found, err)
	}
	if c.calls.Load() != 0 {
		t.Fatal("an enrolment nobody was waiting on was presented")
	}
	noSecretOnDisk(t, store.Dir)
}

// Two commands at once. The first has left its enrolment and the daemon has
// answered it. The second is told to wait its turn, and changes nothing: the
// first collects its own answer.
func TestDaemon_TwoCommandsAtOnce_TheSecondDisturbsNothing(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	hold(t, store.Dir)

	type ended struct {
		result Result
		err    error
	}
	first := make(chan ended, 1)
	go func() {
		// It looks for its answer rarely, so that the second command runs
		// between the daemon's answer and the first command's reading of it.
		result, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 5 * time.Second},
			Deps{Poll: 400 * time.Millisecond})
		first <- ended{result, err}
	}()

	// The daemon takes the first command's handoff and answers it.
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := os.Lstat(filepath.Join(store.Dir, "attach.json")); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the first command left nothing for the daemon")
		}
		time.Sleep(2 * time.Millisecond)
	}
	Watcher{Store: store, HTTP: c.Client(), BaseURL: c.URL}.Once(t.Context())

	other := enrollment()
	other.EnrollmentID = "00000000-0000-4000-8000-0000000000e3"
	_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: other, Via: state.ViaEnrollment, Wait: 50 * time.Millisecond}, Deps{Poll: 10 * time.Millisecond})
	if !errors.Is(err, state.ErrAttachBusy) {
		t.Fatalf("the second command = %v, want %v", err, state.ErrAttachBusy)
	}

	got := <-first
	if got.err != nil || got.result != (Result{NodeID: nodeID, NetworkID: "00000000-0000-4000-8000-0000000000b2", Daemon: true}) {
		t.Fatalf("the first command = %+v, %v, want its own answer", got.result, got.err)
	}
	if c.calls.Load() != 1 {
		t.Fatalf("%d enrolment(s) were presented, want the first command's alone", c.calls.Load())
	}
	noSecretOnDisk(t, store.Dir)
}

// The handoff is for the node a person was shown. A daemon that finds another
// identity in its directory presents nothing.
func TestDaemon_AnotherIdentityByTheTimeItIsTaken_NothingIsPresented(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	hold(t, store.Dir)

	type ended struct{ err error }
	done := make(chan ended, 1)
	go func() {
		_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 5 * time.Second},
			Deps{Poll: 5 * time.Millisecond})
		done <- ended{err}
	}()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := os.Lstat(filepath.Join(store.Dir, "attach.json")); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the command left nothing for the daemon")
		}
		time.Sleep(2 * time.Millisecond)
	}

	// The identity is replaced under the handoff, and a daemon then looks.
	replaced := identity()
	replaced.NodeID = "00000000-0000-4000-8000-0000000000a2"
	if err := store.SaveNode(replaced); err != nil {
		t.Fatal(err)
	}
	Watcher{Store: store, HTTP: c.Client(), BaseURL: c.URL}.Once(t.Context())

	if got := <-done; !errors.Is(got.err, enroll.ErrOtherIdentity) {
		t.Fatalf("run = %v, want %v", got.err, enroll.ErrOtherIdentity)
	}
	if c.calls.Load() != 0 || c.asked.Load() != 0 {
		t.Fatal("an enrolment agreed to for one node was used by another")
	}
	if _, err := store.LoadClaims(replaced.NodeID); !errors.Is(err, state.ErrNoClaims) {
		t.Fatalf("a claim was recorded for the other node: %v", err)
	}
	noSecretOnDisk(t, store.Dir)
}

// With no daemon the same holds: the node in the directory must be the one
// the caller named, before the machine is brought up for it.
func TestNoDaemon_AnotherIdentityThanTheOneAgreedTo_NothingIsPresented(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	var opened atomic.Int32
	_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: "00000000-0000-4000-8000-0000000000a0", Enrollment: enrollment(), Via: state.ViaEnrollment},
		Deps{Session: sessionAt(c, &opened)})
	if !errors.Is(err, enroll.ErrOtherIdentity) {
		t.Fatalf("run = %v, want %v", err, enroll.ErrOtherIdentity)
	}
	if c.calls.Load() != 0 || c.asked.Load() != 0 || opened.Load() != 0 {
		t.Fatal("the machine was brought up, or the enrolment used, for a node nobody agreed to add")
	}
	if _, err := Run(t.Context(), Options{Dir: store.Dir, Enrollment: enrollment(), Via: state.ViaEnrollment}, Deps{Session: sessionAt(c, &opened)}); err == nil {
		t.Fatal("an attach that names no node was accepted")
	}
}

// The question is asked once the control plane has said what the enrolment is
// for, and before the enrolment is used: by this command with no daemon, and
// through the daemon when there is one.
func TestTheEnrolmentIsDescribedBeforeAnybodyIsAsked(t *testing.T) {
	for name, withDaemon := range map[string]bool{"no daemon": false, "a daemon": true} {
		for answer, agree := range map[string]bool{"agreed": true, "declined": false} {
			t.Run(name+", "+answer, func(t *testing.T) {
				c := newControl(t)
				store := joined(t)
				var opened atomic.Int32
				if withDaemon {
					hold(t, store.Dir)
					ticks, _ := daemon(t, store, c)
					looking(t, ticks)
				}

				declined := errors.New("no")
				var asked []Description
				opts := Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 10 * time.Second,
					Confirm: func(d Description) error {
						if c.calls.Load() != 0 {
							t.Error("the enrolment was presented before anybody was asked")
						}
						asked = append(asked, d)
						if !agree {
							return declined
						}
						return nil
					}}
				result, err := Run(t.Context(), opts, Deps{Poll: 5 * time.Millisecond, Session: sessionAt(c, &opened)})

				// Everything the enrolment would do, by either path: it is a
				// person's, and these are the networks it reaches today.
				want := Description{
					NetworkID: "00000000-0000-4000-8000-0000000000b2", NetworkName: "Acme Robotics", NetworkSlug: "acme",
					Person: true,
					Networks: []Network{
						{ID: "00000000-0000-4000-8000-0000000000b2", Name: "Acme Robotics", Slug: "acme"},
						{ID: "00000000-0000-4000-8000-0000000000b3", Name: "Beta Works", Slug: "beta"},
					},
				}
				if len(asked) != 1 || !reflect.DeepEqual(asked[0], want) || c.asked.Load() != 1 {
					t.Fatalf("asked %+v after %d question(s) to 6net, want once, about %+v (run = %v)", asked, c.asked.Load(), want, err)
				}
				if agree {
					if err != nil || result.NetworkID != want.NetworkID || result.Daemon != withDaemon || c.calls.Load() != 1 {
						t.Fatalf("run = %+v, %v after %d attach(es)", result, err, c.calls.Load())
					}
				} else {
					if !errors.Is(err, declined) || c.calls.Load() != 0 {
						t.Fatalf("run = %v after %d attach(es), want the refusal and none", err, c.calls.Load())
					}
					if claims := mustClaims(t, store); len(claims) != 1 {
						t.Fatalf("claims = %+v, want nothing recorded for an enrolment nobody agreed to", claims)
					}
				}
				noSecretOnDisk(t, store.Dir)
			})
		}
	}
}

// A control plane from before the question cannot be asked. Nobody is asked
// to agree to something nothing is known of: the command stops, and the
// enrolment is not presented.
func TestAControlPlaneThatCannotSayIsNotAskedAbout(t *testing.T) {
	for _, status := range []int{404, 405, 501} {
		for name, withDaemon := range map[string]bool{"no daemon": false, "a daemon": true} {
			t.Run(fmt.Sprintf("%d, %s", status, name), func(t *testing.T) {
				c := newControl(t)
				c.describeStatus, c.describeBody = status, `{"error":"not_found"}`
				store := joined(t)
				var opened atomic.Int32
				if withDaemon {
					hold(t, store.Dir)
					ticks, _ := daemon(t, store, c)
					looking(t, ticks)
				}
				opts := Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 10 * time.Second,
					Confirm: func(Description) error { t.Error("asked a question with nothing known of the enrolment"); return nil }}
				_, err := Run(t.Context(), opts, Deps{Poll: 5 * time.Millisecond, Session: sessionAt(c, &opened)})
				if code, _ := exitcodes.Of(err); code != exitcodes.Usage || !errors.Is(err, enroll.ErrNoDescription) {
					t.Fatalf("run = %v (exit %d), want %v and exit %d", err, code, enroll.ErrNoDescription, exitcodes.Usage)
				}
				for _, want := range []string{"cannot say what the enrolment grants", "was not used"} {
					if !strings.Contains(err.Error(), want) {
						t.Fatalf("run = %q, want it to say %q", err, want)
					}
				}
				if c.asked.Load() != 1 || c.calls.Load() != 0 {
					t.Fatalf("6net was asked %d time(s) and the enrolment presented %d time(s), want once and never", c.asked.Load(), c.calls.Load())
				}
				if claims := mustClaims(t, store); len(claims) != 1 {
					t.Fatalf("claims = %+v, want nothing recorded for an enrolment that was not presented", claims)
				}
				noSecretOnDisk(t, store.Dir)
			})
		}
	}
}

// A 401 and a 426 are answered before the attach is reached. By either path
// the command says that nothing was used, and the claim written down for the
// asking is taken back.
func TestAnAnswerFromBeforeTheAttachSettlesThatNothingWasSpent(t *testing.T) {
	for name, tc := range map[string]struct {
		status int
		body   string
		code   int
	}{
		"a credential 6net does not accept": {401, `{"error":"bad_credential"}`, 0},
		"a connector that is too old":       {426, `{"error":"capver_too_old","floor":99}`, exitcodes.CapverTooOld},
	} {
		for path, withDaemon := range map[string]bool{"no daemon": false, "a daemon": true} {
			t.Run(name+", "+path, func(t *testing.T) {
				c := newControl(t)
				c.status, c.body = tc.status, tc.body
				store := joined(t)
				var opened atomic.Int32
				if withDaemon {
					hold(t, store.Dir)
					ticks, _ := daemon(t, store, c)
					looking(t, ticks)
				}
				opts := Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaLogin, Wait: 10 * time.Second}
				_, err := Run(t.Context(), opts, Deps{Poll: 5 * time.Millisecond, Session: sessionAt(c, &opened)})
				if code, _ := exitcodes.Of(err); err == nil || code != tc.code {
					t.Fatalf("run = %v (exit %d), want exit %d", err, code, tc.code)
				}
				if strings.Contains(err.Error(), "may have been spent") || !strings.Contains(strings.ToLower(err.Error()), "nothing was added and the enrolment was not used") {
					t.Fatalf("run = %q, want it said that the enrolment was not used", err)
				}
				if c.calls.Load() != 1 {
					t.Fatalf("presented %d time(s)", c.calls.Load())
				}
				if claims := mustClaims(t, store); len(claims) != 1 {
					t.Fatalf("claims = %+v, want the claim nothing took to be gone", claims)
				}
				noSecretOnDisk(t, store.Dir)
			})
		}
	}
}

// The longest a command waits is MaxWait, whatever it was asked for, so a
// daemon can hold a handoff to that.
func TestDaemon_ACommandWaitsNoLongerThanTheMost(t *testing.T) {
	store := joined(t)
	hold(t, store.Dir)

	taken := make(chan state.AttachRequest, 1)
	go func() {
		for t.Context().Err() == nil {
			if request, found, _ := store.TakeAttach(); found {
				taken <- request
				return
			}
			time.Sleep(2 * time.Millisecond)
		}
	}()
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, _ = Run(ctx, Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaLogin, Wait: 24 * time.Hour}, Deps{Poll: 5 * time.Millisecond})
	}()
	request := <-taken
	cancel()
	<-done

	notAfter, err := time.Parse(time.RFC3339, request.NotAfter)
	if err != nil {
		t.Fatalf("not after = %q: %v", request.NotAfter, err)
	}
	if latest := time.Now().Add(MaxWait + handoffMargin); notAfter.After(latest) {
		t.Fatalf("not after = %s, want no later than %s", notAfter, latest)
	}
}

// A refusal to describe is the control plane saying the enrolment would not
// be accepted either. Nobody is asked, and nothing is presented.
func TestAnEnrolmentThatIsRefusedADescriptionIsNotPresented(t *testing.T) {
	for name, withDaemon := range map[string]bool{"no daemon": false, "a daemon": true} {
		t.Run(name, func(t *testing.T) {
			c := newControl(t)
			c.describeStatus, c.describeBody = 403, `{"error":"refused"}`
			store := joined(t)
			var opened atomic.Int32
			if withDaemon {
				hold(t, store.Dir)
				ticks, _ := daemon(t, store, c)
				looking(t, ticks)
			}
			opts := Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 10 * time.Second,
				Confirm: func(Description) error { t.Error("asked about an enrolment that was refused"); return nil }}
			_, err := Run(t.Context(), opts, Deps{Poll: 5 * time.Millisecond, Session: sessionAt(c, &opened)})
			var refused *enroll.AttachError
			if code, _ := exitcodes.Of(err); code != exitcodes.EnrollRefused || !errors.As(err, &refused) || refused.Reason != "refused" {
				t.Fatalf("run = %v, want the refusal", err)
			}
			if c.calls.Load() != 0 {
				t.Fatal("a refused enrolment was presented")
			}
			noSecretOnDisk(t, store.Dir)
		})
	}
}

func TestDaemon_AStaleAnswerIsNotThisCommandsAnswer(t *testing.T) {
	store := joined(t)
	hold(t, store.Dir)
	if err := store.SaveAttachOutcome(state.AttachOutcome{ID: "00000000-0000-4000-8000-00000000d000", Result: state.AttachAttached, NodeID: "00000000-0000-4000-8000-0000000000a1", NetworkID: "00000000-0000-4000-8000-0000000000b9"}); err != nil {
		t.Fatal(err)
	}
	_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 100 * time.Millisecond}, Deps{Poll: 10 * time.Millisecond})
	if !errors.Is(err, ErrNotTaken) {
		t.Fatalf("run = %v, want %v", err, ErrNotTaken)
	}
}

// A daemon that stopped between taking a handoff and deleting it left a nonce
// on disk. The next one removes it without presenting it.
func TestDaemon_WhatAStoppedDaemonLeftIsDeletedAndNotPresented(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	if err := os.WriteFile(filepath.Join(store.Dir, ".attach.taken"), []byte(`{"id":"x","enrollment":{"nonce":"`+nonce+`"}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	ticks := make(chan time.Time)
	done := make(chan struct{})
	go func() {
		defer close(done)
		Watcher{Store: store, HTTP: c.Client(), BaseURL: c.URL, Ticks: ticks}.Run(ctx)
	}()
	ticks <- time.Now()
	cancel()
	<-done
	if c.calls.Load() != 0 {
		t.Fatal("a handoff of unknown fate was presented again")
	}
	noSecretOnDisk(t, store.Dir)
}

func TestSettledAnswers(t *testing.T) {
	for name, tc := range map[string]struct {
		outcome state.AttachOutcome
		code    int
		is      error
	}{
		"refused by control":    {state.AttachOutcome{Result: state.AttachRefused, Reason: "refused", Status: 403}, exitcodes.EnrollRefused, nil},
		"already claimed":       {state.AttachOutcome{Result: state.AttachRefused, Reason: "already_claimed", Status: 409}, exitcodes.Usage, nil},
		"capver":                {state.AttachOutcome{Result: state.AttachRefused, Reason: reasonCapver, Status: 426}, exitcodes.CapverTooOld, nil},
		"a credential refused":  {state.AttachOutcome{Result: state.AttachRefused, Reason: "bad_credential", Status: 401}, 0, nil},
		"expired":               {state.AttachOutcome{Result: state.AttachDiscarded, Reason: reasonExpired}, exitcodes.MaterialExpired, enroll.ErrAttachExpired},
		"another installation":  {state.AttachOutcome{Result: state.AttachDiscarded, Reason: reasonOtherInstallation}, exitcodes.Usage, enroll.ErrOtherInstallation},
		"other certificates":    {state.AttachOutcome{Result: state.AttachDiscarded, Reason: reasonOtherCertificates}, exitcodes.Usage, enroll.ErrOtherCertificates},
		"taken too late":        {state.AttachOutcome{Result: state.AttachDiscarded, Reason: reasonLate}, exitcodes.Temporary, nil},
		"a daemon that started": {state.AttachOutcome{Result: state.AttachDiscarded, Reason: reasonDaemonStarted}, exitcodes.Temporary, nil},
		"a 6net with no attach": {state.AttachOutcome{Result: state.AttachRefused, Reason: reasonUnsupported, Status: 404}, exitcodes.Usage, nil},
		"a 6net that was busy":  {state.AttachOutcome{Result: state.AttachRefused, Reason: "retry", Status: 503}, exitcodes.Temporary, nil},
		"unsettled":             {state.AttachOutcome{Result: state.AttachFailed, Reason: reasonUnreachable}, exitcodes.Temporary, nil},
		"a result nobody knows": {state.AttachOutcome{Result: "celebrated", Reason: nonce}, exitcodes.Temporary, nil},
	} {
		t.Run(name, func(t *testing.T) {
			_, err := settled(tc.outcome)
			if code, _ := exitcodes.Of(err); err == nil || code != tc.code {
				t.Fatalf("settled = %v (exit %d), want exit %d", err, code, tc.code)
			}
			if tc.is != nil && !errors.Is(err, tc.is) {
				t.Fatalf("settled = %v, want %v", err, tc.is)
			}
			if strings.Contains(err.Error(), nonce) {
				t.Fatalf("an outcome file's text was printed: %v", err)
			}
			if busy := name == "a 6net that was busy"; busy != strings.Contains(err.Error(), "the enrolment was not used; run the same command again") {
				t.Fatalf("settled = %q", err)
			}
		})
	}
}

// What keeps a running daemon from taking a handoff is said once for as long as
// it is the same, and again after it was gone.
func TestDaemon_WhatItCannotTakeIsSaidOnce(t *testing.T) {
	store := joined(t)
	hold(t, store.Dir)
	taken := filepath.Join(store.Dir, ".attach.taken")
	block := func() {
		t.Helper()
		if err := errors.Join(os.Mkdir(taken, 0o700), os.WriteFile(filepath.Join(taken, "x"), nil, 0o600)); err != nil {
			t.Fatal(err)
		}
	}
	look, logs := daemon(t, store, newControl(t))
	said := func() int { return strings.Count(logs.String(), "taking the enrolment") }
	looks := func(n int) {
		for range n {
			look <- time.Now()
		}
	}

	block()
	if err := store.OfferAttach(request()); err != nil {
		t.Fatal(err)
	}
	looks(5)
	if said() != 1 {
		t.Fatalf("five looks said it %d times: %s", said(), logs)
	}
	// Gone for a look, in which nothing waits.
	if err := os.RemoveAll(taken); err != nil {
		t.Fatal(err)
	}
	if _, err := store.WithdrawAttach(); err != nil {
		t.Fatal(err)
	}
	looks(2)
	block()
	if err := store.OfferAttach(request()); err != nil {
		t.Fatal(err)
	}
	looks(3)
	if said() != 2 {
		t.Fatalf("it came back and was said %d times in all: %s", said(), logs)
	}
}

// A daemon that cannot tell whether a handoff waits does not say that none does, and
// says why it cannot tell.
func TestDaemon_WhatItCannotLookForIsNotGone(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads through a directory's mode")
	}
	store := joined(t)
	if left := (Watcher{Store: store}).DiscardWaiting(); len(left) != 0 {
		t.Fatalf("%v is there where nothing was left", left)
	}
	if err := os.Chmod(store.Dir, 0o300); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(store.Dir, 0o700) })
	var said strings.Builder
	w := Watcher{Store: store, Log: func(format string, args ...any) { fmt.Fprintf(&said, format+"\n", args...) }}
	if left := w.DiscardWaiting(); !slices.Equal(left, []string{"attach.json", ".attach.taken"}) {
		t.Errorf("of a directory that cannot be listed it says that %v is there, want either name", left)
	}
	if !strings.Contains(said.String(), "attach: looking for an enrolment left for the daemon: ") {
		t.Errorf("it said %q, want why it cannot tell", said.String())
	}
}

// What is left at a daemon's start by either name of a handoff is taken away where it
// is a file, a link or a directory with nothing in it. A directory with
// something in it is nobody's to empty: it stays, and is named.
func TestDaemon_WhatIsInTheWayAtItsStartIsNamed(t *testing.T) {
	const waits, taken = "attach.json", ".attach.taken"
	type made func(t *testing.T, path string)
	file := func(t *testing.T, path string) {
		if err := os.WriteFile(path, []byte("{}"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	empty := func(t *testing.T, path string) {
		if err := os.Mkdir(path, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	full := func(t *testing.T, path string) { empty(t, path); file(t, filepath.Join(path, "x")) }
	link := func(to string) made {
		return func(t *testing.T, path string) {
			if err := os.Symlink(to, path); err != nil {
				t.Fatal(err)
			}
		}
	}
	theirs := t.TempDir()
	full(t, filepath.Join(theirs, "directory"))
	file(t, filepath.Join(theirs, "file"))

	for name, is := range map[string]struct {
		there map[string]made
		// left is what stays, and full what of it still has something in it.
		left, full []string
	}{
		"nothing":                                 {nil, nil, nil},
		"a file that waits":                       {map[string]made{waits: file}, nil, nil},
		"a file that was taken":                   {map[string]made{taken: file}, nil, nil},
		"a file of each":                          {map[string]made{waits: file, taken: file}, nil, nil},
		"links to files":                          {map[string]made{waits: link(theirs + "/file"), taken: link(theirs + "/file")}, nil, nil},
		"a link to a directory that waits":        {map[string]made{waits: link(theirs + "/directory")}, nil, nil},
		"a link to a directory that was taken":    {map[string]made{taken: link(theirs + "/directory")}, nil, nil},
		"an empty directory that waits":           {map[string]made{waits: empty}, nil, nil},
		"a directory that waits":                  {map[string]made{waits: full}, []string{taken}, []string{taken}},
		"a directory that was taken":              {map[string]made{taken: full}, []string{taken}, []string{taken}},
		"a directory in the way of a file":        {map[string]made{waits: file, taken: full}, []string{waits, taken}, []string{taken}},
		"a directory in the way of a directory":   {map[string]made{waits: full, taken: full}, []string{waits, taken}, []string{waits, taken}},
		"an empty directory that was taken":       {map[string]made{taken: empty}, nil, nil},
		"an empty directory in the way of a file": {map[string]made{waits: file, taken: empty}, nil, nil},
	} {
		t.Run(name, func(t *testing.T) {
			dir := joined(t).Dir
			for path, makes := range is.there {
				makes(t, filepath.Join(dir, path))
			}
			if err := state.Exclusive(dir, func(held *state.Store) error {
				if left := (Watcher{Store: held}).DiscardWaiting(); !slices.Equal(left, is.left) {
					t.Errorf("it says that %v is there, want %v", left, is.left)
				}
				return nil
			}); err != nil {
				t.Fatal(err)
			}
			var there, kept []string
			for _, path := range []string{waits, taken} {
				if _, err := os.Lstat(filepath.Join(dir, path)); err == nil {
					there = append(there, path)
				}
				if _, err := os.Lstat(filepath.Join(dir, path, "x")); err == nil {
					kept = append(kept, path)
				}
			}
			if !slices.Equal(there, is.left) {
				t.Errorf("%v is there, want %v", there, is.left)
			}
			if !slices.Equal(kept, is.full) {
				t.Errorf("%v still have what was in them, want %v", kept, is.full)
			}
			for _, path := range []string{"file", "directory/x"} {
				if _, err := os.Lstat(filepath.Join(theirs, path)); err != nil {
					t.Errorf("what a link leads to: %v", err)
				}
			}
		})
	}
}
