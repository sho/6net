package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// runIt runs the command the way main does, minus the signal context.
func runIt(args ...string) (int, string, string) {
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), args, &stdout, &stderr)
	return code, stdout.String(), stderr.String()
}

func TestHelpIsAnsweredBeforeTheEnvironmentIsRead(t *testing.T) {
	t.Setenv(enroll.VarHeadURL, "")

	for _, ask := range []string{"--help", "-h", "-help"} {
		code, stdout, stderr := runIt(ask)
		if code != exitcodes.OK {
			t.Fatalf("%s = %d, want 0:\n%s%s", ask, code, stdout, stderr)
		}
		if !strings.HasPrefix(stdout, "usage: "+name) {
			t.Fatalf("%s printed:\n%s", ask, stdout)
		}
		if stderr != "" {
			t.Fatalf("%s wrote to stderr: %q", ask, stderr)
		}
		for _, documented := range []string{
			"-verbose", "-version",
			enroll.VarHeadURL, enroll.VarHostname, enroll.VarStateDir,
			gateway.VarUpstream, gateway.VarIngressSecret, gateway.VarLeaseAddr,
			enroll.VarPreauthKey, enroll.VarEnrollmentID, enroll.VarNonce,
		} {
			if !strings.Contains(stdout, documented) {
				t.Errorf("%s does not document %s:\n%s", ask, documented, stdout)
			}
		}
	}
}

func TestVersionIsAnsweredBeforeTheEnvironmentIsRead(t *testing.T) {
	t.Setenv(enroll.VarHeadURL, "")

	code, stdout, stderr := runIt("--version")
	if code != exitcodes.OK {
		t.Fatalf("--version = %d, want 0:\n%s%s", code, stdout, stderr)
	}
	if strings.TrimSpace(stdout) != version.String() {
		t.Fatalf("--version printed %q, want %q", stdout, version.String())
	}
}

func TestStrayArgumentsAndUnknownFlagsAreUsageErrors(t *testing.T) {
	for _, tc := range []struct {
		args  []string
		names string
	}{
		{[]string{"somewhere"}, "somewhere"},
		{[]string{"gateway"}, "gateway"},
		{[]string{"--verbose", "extra"}, "extra"},
		{[]string{"--nope"}, "nope"},
	} {
		code, stdout, stderr := runIt(tc.args...)
		if code != exitcodes.Usage {
			t.Errorf("%v = %d, want %d", tc.args, code, exitcodes.Usage)
		}
		if stdout != "" {
			t.Errorf("%v wrote to stdout: %q", tc.args, stdout)
		}
		if !strings.Contains(stderr, tc.names) {
			t.Errorf("%v: stderr %q does not name %q", tc.args, stderr, tc.names)
		}
	}
}

// The gateway refuses before it touches a head: a missing variable will be just
// as missing after a restart, so it exits Usage rather than Temporary and a
// supervisor does not restart into it.
func TestEachMissingVariableIsAUsageErrorThatNamesIt(t *testing.T) {
	for _, missing := range []string{
		enroll.VarHeadURL,
		enroll.VarStateDir,
		enroll.VarHostname,
		gateway.VarUpstream,
		gateway.VarIngressSecret,
		gateway.VarLeaseAddr,
	} {
		t.Run(missing, func(t *testing.T) {
			firstBootEnvironment(t, t.TempDir())
			t.Setenv(missing, "")

			code, stdout, stderr := runIt()
			if code != exitcodes.Usage {
				t.Fatalf("exit %d, want %d:\n%s%s", code, exitcodes.Usage, stdout, stderr)
			}
			if !strings.Contains(stderr, missing) {
				t.Fatalf("the refusal does not name %s:\n%s", missing, stderr)
			}
		})
	}
}

// The lease API's only authentication is a bearer the control plane holds, so
// it must never be bound where the overlay can reach it.
func TestALeaseAddressOnTheOverlayIsAUsageError(t *testing.T) {
	firstBootEnvironment(t, t.TempDir())
	t.Setenv(gateway.VarLeaseAddr, "[fd06:6e7:0:1::1]:8079")

	code, stdout, stderr := runIt()
	if code != exitcodes.Usage {
		t.Fatalf("exit %d, want %d:\n%s%s", code, exitcodes.Usage, stdout, stderr)
	}
	if !strings.Contains(stderr, "overlay address") {
		t.Fatalf("the refusal does not say why:\n%s", stderr)
	}
}

func TestAnUpstreamWithUserinfoIsRefusedWithoutEchoingIt(t *testing.T) {
	firstBootEnvironment(t, t.TempDir())
	t.Setenv(gateway.VarUpstream, "http://user:hunter2@control:24081")

	code, _, stderr := runIt()
	if code != exitcodes.Usage {
		t.Fatalf("exit %d, want %d:\n%s", code, exitcodes.Usage, stderr)
	}
	if strings.Contains(stderr, "hunter2") {
		t.Fatalf("the refusal echoed the credential:\n%s", stderr)
	}
}

