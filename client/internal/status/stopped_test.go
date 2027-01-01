package status

import (
	"encoding/json"
	"errors"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

func stoppedAsked() Snapshot {
	s := joined()
	s.State, s.Age, s.Name, s.Revision = Stopped, 3*time.Hour, "cedar.morgan.acme.6net.io", 7
	s.Stopped = &state.Stopped{At: now().Add(-3 * time.Hour), Reason: state.StoppedAsked}
	s.Organizations = []state.OrgStatus{
		{Org: "acme", Address: "fd06:6e7:0:1::a", Label: "n1"},
		{Org: "widgets", Address: "fd06:6e7:0:2::a", Label: "n1"},
	}
	return s
}

func stoppedFailed() Snapshot {
	s := stoppedAsked()
	s.Age = 42 * time.Second
	s.Stopped = &state.Stopped{At: now().Add(-42 * time.Second), Reason: state.StoppedFailed, ExitCode: 75}
	s.SignInExpired = []state.ExpiredSignIn{{Org: "northwind", Since: time.Date(2026, 9, 1, 8, 15, 0, 0, time.UTC)}}
	return s
}

// A daemon that ended before it had applied a document: the word is all
// there is.
func stoppedNoSnapshot() Snapshot {
	s := joined()
	s.State, s.Age, s.Revision = Stopped, 5*time.Second, state.NoRevision
	s.Stopped = &state.Stopped{At: now().Add(-5 * time.Second), Reason: state.StoppedFailed, ExitCode: 2}
	return s
}

func stoppedPartial() Snapshot {
	s := stoppedAsked()
	s.Partial, s.NodeID, s.Hostname, s.HeadURL = true, "", "", ""
	return s
}

// daemonRan is a state directory whose daemon wrote a snapshot at wrote.
func daemonRan(t *testing.T, wrote time.Time) *state.Store {
	t.Helper()
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred", Hostname: "relay-1", LastRevision: 9}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveStatus(state.Status{
		WrittenAt: wrote, Revision: 7, Connector: "0.1.0", Name: "cedar.morgan.acme.6net.io",
		UnheardSince: wrote.Add(-time.Hour), Relayed: true, Endpoint: "lhr", Interface: "6net0",
		Addresses: []string{"fd06:6e7:0:1::a"},
		Organizations: []state.OrgStatus{
			{Org: "acme", Address: "fd06:6e7:0:1::a", Label: "n1", SignInExpiresAt: now().Add(-time.Minute)},
			{Org: "widgets", Address: "fd06:6e7:0:2::a", Label: "n1"},
		},
		SignInExpired: []state.ExpiredSignIn{{Org: "northwind", Since: now().Add(-24 * time.Hour)}},
		Services:      []state.ServiceStatus{{Kind: "ssh", Org: "acme", Port: 22, State: "approved"}},
		PeerPaths:     []state.PeerPath{{Address: "fd06:6e7:0:1::b", Path: "direct"}},
		Egress:        &state.EgressStatus{Org: "acme", Via: "fd06:6e7:0:1::c", Port: 3128},
		Update:        &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.1.0", ManifestURL: "https://releases.6net.io/v0.4.0/manifest.json"},
	}); err != nil {
		t.Fatal(err)
	}
	return store
}

