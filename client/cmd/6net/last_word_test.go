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

// stoppedDaemon is a device whose daemon ran version, was advertised
// advertised, and stopped ago ago with word.
func stoppedDaemon(t *testing.T, version string, advertised *state.UpdateStatus, ago time.Duration, word state.Stopped) *state.Store {
	t.Helper()
	live(t, version, advertised)
	store := &state.Store{Dir: os.Getenv("SIXNET_STATE_DIR")}
	last, err := store.LoadStatus()
	mustDo(t, err)
	last.Name = "device.acme.6net.io"
	last.Organizations = []state.OrgStatus{{Org: "acme", Address: "fd06:6e7:0:1::a", Label: "device"}}
	mustDo(t, store.SaveStatus(last))
	word.At = time.Now().Add(-ago)
	mustDo(t, store.MarkStopped(version, word))
	return store
}

// `6net status` of a daemon that stopped and said so: the state, how long
// ago, and why, with exit 0 as every answer has. It reads the directory and
// takes nothing: the answer is the same while something else holds it, and
// the file is left as it was.
func TestStatusSaysTheDaemonStoppedAndWhy(t *testing.T) {
	noKey(t)
	for name, c := range map[string]struct {
		word       state.Stopped
		line, says string
	}{
		"asked": {
			state.Stopped{Reason: state.StoppedAsked},
			"state      stopped 3m0s ago, asked to stop\n",
			"the daemon is not running: it was told to stop.",
		},
		"failed": {
			state.Stopped{Reason: state.StoppedFailed, ExitCode: 75},
			"state      stopped 3m0s ago, failed with exit code 75\n",
			"the daemon is not running: it ended with an error, which its log gives.",
		},
	} {
		t.Run(name, func(t *testing.T) {
			store := stoppedDaemon(t, "0.3.4", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0"}, 3*time.Minute, c.word)
			path := filepath.Join(store.Dir, "status.json")
			before, err := os.ReadFile(path)
			mustDo(t, err)

			out, code := cli(t, "status")
			if code != 0 || !strings.Contains(out, c.line) || !strings.Contains(out, c.says) {
				t.Fatalf("status exited %d:\n%s", code, out)
			}
			if !strings.Contains(out, "\norganizations\n  acme  fd06:6e7:0:1::a/80  device\n") {
				t.Fatalf("status does not say what the device is in:\n%s", out)
			}
			if strings.Contains(out, "stale") || strings.Contains(out, "peers") {
				t.Fatalf("status of a stopped daemon reads as a running one's:\n%s", out)
			}
			// What the control plane last advertised is still said.
			if !strings.HasSuffix(out, "\nupdate\n  0.4.0 is available and this is 0.3.4\n"+
				"  this build cannot verify updates: install 0.4.0 the way this one was installed\n") {
				t.Fatalf("status does not end with the update:\n%s", out)
			}

			wire, code := cli(t, "status", "--json")
			var got struct {
				State      string         `json:"state"`
				Stopped    *state.Stopped `json:"stopped"`
				AgeSeconds int64          `json:"age_seconds"`
				Stale      *bool          `json:"stale"`
				Orgs       []struct {
					Org string `json:"org"`
				} `json:"organizations"`
			}
			if err := json.Unmarshal([]byte(wire), &got); err != nil || code != 0 {
				t.Fatalf("status --json exited %d: %v\n%s", code, err, wire)
			}
			if got.State != "stopped" || got.Stopped == nil || got.Stopped.Reason != c.word.Reason || got.Stopped.ExitCode != c.word.ExitCode ||
				got.AgeSeconds < 180 || got.AgeSeconds > 190 || got.Stale != nil || len(got.Orgs) != 1 {
				t.Fatalf("status --json = %s", wire)
			}
			if since := time.Since(got.Stopped.At); since < 3*time.Minute || since > 3*time.Minute+10*time.Second {
				t.Fatalf("status --json dates the stop %s ago: %s", since, wire)
			}

			// Held by another program, as it is by a command that is
			// changing the device: the same answer, and no refusal.
			mustDo(t, state.Exclusive(store.Dir, func(*state.Store) error {
				if held, code := cli(t, "status"); code != 0 || held != out {
					t.Errorf("status of a held directory exited %d:\n%s\nwant what it says of a free one:\n%s", code, held, out)
				}
				return nil
			}))
			if after, err := os.ReadFile(path); err != nil || !bytes.Equal(before, after) {
				t.Fatalf("status.json was changed by reading it: %v\n%s", err, after)
			}
		})
	}
}

// `6net update --check` on a daemon that stopped goes on from what the
// daemon last wrote down, as it does from a snapshot gone stale, and does
// not say the daemon wrote nothing.
func TestCheckReadsWhatAStoppedDaemonLastWroteDown(t *testing.T) {
	noKey(t)
	asked := state.Stopped{Reason: state.StoppedAsked}

	stoppedDaemon(t, "0.3.4", nil, time.Hour, asked)
	out, code := cli(t, "update", "--check")
	if code != 0 || out != "6net 0.3.4: the daemon is not running, and what it last wrote down advertises no update\n" {
		t.Fatalf("update --check exited %d:\n%s", code, out)
	}

	stoppedDaemon(t, "0.3.4", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0", ManifestURL: "https://releases.example/manifest.json"}, time.Hour, asked)
	out, code = cli(t, "update", "--check")
	want := "0.4.0 is available and this is 0.3.4\n" +
		"unverified: this build cannot verify updates, so this is only what the control plane says\n"
	if code != 0 || out != want {
		t.Fatalf("update --check exited %d:\n%s\nwant:\n%s", code, out, want)
	}
}
