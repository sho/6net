package sixnet

import (
	"context"
	"encoding/json"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A program that embeds the client tells these refusals by the names it is given here,
// so they are the node's own errors.
func TestTheIPv6ErrorsAreTheNodes(t *testing.T) {
	if ErrNoIPv6 != tsnode.ErrNoIPv6 || ErrNoOverlayAddress != tsnode.ErrNoOverlayAddress {
		t.Errorf("ErrNoIPv6 is %v and ErrNoOverlayAddress is %v, want the node's", ErrNoIPv6, ErrNoOverlayAddress)
	}
}

func fixture(t *testing.T) Enrollment {
	s := httptest.NewTLSServer(nil)
	defer s.Close()
	return Enrollment{EnrollmentID: "enrollment", Nonce: "secret-nonce", PreauthKey: "secret-key", HeadURL: "https://head.example", ExpiresAt: time.Now().Add(time.Hour).Format(time.RFC3339), GatewayAddr: "fd06:6e7:0:1::1", GatewayPort: 443, GatewayCA: string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: s.Certificate().Raw}))}
}

func TestEnrollmentEnvelopeAndTrustedOrigin(t *testing.T) {
	e := fixture(t)
	raw, _ := json.Marshal(e)
	for _, wire := range []string{string(raw), `{"enrollment":` + string(raw) + `,"replaced":["other"]}`, `{"origin":"https://attacker.example",` + string(raw[1:])} {
		if _, err := DecodeEnrollment(strings.NewReader(wire), ""); err == nil {
			t.Error("accepted implicit origin")
		}
		got, err := DecodeEnrollment(strings.NewReader(wire), "https://control.example/")
		if err != nil {
			t.Fatal(err)
		}
		want := e
		want.Origin = "https://control.example"
		if got != want {
			t.Fatal("wrong enrollment or trusted origin")
		}
		c := Client{Dir: t.TempDir()}
		if err := c.Stage(got); err != nil {
			t.Fatal(err)
		}
		info, err := os.Stat(filepath.Join(c.Dir, "enrollment.json"))
		if err != nil || info.Mode().Perm() != 0600 {
			t.Fatal("unprotected state")
		}
		got.Nonce = "different"
		if c.Stage(got) == nil {
			t.Fatal("overwrote a staged identity")
		}
	}
}

// An enrollment that is staged already is staged again with nothing done, also where
// an install has written it in its own form since. Any other is refused.
func TestStagingTheSameEnrollmentAgain(t *testing.T) {
	good := fixture(t)
	good.Origin = "https://control.example"
	for name, c := range map[string]struct {
		how  func(*Enrollment)
		same bool
	}{
		"as it is":                        {func(*Enrollment) {}, true},
		"with the address in capitals":    {func(e *Enrollment) { e.HeadURL = "HTTPS://HEAD.example:443/" }, true},
		"with a line after a certificate": {func(e *Enrollment) { e.GatewayCA += "\n" }, true},
		"for another control server":      {func(e *Enrollment) { e.HeadURL = "https://other.example" }, false},
		"with another nonce":              {func(e *Enrollment) { e.Nonce = "another" }, false},
		"with another origin":             {func(e *Enrollment) { e.Origin = "https://other.example" }, false},
	} {
		t.Run(name, func(t *testing.T) {
			e := good
			c.how(&e)
			kept, err := enroll.KeptEnrollment(good)
			if err != nil {
				t.Fatal(err)
			}
			kept.Origin = good.Origin
			client := Client{Dir: t.TempDir()}
			store := &state.Store{Dir: client.Dir}
			if err := store.SaveEnrollment(kept); err != nil {
				t.Fatal(err)
			}
			if err := client.Stage(e); (err == nil) != c.same {
				t.Errorf("Stage = %v", err)
			}
			if got, err := store.LoadEnrollment(); err != nil || got != kept {
				t.Errorf("what is staged was changed: %v, %v", got, err)
			}
		})
	}
}

func TestEnrollmentErrorsAreRedacted(t *testing.T) {
	raw, _ := json.Marshal(fixture(t))
	for _, wire := range []string{
		`{"enrollment":{"nonce":"secret-nonce","gateway_port":"secret-key"}}`,
		`{"enrollment":null,"nonce":"secret-nonce"}`,
		string(raw) + `secret-key`,
		strings.Replace(string(raw), "443", "98765432109876543210987654321", 1),
		strings.Replace(string(raw), "fd06:6e7:0:1::1", "secret-nonce", 1),
		strings.Repeat("secret-key", 8000),
	} {
		if _, err := DecodeEnrollment(strings.NewReader(wire), "https://control.example"); err == nil || strings.Contains(err.Error(), "secret") || strings.Contains(err.Error(), "987654") {
			t.Fatalf("missing or unsafe error: %v", err)
		}
	}
}