// The state volume is the identity, and the three one-shot variables buy only
// the FIRST one. A gateway container re-created without them has to come back
// on the node in its volume.
//
// What the run reaches here is the join, which refuses because this state
// directory holds a node.json and no tailscale node key — the step AFTER the
// environment, and so the proof the environment was read.
func TestAStoredNodeDoesNotNeedTheOneShotMaterial(t *testing.T) {
	dir := t.TempDir()
	seedNode(t, dir)
	restartEnvironment(t, dir)

	code, stdout, stderr := runIt()

	for _, spent := range []string{enroll.VarPreauthKey, enroll.VarEnrollmentID, enroll.VarNonce} {
		if strings.Contains(stderr, spent+" is not set") {
			t.Fatalf("the gateway demanded %s, which it has an identity instead of:\n%s", spent, stderr)
		}
	}
	if !strings.Contains(stderr, "a rejoin needs the state directory") {
		t.Fatalf("exit %d and did not reach the join:\n%s%s", code, stdout, stderr)
	}
}

// The other half of the same rule: with no node in the state directory there
// is nothing to come back as, and the one-shot trio is the only way in.
func TestAnEmptyStateDirectoryStillNeedsTheOneShotMaterial(t *testing.T) {
	for _, missing := range []string{enroll.VarPreauthKey, enroll.VarEnrollmentID, enroll.VarNonce} {
		t.Run(missing, func(t *testing.T) {
			firstBootEnvironment(t, t.TempDir())
			t.Setenv(missing, "")

			code, stdout, stderr := runIt()
			if code != exitcodes.Usage {
				t.Fatalf("exit %d, want %d:\n%s%s", code, exitcodes.Usage, stdout, stderr)
			}
			if !strings.Contains(stderr, missing+" is not set") {
				t.Fatalf("the refusal does not name %s:\n%s", missing, stderr)
			}
		})
	}
}

// A 401 from the cert endpoint is the two containers holding different
// secrets, which no restart fixes. Everything else is retryable, and the
// supervisor restarting is the retry.
func TestFirstCertFailureIsFatalOnlyOnA401(t *testing.T) {
	fatal := firstCertFailure(&gateway.RefusedError{StatusCode: http.StatusUnauthorized, Reason: "invalid_bearer"})

	code, isFatal := exitcodes.Of(fatal)
	if !isFatal || code != exitcodes.Usage {
		t.Errorf("a 401 exits %d (fatal %v), want %d", code, isFatal, exitcodes.Usage)
	}
	if !strings.Contains(fatal.Error(), gateway.VarIngressSecret) {
		t.Errorf("the refusal does not name the variable to fix: %v", fatal)
	}
	var refused *gateway.RefusedError
	if !errors.As(fatal, &refused) {
		t.Errorf("the refusal lost the error it wraps: %v", fatal)
	}

	for _, retryable := range []error{
		&gateway.RefusedError{StatusCode: http.StatusUnprocessableEntity, Reason: "invalid_address"},
		&gateway.RefusedError{StatusCode: http.StatusServiceUnavailable},
		&gateway.RefusedError{StatusCode: http.StatusForbidden},
		errors.New("dial tcp: connection refused"),
	} {
		if _, isFatal := exitcodes.Of(firstCertFailure(retryable)); isFatal {
			t.Errorf("%v was treated as fatal", retryable)
		}
	}
}

// The exit code a supervisor reads at boot: 2 for the secret mismatch, so a
// restart policy of on-failure stops rather than looping, and 75 for the
// retryable rest.
func TestABootTime401ExitsUsageAndTheRestExitTemporary(t *testing.T) {
	_, complain := narrate(&bytes.Buffer{}, &bytes.Buffer{})

	var stderr bytes.Buffer
	_, complainTo := narrate(&bytes.Buffer{}, &stderr)
	if code := complainTo(firstCertFailure(&gateway.RefusedError{StatusCode: http.StatusUnauthorized, Reason: "invalid_bearer"})); code != exitcodes.Usage {
		t.Fatalf("a boot-time 401 exits %d, want %d", code, exitcodes.Usage)
	}
	if !strings.Contains(stderr.String(), gateway.VarIngressSecret) {
		t.Fatalf("the diagnostic does not name %s:\n%s", gateway.VarIngressSecret, stderr.String())
	}

	if code := complain(firstCertFailure(&gateway.RefusedError{StatusCode: http.StatusServiceUnavailable})); code != exitcodes.Temporary {
		t.Fatalf("a boot-time 503 exits %d, want %d", code, exitcodes.Temporary)
	}
	if code := complain(firstCertFailure(errors.New("dial tcp: connection refused"))); code != exitcodes.Temporary {
		t.Fatalf("an unreachable control plane exits %d, want %d", code, exitcodes.Temporary)
	}
}