// A daemon that stopped and said so is not live and never stale: the state
// is the word's, the age is how long ago it stopped, and what is left of the
// snapshot is what the device is in, not what a running daemon observes.
func TestLoadSaysTheDaemonStopped(t *testing.T) {
	for name, word := range map[string]state.Stopped{
		"asked":  {At: now().Add(-3 * time.Hour), Reason: state.StoppedAsked},
		"failed": {At: now().Add(-3 * time.Hour), Reason: state.StoppedFailed, ExitCode: 75},
	} {
		t.Run(name, func(t *testing.T) {
			store := daemonRan(t, now().Add(-3*time.Hour-20*time.Second))
			ran, err := Load(store, now())
			if err != nil || ran.State != Live || !ran.Stale {
				t.Fatalf("before the word, Load = %+v, %v; want a live snapshot gone stale", ran, err)
			}
			if err := store.MarkStopped("0.1.0", word); err != nil {
				t.Fatal(err)
			}

			// The age is the time since the daemon stopped, which is not
			// when it last wrote a snapshot: that was twenty seconds before.
			got, err := Load(store, now())
			if err != nil || got.State != Stopped || got.Stale || got.Age != 3*time.Hour {
				t.Fatalf("Load = %+v, %v; want stopped three hours ago, and not stale", got, err)
			}
			if got.Stopped == nil || *got.Stopped != word {
				t.Fatalf("the word = %+v, want %+v", got.Stopped, word)
			}
			if got.NodeID != "node-1" || got.Revision != 7 || got.Name != "cedar.morgan.acme.6net.io" {
				t.Fatalf("Load = %+v, want the identity, the last document and the name", got)
			}
			if !reflect.DeepEqual(got.Organizations, ran.Organizations) || len(got.Organizations) != 2 {
				t.Fatalf("organizations = %+v, want the two the device is in", got.Organizations)
			}
			if !reflect.DeepEqual(got.SignInExpired, ran.SignInExpired) || len(got.SignInExpired) != 2 {
				t.Fatalf("sign-ins lapsed = %+v, want the two the running daemon's file gave: %+v", got.SignInExpired, ran.SignInExpired)
			}
			if !reflect.DeepEqual(got.Update, ran.Update) || got.Update == nil {
				t.Fatalf("update = %+v, want what the control plane last advertised", got.Update)
			}
			if got.Unheard != 0 || got.Relayed || got.Endpoint != "" || got.Interface != "" ||
				got.PeerPaths != nil || len(got.Services) != 0 || got.Egress != nil || got.PathsIncomplete {
				t.Fatalf("Load = %+v, want nothing a running daemon observes", got)
			}

			// However long ago: no daemon is meant to be refreshing it.
			if late, err := Load(store, now().Add(30*24*time.Hour)); err != nil || late.State != Stopped || late.Stale {
				t.Fatalf("Load a month on = %+v, %v", late, err)
			}

			// The word was the daemon's to write and is nobody's to change
			// through what Load hands out.
			got.Stopped.ExitCode = 99
			if again, err := Load(store, now()); err != nil || *again.Stopped != word {
				t.Fatalf("Load again = %+v, %v", again.Stopped, err)
			}

			denying(t, true, false)
			if got, err := Load(store, now()); err != nil || got.State != Stopped || !got.Partial || *got.Stopped != word {
				t.Fatalf("Load without sudo = %+v, %v", got, err)
			}
		})
	}
}

// A daemon that ends without a word (a crash, a kill, a power cut) leaves
// its last snapshot: live until it is StaleAfter old, and stale from then.
// Nothing reads that as stopped.
func TestADaemonThatEndedWithoutAWordIsLiveAndThenStale(t *testing.T) {
	store := daemonRan(t, now())
	for _, c := range []struct {
		after time.Duration
		stale bool
	}{
		{0, false},
		{StaleAfter - time.Second, false},
		{StaleAfter, true},
		{24 * time.Hour, true},
	} {
		got, err := Load(store, now().Add(c.after))
		if err != nil || got.State != Live || got.Stale != c.stale || got.Stopped != nil {
			t.Errorf("%s after its last write, Load = %s stale=%t stopped=%+v, %v; want live, stale=%t",
				c.after, got.State, got.Stale, got.Stopped, err, c.stale)
		}
	}
}