func TestProductConfigIsolation(t *testing.T) {
	p := DefaultProduct()
	other := ProductConfig{Name: "gentility", Label: "ai.gentility.connector", StateDir: "/var/lib/gentility", LogDir: "/var/log/gentility", TunName: "gentility0", ServiceUser: "gentility", StateDirEnv: "GENTILITY_STATE_DIR", NetDebugEnv: "GENTILITY_NET_DEBUG"}
	t.Setenv(other.StateDirEnv, "/other")
	t.Setenv(p.StateDirEnv, "/network")
	if p.UserDir() != "/network" || other.UserDir() != "/other" || p.TunName != "6net0" || p.NetDebugEnv != "SIXNET_NET_DEBUG" || p.Name != "6net" || p.StateDir != "/var/lib/6net" || p.LogDir != "/var/log/6net" {
		t.Fatal("incorrect defaults")
	}
	for _, prod := range []ProductConfig{p, other} {
		c := Client{Product: prod}
		if c.store().Dir != prod.StateDir {
			t.Error("wrong state directory")
		}
		unit := supervise.Unit{Product: prod, Label: prod.Label, StateDir: prod.StateDir, LogDir: prod.LogDir, BinaryPath: "/usr/local/bin/" + prod.Name}
		text, err := supervise.RenderSystemd(unit)
		if err != nil || !strings.Contains(text, "User="+prod.ServiceUser+"\n") || !strings.Contains(text, prod.LogDir) {
			t.Fatalf("unit: %v %s", err, text)
		}
	}
	for _, tc := range []struct{ goos, path string }{
		{"linux", "etc/systemd/system/6net-connector.service"},
		{"darwin", "Library/LaunchDaemons/io.6net.connector.plist"},
	} {
		root := t.TempDir()
		path := filepath.Join(root, tc.path)
		if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, nil, 0644); err != nil {
			t.Fatal(err)
		}
		if (Service{Product: other}).checkOwner(tc.goos, root) == nil || (Service{}).checkOwner(tc.goos, root) != nil {
			t.Fatal("host ownership guard")
		}
	}
}

func TestLeaveOnlyAfterConfirmation(t *testing.T) {
	for _, result := range []string{"success", "refusal", "redirect", "malformed"} {
		t.Run(result, func(t *testing.T) {
			s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				var payload map[string]string
				if r.URL.Path != "/overlay/self/revoke" || r.Method != "POST" || json.NewDecoder(r.Body).Decode(&payload) != nil || len(payload) != 2 || payload["node_id"] != "device" || payload["credential"] != "secret" {
					t.Error("unexpected revoke request")
				}
				switch result {
				case "success":
					w.Write([]byte(`{"status":"revoked"}`))
				case "refusal":
					http.Error(w, "secret", 401)
				case "redirect":
					http.Redirect(w, r, "/unsafe", 307)
				case "malformed":
					w.Write([]byte(`{"status":"revoked"} trailing`))
				}
			}))
			defer s.Close()
			c := Client{Dir: t.TempDir()}
			if err := c.store().SaveNode(state.Node{Origin: s.URL, NodeID: "device", NodeCredential: "secret", HeadURL: "https://wrong.example"}); err != nil {
				t.Fatal(err)
			}
			if err := os.Mkdir(filepath.Join(c.Dir, state.TSNetDir), 0700); err != nil {
				t.Fatal(err)
			}
			err := c.Leave(t.Context())
			success := result == "success"
			if (err == nil) != success || c.store().HoldsMachine() == success || (err != nil && strings.Contains(err.Error(), "secret")) {
				t.Fatalf("wrong leave result %v", err)
			}
		})
	}
}