// First boot: no node in the state directory, so the identity comes from the
// exchange — once, signed as the gateway itself, and written down.
//
// Restart: the same state directory and no nonce. The identity is the stored
// one and the control plane is not asked again; a second exchange past the
// material's hour would be a 410 that kills a working gateway.
func TestGatewayIdentityExchangesOnFirstBootAndNotAfter(t *testing.T) {
	secret := []byte("the-shared-secret")
	self := netip.MustParseAddr("fd06:6e7:0:1::1")

	var exchanges int
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		exchanges++
		if r.Method != http.MethodPost || r.URL.Path != enroll.Path {
			t.Errorf("%s %s, want POST %s", r.Method, r.URL.Path, enroll.Path)
		}
		if got := r.Header.Get(gateway.PeerHeader); got != self.String() {
			t.Errorf("%s = %q, want the gateway naming itself %s", gateway.PeerHeader, got, self)
		}
		ts, err := strconv.ParseInt(r.Header.Get(gateway.PeerTsHeader), 10, 64)
		if err != nil {
			t.Errorf("%s: %v", gateway.PeerTsHeader, err)
		}
		if got, want := r.Header.Get(gateway.PeerSigHeader), gateway.Sign(secret, self.String(), ts); got != want {
			t.Errorf("%s = %q, want %q", gateway.PeerSigHeader, got, want)
		}

		var body map[string]string
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body["enrollment_id"] != "01920000-0000-7000-8000-000000000001" || body["nonce"] != "the-nonce" {
			t.Errorf("exchange body = %v", body)
		}

		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"node_id":         "01920000-0000-7000-8000-0000000000aa",
			"node_credential": "cred-shhh",
		})
	}))
	t.Cleanup(server.Close)

	upstream, err := url.Parse(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	client := gateway.SelfClient(secret, self)

	firstBoot := gateway.Config{
		Join: enroll.Env{
			HeadURL:      "https://head.6net.example",
			PreauthKey:   "the-preauth-key",
			EnrollmentID: "01920000-0000-7000-8000-000000000001",
			Nonce:        "the-nonce",
			StateDir:     dir,
			Hostname:     "gateway",
			GatewayAddr:  netip.AddrPortFrom(self, gateway.Port),
		},
		Upstream: upstream,
		Secret:   secret,
	}

	node, err := gatewayIdentity(context.Background(), firstBoot, store, client)
	if err != nil {
		t.Fatalf("first boot: %v", err)
	}
	if exchanges != 1 {
		t.Fatalf("first boot made %d exchanges, want 1", exchanges)
	}
	if node.NodeID != "01920000-0000-7000-8000-0000000000aa" || node.NodeCredential != "cred-shhh" {
		t.Fatalf("first boot node = %+v", node)
	}
	if node.HeadURL != firstBoot.Join.HeadURL || node.Hostname != "gateway" {
		t.Fatalf("the exchange did not write down what brings the gateway back: %+v", node)
	}
	if _, err := os.Stat(filepath.Join(dir, "node.json")); err != nil {
		t.Fatalf("the identity was not written to the state directory: %v", err)
	}

	restart := firstBoot
	restart.Join.PreauthKey, restart.Join.EnrollmentID, restart.Join.Nonce = "", "", ""

	again, err := gatewayIdentity(context.Background(), restart, store, client)
	if err != nil {
		t.Fatalf("restart: %v", err)
	}
	if exchanges != 1 {
		t.Fatalf("the restart exchanged again (%d exchanges)", exchanges)
	}
	if again != node {
		t.Fatalf("restart node = %+v, want the stored %+v", again, node)
	}
}

// A state directory this process cannot read is not a first boot: exchanging
// over it would mint a second identity for a gateway that already has one.
func TestGatewayIdentityDoesNotExchangeOverAnUnreadableNode(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "node.json"), []byte("{not json"), 0o600); err != nil {
		t.Fatal(err)
	}

	server := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		t.Error("the control plane was asked for an exchange")
	}))
	t.Cleanup(server.Close)
	upstream, _ := url.Parse(server.URL)

	cfg := gateway.Config{
		Join:     enroll.Env{EnrollmentID: "x", Nonce: "y", StateDir: dir},
		Upstream: upstream,
	}
	if _, err := gatewayIdentity(context.Background(), cfg, &state.Store{Dir: dir}, server.Client()); err == nil {
		t.Fatal("an unreadable node.json was accepted")
	}
}

