package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

func TestNetCheckHelpAndAccessPrecedeAnyRead(t *testing.T) {
	for _, tc := range []struct {
		args     []string
		code     int
		contains string
	}{
		{[]string{"--help"}, 0, "net check"},
		{[]string{"--endpoints"}, 1, "private"},
	} {
		var out, err bytes.Buffer
		got := netCheckAs(501, tc.args, &out, &err)
		if got != tc.code || !strings.Contains(out.String()+err.String(), tc.contains) {
			t.Fatalf("got %d %s %s", got, &out, &err)
		}
	}
}

func TestNetCheckDoesNotExposePrivatePeersByDefault(t *testing.T) {
	s := &state.Store{Dir: t.TempDir()}
	if err := s.SaveStatus(state.Status{WrittenAt: time.Now(), UDPProbe: &state.UDPProbe{ObservedAt: time.Now(), UDP: true, GlobalV4: "192.0.2.1:5678"}}); err != nil {
		t.Fatal(err)
	}
	// Deliberately invalid private file: default reads must not even open it.
	if err := os.WriteFile(filepath.Join(s.Dir, "net-check.json"), []byte("not JSON: 198.51.100.7"), 0600); err != nil {
		t.Fatal(err)
	}
	var out, stderr bytes.Buffer
	if code := netCheck([]string{"--state-dir", s.Dir, "--json"}, &out, &stderr); code != 0 {
		t.Fatalf("%d: %s", code, &stderr)
	}
	if strings.Contains(out.String(), "198.51.100.7") {
		t.Fatal("private endpoint exposed")
	}
	var got networkCheck
	if err := json.Unmarshal(out.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got.Probe == nil || got.Probe.GlobalV4 != "192.0.2.1:5678" || got.Endpoints != nil {
		t.Fatalf("wrong public view: %+v", got)
	}
	// Root still sees the actual file error when explicitly requesting peers.
	out.Reset()
	if code := netCheckAs(0, []string{"--state-dir", s.Dir, "--endpoints"}, &out, &stderr); code == 0 {
		t.Fatal("invalid private snapshot succeeded")
	}
}

func TestNetCheckOldProbeDoesNotBecomeFreshAtHeartbeat(t *testing.T) {
	for _, tc := range []struct {
		probe *state.UDPProbe
		want  string
		code  int
	}{
		{nil, "unavailable", 1},
		{&state.UDPProbe{ObservedAt: time.Now().Add(-time.Hour), UDP: true}, "daemon probes again when it has traffic", 0},
		{&state.UDPProbe{}, "timestamp is invalid", 1},
		{&state.UDPProbe{ObservedAt: time.Now().Add(time.Hour)}, "timestamp is invalid", 1},
	} {
		s := &state.Store{Dir: t.TempDir()}
		if err := s.SaveStatus(state.Status{WrittenAt: time.Now(), UDPProbe: tc.probe}); err != nil {
			t.Fatal(err)
		}
		var out, stderr bytes.Buffer
		if code := netCheck([]string{"--state-dir", s.Dir}, &out, &stderr); code != tc.code || !strings.Contains(out.String(), tc.want) {
			t.Fatalf("%d %s %s", code, &out, &stderr)
		}
	}
}

func TestNetCheckTimestampDoesNotInventAnAge(t *testing.T) {
	now := time.Date(2026, 11, 14, 9, 0, 0, 0, time.UTC)
	for _, tc := range []struct {
		at   time.Time
		want string
	}{
		{time.Time{}, "timestamp unavailable"},
		{now.Add(time.Second), "2026-11-14T09:00:01Z (invalid future timestamp)"},
		{now.Add(-12 * time.Second), "2026-11-14T08:59:48Z (12s ago)"},
	} {
		if got := checkTime(tc.at, now); got != tc.want {
			t.Fatalf("got %q, want %q", got, tc.want)
		}
	}
}

func TestStaleCheckBoundaries(t *testing.T) {
	now := time.Date(2026, 11, 14, 9, 0, 0, 0, time.UTC)
	for _, tc := range []struct {
		name  string
		at    time.Time
		stale bool
	}{
		{"zero", time.Time{}, true},
		{"future", now.Add(time.Nanosecond), true},
		{"now", now, false},
		{"before cutoff", now.Add(-90*time.Second + time.Nanosecond), false},
		{"at cutoff", now.Add(-90 * time.Second), true},
		{"after cutoff", now.Add(-90*time.Second - time.Nanosecond), true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := staleCheck(tc.at, now); got != tc.stale {
				t.Fatalf("got %v, want %v", got, tc.stale)
			}
		})
	}
}