func TestLeaveInterruptedFirstJoin(t *testing.T) {
	for _, damaged := range []bool{true, false} {
		var output string
		c := Client{Dir: t.TempDir(), Log: func(format string, _ ...any) { output = format }}
		store := c.store()
		if err := store.SaveEnrollment(state.Enrollment{PreauthKey: "expired", ExpiresAt: "2000-01-01T00:00:00Z"}); err != nil {
			t.Fatal(err)
		}
		if err := os.Mkdir(filepath.Join(store.Dir, state.TSNetDir), 0700); err != nil {
			t.Fatal(err)
		}
		if damaged {
			if err := store.SaveNode(state.Node{NodeID: "existing"}); err != nil {
				t.Fatal(err)
			}
			if err := c.Leave(t.Context()); err == nil || !store.HoldsMachine() {
				t.Fatal("forgot damaged node without revocation")
			}
			continue
		}
		if err := c.Leave(t.Context()); err != nil || store.HoldsMachine() || !strings.Contains(output, "Staged enrollment removed") || !strings.Contains(output, "no exchanged node to revoke") {
			t.Fatalf("leave: %v %s", err, output)
		}
		next := fixture(t)
		next.Origin = "https://control.example"
		if err := c.Stage(next); err != nil {
			t.Fatal(err)
		}
	}
}

func TestClientRunAllowsUnattendedEmptyOriginAndRejectsMalformedOrigin(t *testing.T) {
	// An enrollment staged by unattended supervise.Install (OVERLAY_*) has no Origin.
	dir := t.TempDir()
	e := fixture(t)
	e.Origin = ""
	if err := (&state.Store{Dir: dir}).SaveEnrollment(e); err != nil {
		t.Fatal(err)
	}

	var joined bool
	deps := serve.Deps{
		Join: func(_ context.Context, env enroll.Env, _ func(context.Context) bool) (serve.Session, error) {
			joined = true
			if env.Origin != "" || env.EnrollmentID != e.EnrollmentID {
				t.Errorf("unexpected join env: %v", env)
			}
			return serve.Session{}, nil
		},
		Exchange: func(_ context.Context, env enroll.Env, store *state.Store, _ serve.Session) (state.Node, error) {
			node := state.Node{NodeID: "srv-1", NodeCredential: "cred", HeadURL: env.HeadURL, Hostname: env.Hostname, LastRevision: state.NoRevision}
			return node, store.SaveNode(node)
		},
		Attend: func(context.Context, serve.Options, serve.Attendance) error { return nil },
	}
	if err := (Client{Dir: dir, Hostname: "srv-1"}).run(t.Context(), deps); err != nil {
		t.Fatalf("Client.Run rejected unattended empty-origin enrollment: %v", err)
	}
	if !joined {
		t.Fatal("expected Client.Run to reach Join")
	}

	// A non-empty malformed Origin on disk must still be rejected as Usage before Join.
	badDir := t.TempDir()
	bad := fixture(t)
	bad.Origin = "http://attacker.example/path"
	if err := (&state.Store{Dir: badDir}).SaveEnrollment(bad); err != nil {
		t.Fatal(err)
	}
	joined = false
	err := (Client{Dir: badDir, Hostname: "srv-1"}).run(t.Context(), deps)
	if err == nil || joined {
		t.Fatalf("expected malformed non-empty origin to fail before Join: err=%v joined=%v", err, joined)
	}
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
		t.Fatalf("expected Usage exit code for malformed origin, got code=%d fatal=%v err=%v", code, fatal, err)
	}
}

// The incident, end to end: a running device whose gateway is out of reach, so
// the config channel can say nothing, and whose head then stops holding it.
// Run waits out every outage first.
func TestClientRunEndsWhenTheHeadNoLongerHoldsTheNode(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	store := &state.Store{Dir: t.TempDir()}
	head.Enroll(t, ctx, filepath.Join(store.Dir, state.TSNetDir))
	e := fixture(t)
	if err := store.SaveNode(state.Node{
		NodeID: "device", NodeCredential: "secret", HeadURL: head.URL, Hostname: "device", LastRevision: 4,
		GatewayAddr: e.GatewayAddr, GatewayPort: e.GatewayPort, CAPEM: e.GatewayCA,
	}); err != nil {
		t.Fatal(err)
	}
	identity := func() string {
		t.Helper()
		var all string
		for _, name := range []string{"node.json", filepath.Join(state.TSNetDir, "tailscaled.state")} {
			raw, err := os.ReadFile(filepath.Join(store.Dir, name))
			if err != nil {
				t.Fatal(err)
			}
			all += string(raw)
		}
		return all
	}

	joined := make(chan struct{})
	client := Client{Dir: store.Dir, Log: func(format string, _ ...any) {
		if strings.HasPrefix(format, "joined as") {
			close(joined)
		}
	}}
	done := make(chan error, 1)
	go func() { done <- client.Run(ctx) }()
	select {
	case <-joined:
	case err := <-done:
		t.Fatalf("Run = %v before it joined", err)
	}
	before := identity()

	for name, outage := range tsnodetest.Outages() {
		head.Fails(t, 2, outage)
		select {
		case err := <-done:
			t.Fatalf("%s ended Run: %v", name, err)
		default:
		}
	}
	if got, err := client.Status(); err != nil || got.State == StatusRevoked {
		t.Fatalf("status in an outage = %+v, %v", got, err)
	}

	head.Answer(tsnodetest.NodeNotFound)
	err := <-done
	if code, fatal := exitcodes.Of(err); !errors.Is(err, ErrNodeRevoked) || !fatal || code != exitcodes.EnrollRefused {
		t.Fatalf("Run = %v (exit %d, fatal %v), want ErrNodeRevoked as exit %d", err, code, fatal, exitcodes.EnrollRefused)
	}
	got, err := LoadStatus(store.Dir, time.Now())
	if err != nil || got.State != StatusRevoked || got.NodeID != "device" || !strings.Contains(RenderStatus(got), "this device was revoked") {
		t.Fatalf("status = %+v, %v", got, err)
	}
	if identity() != before {
		t.Fatal("the identity was changed")
	}
}