func TestTheInboundDoorIsTLS13AndHTTP11Only(t *testing.T) {
	config := gatewayTLS(func(*tls.ClientHelloInfo) (*tls.Certificate, error) { return nil, nil })

	if config.MinVersion != tls.VersionTLS13 {
		t.Errorf("MinVersion = %x, want TLS 1.3", config.MinVersion)
	}
	if len(config.NextProtos) != 1 || config.NextProtos[0] != "http/1.1" {
		t.Errorf("NextProtos = %v, want [http/1.1]", config.NextProtos)
	}
	if config.GetCertificate == nil {
		t.Error("no GetCertificate")
	}
}

func TestStatusOfReportsAddressesAndLogsIncompleteObservations(t *testing.T) {
	var logged []string
	say := func(format string, args ...any) { logged = append(logged, format) }

	status := statusOf(tsnode.Report{
		HomeDERP:        "6net-sin",
		Endpoint:        "203.0.113.7:41641",
		Relayed:         true,
		Addresses:       []netip.Addr{netip.MustParseAddr("fd06:6e7:0:1::1"), netip.MustParseAddr("fd06:6e7:0:2::1")},
		ObservationsErr: errors.New("no interfaces"),
	}, say)

	if status.NetworkReportVersion != 1 || status.HomeDERP != "6net-sin" || !status.Relayed || status.Endpoint != "203.0.113.7:41641" {
		t.Fatalf("status = %+v", status)
	}
	if strings.Join(status.Addresses, ",") != "fd06:6e7:0:1::1,fd06:6e7:0:2::1" {
		t.Fatalf("Addresses = %v", status.Addresses)
	}
	if len(logged) != 1 || !strings.Contains(logged[0], "observations incomplete") {
		t.Fatalf("logged %v, want one line about incomplete observations", logged)
	}
	if len(status.Services) != 0 {
		t.Fatalf("the gateway advertised services: %v", status.Services)
	}
}

// A library error cannot put terminal controls or extra lines into the log.
func TestNarrationIsOneSanitizedLine(t *testing.T) {
	var stdout, stderr bytes.Buffer
	say, complain := narrate(&stdout, &stderr)

	say("hello %s", "\x1b[31mred\nline")
	complain(errors.New("bad\x1b]0;title\x07\nthing"))

	for _, out := range []string{stdout.String(), stderr.String()} {
		if strings.Count(out, "\n") != 1 || strings.ContainsAny(out, "\x1b\x07") {
			t.Fatalf("not one clean line: %q", out)
		}
	}
	if !strings.HasPrefix(stderr.String(), name+": ") {
		t.Fatalf("stderr %q does not name the command", stderr.String())
	}
}

func TestLibraryLoggerIsNilUnlessVerbose(t *testing.T) {
	if libraryLogger(false, &bytes.Buffer{}) != nil {
		t.Fatal("quiet logger is not nil")
	}
	var stderr bytes.Buffer
	libraryLogger(true, &stderr)("magicsock: %d", 1)
	if stderr.String() != "magicsock: 1\n" {
		t.Fatalf("verbose logger wrote %q", stderr.String())
	}
}

func seedNode(t *testing.T, dir string) {
	t.Helper()
	if err := (&state.Store{Dir: dir}).SaveNode(state.Node{
		NodeID:         "01920000-0000-7000-8000-0000000000ff",
		NodeCredential: "the-node-credential",
		HeadURL:        "https://head.6net.example",
		Hostname:       "gateway",
		LastRevision:   state.NoRevision,
	}); err != nil {
		t.Fatalf("seeding the state directory: %v", err)
	}
}

// restartEnvironment is a re-created container's: everything the deploy sets on
// every start, and none of the one-shot material a first boot was handed. The
// empty values shield the test from an ambient OVERLAY_*.
func restartEnvironment(t *testing.T, stateDir string) {
	t.Helper()

	t.Setenv(enroll.VarHeadURL, "https://head.6net.example")
	t.Setenv(enroll.VarPreauthKey, "")
	t.Setenv(enroll.VarEnrollmentID, "")
	t.Setenv(enroll.VarNonce, "")
	t.Setenv(enroll.VarStateDir, stateDir)
	t.Setenv(enroll.VarHostname, "gateway")
	t.Setenv(gateway.VarUpstream, "http://control:24081")
	t.Setenv(gateway.VarIngressSecret, "the-shared-secret")
	t.Setenv(gateway.VarLeaseAddr, "127.0.0.1:0")
}

// firstBootEnvironment is restartEnvironment plus the one-shot trio.
func firstBootEnvironment(t *testing.T, stateDir string) {
	t.Helper()

	restartEnvironment(t, stateDir)
	t.Setenv(enroll.VarPreauthKey, "the-preauth-key")
	t.Setenv(enroll.VarEnrollmentID, "01920000-0000-7000-8000-000000000001")
	t.Setenv(enroll.VarNonce, "the-nonce")
}