// The word of a daemon that waited for a place, and the word that is all
// there is.
func TestLoadSaysADaemonWithNoPlaceOrNoDocumentStopped(t *testing.T) {
	store := daemonRan(t, now().Add(-time.Hour))
	if err := store.MarkNoPlace(now().Add(-time.Minute), "0.1.0"); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkStopped("0.1.0", state.Stopped{At: now().Add(-30 * time.Second), Reason: state.StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	got, err := Load(store, now())
	if err != nil || got.State != Stopped || got.Stale || got.Age != 30*time.Second || len(got.Organizations) != 0 ||
		got.Name != "cedar.morgan.acme.6net.io" || got.Revision != 7 {
		t.Fatalf("Load = %+v, %v", got, err)
	}
	if len(got.SignInExpired) != 2 {
		t.Fatalf("sign-ins lapsed = %+v, want acme's, which passed, and northwind's", got.SignInExpired)
	}
	// A start takes the word out, and the device has no place again by the
	// file, which that daemon will write over.
	if err := store.ClearStopped(); err != nil {
		t.Fatal(err)
	}
	if got, err := Load(store, now()); err != nil || got.State != NoPlace || got.Stopped != nil {
		t.Fatalf("Load after a start = %+v, %v", got, err)
	}

	bare := &state.Store{Dir: t.TempDir()}
	if err := bare.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred", LastRevision: 4}); err != nil {
		t.Fatal(err)
	}
	if err := bare.MarkStopped("0.1.0", state.Stopped{At: now().Add(-5 * time.Second), Reason: state.StoppedFailed, ExitCode: 2}); err != nil {
		t.Fatal(err)
	}
	// The word alone names no document, and the identity's cursor says the
	// device has applied four: one start that failed does not make that
	// none.
	got, err = Load(bare, now())
	if err != nil || got.State != Stopped || got.Revision != 4 || got.Age != 5*time.Second || got.Stopped.ExitCode != 2 {
		t.Fatalf("Load = %+v, %v; want stopped, at the revision the identity holds", got, err)
	}
	if said := Render(got); !strings.Contains(said, "revision 4") || strings.Contains(said, "no document applied yet") {
		t.Errorf("status of a device that has applied documents, after a start that failed:\n%s", said)
	}
	if err := bare.ClearStopped(); err != nil {
		t.Fatal(err)
	}
	if got, err := Load(bare, now()); err != nil || got.State != Joined || got.Revision != 4 {
		t.Fatalf("Load after a start = %+v, %v; want joined, as before the daemon had written anything", got, err)
	}
}

// Revoked is the stronger word, whatever else the file carries.
func TestRevokedIsReadBeforeTheLastWord(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred"}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveStatus(state.Status{
		WrittenAt: now().Add(-time.Hour), Revision: 7, State: state.StateRevoked,
		Stopped: &state.Stopped{At: now().Add(-time.Minute), Reason: state.StoppedAsked},
	}); err != nil {
		t.Fatal(err)
	}
	if got, err := Load(store, now()); err != nil || got.State != Revoked || got.Stopped != nil {
		t.Fatalf("Load = %+v, %v; want revoked", got, err)
	}
}

// `status --json` for a daemon that stopped: one new value of state, one new
// object, and the age in seconds. It reads back as it was printed.
func TestSnapshotJSONSaysTheDaemonStopped(t *testing.T) {
	for _, c := range []struct {
		snapshot Snapshot
		word     string
		age      string
	}{
		{stoppedAsked(), `{"at":"2026-09-06T08:30:00Z","reason":"asked","exit_code":0}`, "10800"},
		{stoppedFailed(), `{"at":"2026-09-06T11:29:18Z","reason":"failed","exit_code":75}`, "42"},
	} {
		wire, err := json.Marshal(c.snapshot)
		if err != nil {
			t.Fatal(err)
		}
		var fields map[string]json.RawMessage
		if err := json.Unmarshal(wire, &fields); err != nil {
			t.Fatal(err)
		}
		if string(fields["state"]) != `"stopped"` || string(fields["stopped"]) != c.word || string(fields["age_seconds"]) != c.age {
			t.Fatalf("status --json = %s", wire)
		}
		if _, stale := fields["stale"]; stale {
			t.Fatalf("status --json says stale: %s", wire)
		}
		var back Snapshot
		if err := json.Unmarshal(wire, &back); err != nil || !reflect.DeepEqual(back, c.snapshot) {
			t.Fatalf("read back = %+v, %v; want %+v", back, err, c.snapshot)
		}
	}
	// And absent from every other state.
	for _, s := range []Snapshot{live(), stale(), joined(), noPlace(), revoked(), enrolled()} {
		wire, err := json.Marshal(s)
		if err != nil || strings.Contains(string(wire), "stopped") {
			t.Fatalf("status --json of %s = %s, %v", s.State, wire, err)
		}
	}
}

// What is said of the word is this connector's own: a reason it does not
// know is a later daemon's, read as an error's, and nothing of it is printed.
func TestRenderDoesNotPrintAReasonItDoesNotKnow(t *testing.T) {
	s := stoppedAsked()
	s.Stopped = &state.Stopped{At: now().Add(-3 * time.Hour), Reason: "restart\x1b[2J\nstate      live", ExitCode: 70}
	got := Render(s)
	if strings.Contains(got, "restart") || strings.Contains(got, "\x1b") || strings.Count(got, "state  ") != 1 {
		t.Fatalf("Render printed the file's word:\n%q", got)
	}
	if !strings.Contains(got, "stopped 3h0m0s ago, failed with exit code 70") ||
		!strings.Contains(got, "it ended with an error, which its log gives") {
		t.Fatalf("Render = \n%s", got)
	}
}