// A node that carries its shared ports to this machine does nothing else with
// them: it forwards no service to a socket and offers no relay. Each refusal
// is a usage error made before anything is joined, and is an embedder's as
// much as the command's, which has neither option.
func TestClientRunRefusesForwardSharesWithAForwardOrARelay(t *testing.T) {
	deps := serve.Deps{
		Join: func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			t.Error("the node was joined")
			return serve.Session{}, errors.New("joined")
		},
	}
	runner := ForwardSpec{Kind: "vmrunner", Socket: "/run/runner.sock"}
	for name, c := range map[string]Client{
		"with a forward":      {ForwardShares: true, Forward: runner},
		"with a relay port":   {ForwardShares: true, EgressPort: DefaultEgressPort},
		"with both":           {ForwardShares: true, Forward: runner, EgressPort: DefaultEgressPort},
		"and a proxy besides": {ForwardShares: true, Socks5: "127.0.0.1:1080", EgressPort: DefaultEgressPort},
	} {
		c.Dir, c.Hostname = t.TempDir(), "srv-1"
		err := c.run(t.Context(), deps)
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage ||
			!strings.Contains(err.Error(), "--forward-shares cannot be used on a node that forwards a service or offers an egress relay") {
			t.Errorf("%s: %v, want the usage error that names --forward-shares", name, err)
		}
	}

	// Each on its own is not refused here, and neither is the proxy on a node
	// that offers a relay: what the proxy may not reach is the node's own
	// address, and that is the node's refusal (tsnode.Node.DialPeer).
	for name, c := range map[string]Client{
		"shares alone":        {ForwardShares: true},
		"a forward alone":     {Forward: runner},
		"a relay alone":       {EgressPort: DefaultEgressPort},
		"a proxy and a relay": {Socks5: "127.0.0.1:1080", EgressPort: DefaultEgressPort},
	} {
		c.Dir, c.Hostname = t.TempDir(), "srv-1"
		err := c.run(t.Context(), deps)
		if err == nil || !strings.Contains(err.Error(), "not enrolled") {
			t.Errorf("%s: %v, want it to get as far as the state directory, which holds no enrolment", name, err)
		}
	}
}

// Client.LeaveWithdrawnOpen reaches the node, set and unset.
func TestClientRunBringsTheNodeUpWithLeaveWithdrawnOpenAsItWasGiven(t *testing.T) {
	stop := errors.New("far enough")
	for _, leave := range []bool{false, true} {
		dir := t.TempDir()
		if err := (&state.Store{Dir: dir}).SaveEnrollment(fixture(t)); err != nil {
			t.Fatal(err)
		}
		var got []bool
		deps := serve.Deps{
			Join: func(_ context.Context, env enroll.Env, _ func(context.Context) bool) (serve.Session, error) {
				got = append(got, env.LeaveWithdrawnOpen)
				return serve.Session{}, stop
			},
		}
		err := (Client{Dir: dir, Hostname: "srv-1", LeaveWithdrawnOpen: leave}).run(t.Context(), deps)
		if !errors.Is(err, stop) {
			t.Fatalf("the run did not reach the join: %v", err)
		}
		if len(got) != 1 || got[0] != leave {
			t.Errorf("with the option %t the node was brought up with %v", leave, got)
		}
	}
}