func TestNetCheckStaleWriterFailsEvenWithRecentProbe(t *testing.T) {
	s := &state.Store{Dir: t.TempDir()}
	if err := s.SaveStatus(state.Status{WrittenAt: time.Now().Add(-time.Hour), UDPProbe: &state.UDPProbe{ObservedAt: time.Now()}}); err != nil {
		t.Fatal(err)
	}
	var out, stderr bytes.Buffer
	if code := netCheck([]string{"--state-dir", s.Dir}, &out, &stderr); code != 1 || !strings.Contains(out.String(), "Check that the Connector daemon is running") {
		t.Fatalf("%d %s %s", code, &out, &stderr)
	}
}

// A daemon that stopped observes nothing, however lately it last wrote:
// `net check` says that it is not running and fails at once, as it does on
// a status nobody is refreshing, and does not wait for the status to be 90
// seconds old. It does not say to check that the daemon runs, which its own
// word has answered, nor to update a daemon that had made no probe and
// seen no peer when it stopped.
func TestNetCheckOfAStoppedDaemonIsStale(t *testing.T) {
	now := time.Now().UTC()
	s := &state.Store{Dir: t.TempDir()}
	if err := s.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred"}); err != nil {
		t.Fatal(err)
	}
	if err := s.SaveStatus(state.Status{WrittenAt: now.Add(-5 * time.Second), Revision: 1, PeerPaths: []state.PeerPath{},
		UDPProbe: &state.UDPProbe{ObservedAt: now.Add(-10 * time.Second), UDP: true, IPv4: true}}); err != nil {
		t.Fatal(err)
	}
	var out, stderr bytes.Buffer
	if code := netCheck([]string{"--state-dir", s.Dir}, &out, &stderr); code != 0 || strings.Contains(out.String(), "Check that the Connector daemon is running") {
		t.Fatalf("while the daemon runs, net check = %d:\n%s%s", code, out.String(), stderr.String())
	}
	if err := s.MarkStopped("0.3.5", state.Stopped{At: now, Reason: state.StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	const notRunning = "The Connector daemon is not running: it said it stopped."
	if code := netCheck([]string{"--state-dir", s.Dir}, &out, &stderr); code != 1 || !strings.Contains(out.String(), notRunning) ||
		strings.Contains(out.String(), "Check that the Connector daemon is running") || !strings.Contains(out.String(), "UDP: a STUN round trip completed.") {
		t.Fatalf("of a daemon that stopped, net check = %d:\n%s%s", code, out.String(), stderr.String())
	}
	out.Reset()
	if code := netCheck([]string{"--state-dir", s.Dir, "--json"}, &out, &stderr); code != 1 || !strings.Contains(out.String(), `"stale":true`) {
		t.Fatalf("of a daemon that stopped, net check --json = %d:\n%s%s", code, out.String(), stderr.String())
	}

	// The word alone, of a daemon that ended before it observed anything:
	// no observation, and none invented from a file with no instant.
	alone := &state.Store{Dir: t.TempDir()}
	if err := alone.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred"}); err != nil {
		t.Fatal(err)
	}
	if err := alone.MarkStopped("0.3.5", state.Stopped{At: now, Reason: state.StoppedFailed, ExitCode: 2}); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	code := netCheck([]string{"--state-dir", alone.Dir}, &out, &stderr)
	for _, want := range []string{notRunning, "UDP probe unavailable: the daemon had made none when it stopped.", "Peer paths unavailable: the daemon had observed none when it stopped."} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("of a daemon that ended before any status, net check does not say %q:\n%s", want, out.String())
		}
	}
	for _, wrong := range []string{"Update the Connector daemon", "Check that the Connector daemon is running", "wait for its first probe"} {
		if strings.Contains(out.String(), wrong) {
			t.Errorf("of a daemon that ended before any status, net check says %q:\n%s", wrong, out.String())
		}
	}
	if code != 1 {
		t.Errorf("of a daemon that ended before any status, net check = %d, want 1:\n%s%s", code, out.String(), stderr.String())
	}
	// A daemon that runs and has made no probe yet is still told what it
	// was: the advice is the stopped daemon's alone to lose.
	running := &state.Store{Dir: t.TempDir()}
	if err := running.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred"}); err != nil {
		t.Fatal(err)
	}
	if err := running.SaveStatus(state.Status{WrittenAt: now.Add(-5 * time.Second), Revision: 1}); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	netCheck([]string{"--state-dir", running.Dir}, &out, &stderr)
	for _, want := range []string{"UDP probe unavailable. Update the Connector daemon, or wait for its first probe.", "Peer paths unavailable. Update the Connector daemon."} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("of a daemon that runs and has observed nothing, net check does not say %q:\n%s", want, out.String())
		}
	}
	if strings.Contains(out.String(), notRunning) {
		t.Errorf("of a daemon that runs, net check says it is not running:\n%s", out.String())
	}
}