// Status says that the daemon takes no enrollments while a daemon runs, and not
// of one that stopped, was revoked or was killed. Where the daemon wrote nothing of
// them there is no such key.
func TestEnrollmentsAreSaidOfARunningDaemonAlone(t *testing.T) {
	none := &state.EnrollmentsStatus{Reason: state.EnrollmentsNotAnnounced}
	// An install that replaces what a daemon that took none had written.
	install := func(s *state.Store) error {
		dir, err := os.Open(s.Dir)
		if err != nil {
			return err
		}
		defer dir.Close()
		return errors.Join(s.SaveStatus(state.Status{WrittenAt: now(), Revision: 7, Enrollments: none}),
			state.Opened(dir, s.Dir).UpdateAnew(state.UpdateStatus{ManifestURL: "https://releases.example/manifest.json"}))
	}
	for name, tc := range map[string]struct {
		write func(*state.Store) error
		state State
		said  bool
	}{
		"live": {func(s *state.Store) error {
			return s.SaveStatus(state.Status{WrittenAt: now(), Revision: 7, Enrollments: none})
		}, Live, true},
		"live, and it takes them": {func(s *state.Store) error {
			return s.SaveStatus(state.Status{WrittenAt: now(), Revision: 7})
		}, Live, false},
		"no place":                    {func(s *state.Store) error { return s.MarkWaiting(now(), "0.1.0", none) }, NoPlace, true},
		"no place, and it takes them": {func(s *state.Store) error { return s.MarkNoPlace(now(), "0.1.0") }, NoPlace, false},
		"stopped": {func(s *state.Store) error {
			return errors.Join(s.SaveStatus(state.Status{WrittenAt: now(), Revision: 7, Enrollments: none}),
				s.MarkStopped("0.1.0", state.Stopped{At: now(), Reason: state.StoppedAsked}))
		}, Stopped, false},
		"killed": {func(s *state.Store) error {
			return s.SaveStatus(state.Status{WrittenAt: now().Add(-StaleAfter), Revision: 7, Enrollments: none})
		}, Live, false},
		"killed, with no place": {func(s *state.Store) error {
			return s.MarkWaiting(now().Add(-StaleAfter), "0.1.0", none)
		}, NoPlace, false},
		"revoked": {func(s *state.Store) error {
			return errors.Join(s.SaveStatus(state.Status{WrittenAt: now(), Revision: 7, Enrollments: none}), s.MarkRevoked(now(), "0.1.0"))
		}, Revoked, false},
		"installed": {install, Joined, false},
		"installed, and no place": {func(s *state.Store) error {
			return errors.Join(install(s), s.ClearStopped(), s.MarkWaiting(now(), "0.1.0", none))
		}, NoPlace, true},
		"installed, and stopped": {func(s *state.Store) error {
			return errors.Join(install(s), s.MarkStopped("0.1.0", state.Stopped{At: now(), Reason: state.StoppedAsked}))
		}, Stopped, false},
	} {
		t.Run(name, func(t *testing.T) {
			store := &state.Store{Dir: t.TempDir()}
			if err := store.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred"}); err != nil {
				t.Fatal(err)
			}
			if err := tc.write(store); err != nil {
				t.Fatal(err)
			}
			got, err := Load(store, now())
			if err != nil || got.State != tc.state {
				t.Fatalf("Load = %+v, %v", got, err)
			}
			if last, err := store.LoadStatus(); err != nil && got.State != Joined || (got.State == Stopped || got.State == Revoked) && last.Enrollments != nil {
				t.Errorf("status.json says %+v of enrollments, %v", last.Enrollments, err)
			}
			wire, err := json.Marshal(got)
			if err != nil {
				t.Fatal(err)
			}
			if said := strings.Contains(string(wire), `"enrollments":{"taken":false,"reason":"not_announced"}`); said != tc.said {
				t.Errorf("status --json says it: %t, want %t: %s", said, tc.said, wire)
			}
			if there := strings.Contains(string(wire), `"enrollments"`); there != tc.said {
				t.Errorf("status --json has the key: %t, want %t: %s", there, tc.said, wire)
			}
			// What a person can put right is said to them, and this is not that.
			if strings.Contains(Render(got), "attach.json") {
				t.Errorf("the block names a file that is not in the way:\n%s", Render(got))
			}
		})
	}
}
