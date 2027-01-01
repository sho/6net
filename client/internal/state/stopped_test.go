package state

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

// running is a snapshot as a daemon with a place writes one, with everything
// in it that a reader of the file counts.
func running(at time.Time) Status {
	return Status{
		WrittenAt: at, Revision: 7, Connector: "0.3.4", Name: "cedar.acme.6net.io",
		UnheardSince: at.Add(-time.Minute),
		Addresses:    []string{"fd06:6e7:0:1::a", "fd06:6e7:0:2::a"},
		Interface:    "6net0",
		Organizations: []OrgStatus{
			{Org: "acme", Address: "fd06:6e7:0:1::a", Label: "cedar", SignInExpiresAt: at.Add(time.Hour)},
			{Org: "widgets", Address: "fd06:6e7:0:2::a", Label: "cedar"},
		},
		SignInExpired:  []ExpiredSignIn{{Org: "northwind", Since: at.Add(-time.Hour)}},
		Services:       []ServiceStatus{{Kind: "ssh", Org: "acme", Port: 22, State: "approved"}},
		PeerPaths:      []PeerPath{{Address: "fd06:6e7:0:1::b", Path: "direct"}},
		Egress:         &EgressStatus{Org: "acme", Via: "fd06:6e7:0:1::c", Port: 3128},
		AdvertisedPort: 3128,
		Update:         &UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0", ManifestURL: "https://releases.example/manifest.json"},
	}
}

func joinedStore(t *testing.T) *Store {
	t.Helper()
	store := &Store{Dir: t.TempDir()}
	if err := store.SaveNode(Node{NodeID: "node-1", NodeCredential: "cred"}); err != nil {
		t.Fatal(err)
	}
	return store
}

// onDisk is status.json as it is written, key by key.
func onDisk(t *testing.T, store *Store) map[string]json.RawMessage {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(store.Dir, statusFile))
	if err != nil {
		t.Fatal(err)
	}
	var keys map[string]json.RawMessage
	if err := json.Unmarshal(data, &keys); err != nil {
		t.Fatal(err)
	}
	return keys
}

// The last word is added to the snapshot the daemon last wrote, and that
// snapshot is otherwise what it was: every key of the file but stopped is
// byte for byte the one before, when it was written and by which connector
// included. So a reader that does not know the word reads the file as it
// did, and so does the count of organizations `leave` makes from it.
func TestTheLastWordIsAddedToTheSnapshotAndChangesNothingElseInIt(t *testing.T) {
	wrote := time.Now().UTC().Truncate(time.Second).Add(-10 * time.Second)
	ended := wrote.Add(10 * time.Second)
	for name, word := range map[string]Stopped{
		"asked":  {At: ended, Reason: StoppedAsked},
		"failed": {At: ended, Reason: StoppedFailed, ExitCode: 75},
	} {
		t.Run(name, func(t *testing.T) {
			store := joinedStore(t)
			if err := store.SaveStatus(running(wrote)); err != nil {
				t.Fatal(err)
			}
			before := onDisk(t, store)
			was, err := store.LoadStatus()
			if err != nil {
				t.Fatal(err)
			}
			if _, has := before["stopped"]; has {
				t.Fatal("a running daemon's snapshot carries a last word")
			}

			// Another connector than the one that wrote the snapshot: a
			// `6net serve` that could not start. The snapshot's stays.
			if err := store.MarkStopped("0.3.5", word); err != nil {
				t.Fatal(err)
			}
			after := onDisk(t, store)
			for key, value := range before {
				if !bytes.Equal(after[key], value) {
					t.Errorf("%s was %s and is %s; the last word changes nothing of the snapshot", key, value, after[key])
				}
			}
			for key := range after {
				if _, had := before[key]; !had && key != "stopped" {
					t.Errorf("the last word added %s", key)
				}
			}
			want, _ := json.Marshal(word)
			if !bytes.Equal(after["stopped"], want) {
				t.Fatalf("stopped = %s, want %s", after["stopped"], want)
			}

			got, err := store.LoadStatus()
			if err != nil {
				t.Fatal(err)
			}
			if got.Stopped == nil || *got.Stopped != word || !got.WrittenAt.Equal(wrote) || got.Connector != "0.3.4" {
				t.Fatalf("status = %+v, want the word, and the snapshot dated and signed as it was", got)
			}
			if got.State != "" {
				t.Fatalf("the file's state = %q, want it left empty as a daemon with a place wrote it", got.State)
			}
			if !reflect.DeepEqual(got.Holders(), was.Holders()) || len(got.Holders()) != 3 {
				t.Fatalf("Holders = %v, was %v; want the three it named", got.Holders(), was.Holders())
			}
			if !reflect.DeepEqual(got.Organizations, was.Organizations) {
				t.Fatalf("organizations = %+v, was %+v", got.Organizations, was.Organizations)
			}

			// A later word replaces the one before it and nothing else.
			later := Stopped{At: ended.Add(time.Minute), Reason: StoppedFailed, ExitCode: 2}
			if err := store.MarkStopped("0.3.5", later); err != nil {
				t.Fatal(err)
			}
			again := onDisk(t, store)
			for key, value := range before {
				if !bytes.Equal(again[key], value) {
					t.Errorf("after a second word, %s was %s and is %s", key, value, again[key])
				}
			}
			if got, err := store.LoadStatus(); err != nil || *got.Stopped != later {
				t.Fatalf("the word = %+v, %v; want the later one", got.Stopped, err)
			}
		})
	}
}

// The word as it is written: an object of three keys, and absent from
// everything else.
func TestTheLastWordOnTheWire(t *testing.T) {
	at := time.Date(2026, 12, 29, 10, 0, 0, 0, time.UTC)
	for word, want := range map[Stopped]string{
		{At: at, Reason: StoppedAsked}:                 `{"at":"2026-12-29T10:00:00Z","reason":"asked","exit_code":0}`,
		{At: at, Reason: StoppedFailed, ExitCode: 1}:   `{"at":"2026-12-29T10:00:00Z","reason":"failed","exit_code":1}`,
		{At: at, Reason: StoppedFailed, ExitCode: 75}:  `{"at":"2026-12-29T10:00:00Z","reason":"failed","exit_code":75}`,
		{At: at, Reason: StoppedFailed, ExitCode: 255}: `{"at":"2026-12-29T10:00:00Z","reason":"failed","exit_code":255}`,
	} {
		got, err := json.Marshal(word)
		if err != nil || string(got) != want {
			t.Errorf("%+v = %s, %v; want %s", word, got, err, want)
		}
	}
	plain, err := json.Marshal(running(time.Now()))
	if err != nil || strings.Contains(string(plain), "stopped") {
		t.Fatalf("a snapshot with no last word = %s, %v", plain, err)
	}
}

// A daemon that waited for a place and stopped: the file still says the
// device has none, and which organizations it was last in.
func TestTheLastWordOfADaemonThatWaitedForAPlace(t *testing.T) {
	store := joinedStore(t)
	now := time.Now().UTC().Truncate(time.Second)
	if err := store.SaveStatus(running(now.Add(-time.Minute))); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkNoPlace(now.Add(-30*time.Second), "0.3.5"); err != nil {
		t.Fatal(err)
	}
	was, err := store.LoadStatus()
	if err != nil {
		t.Fatal(err)
	}
	if err := store.MarkStopped("0.3.5", Stopped{At: now, Reason: StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	got, err := store.LoadStatus()
	if err != nil {
		t.Fatal(err)
	}
	if got.State != StateNoPlace || got.Stopped == nil || !reflect.DeepEqual(got.Had, was.Had) || len(got.Had) == 0 {
		t.Fatalf("status = %+v, want no place, the organizations it had, and the word", got)
	}
	if !reflect.DeepEqual(got.Holders(), was.Holders()) || len(got.Holders()) != 3 {
		t.Fatalf("Holders = %v, was %v", got.Holders(), was.Holders())
	}

	// The daemon that starts takes the word out, and the device still has no
	// place by the file until that daemon says otherwise.
	if err := store.ClearStopped(); err != nil {
		t.Fatal(err)
	}
	got, err = store.LoadStatus()
	if err != nil || got.State != StateNoPlace || got.Stopped != nil || !reflect.DeepEqual(got.Had, was.Had) {
		t.Fatalf("status = %+v, %v; want the mark of no place as it was, without the word", got, err)
	}
}

// With no snapshot to add it to, the word is all that is written, and with
// one that cannot be read it replaces it: a daemon that ended says so
// whatever it finds. The file then has no instant of a snapshot, which is
// how a reader from before the word is told there is none.
func TestTheLastWordWithNoSnapshotToAddItTo(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	for name, before := range map[string]func(*testing.T, *Store){
		"nothing written": func(*testing.T, *Store) {},
		"not a snapshot": func(t *testing.T, store *Store) {
			if err := os.WriteFile(filepath.Join(store.Dir, statusFile), []byte("{not json"), 0o644); err != nil {
				t.Fatal(err)
			}
		},
		"a snapshot with no instant": func(t *testing.T, store *Store) {
			if err := os.WriteFile(filepath.Join(store.Dir, statusFile), []byte(`{"revision":4}`), 0o644); err != nil {
				t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			store := joinedStore(t)
			before(t, store)
			word := Stopped{At: now, Reason: StoppedFailed, ExitCode: 2}
			if err := store.MarkStopped("0.3.5", word); err != nil {
				t.Fatal(err)
			}
			got, err := store.LoadStatus()
			if err != nil || got.Stopped == nil || *got.Stopped != word || got.Revision != NoRevision ||
				got.State != "" || !got.WrittenAt.IsZero() || got.Connector != "0.3.5" || len(got.Organizations) != 0 {
				t.Fatalf("status = %+v, %v; want the word alone", got, err)
			}
			if raw := onDisk(t, store); string(raw["written_at"]) != `"0001-01-01T00:00:00Z"` {
				t.Fatalf("written_at = %s, want no instant", raw["written_at"])
			}
			// A later word, of a start that failed again.
			word.At, word.ExitCode = now.Add(time.Minute), 75
			if err := store.MarkStopped("0.3.5", word); err != nil {
				t.Fatal(err)
			}
			if got, err := store.LoadStatus(); err != nil || *got.Stopped != word || !got.WrittenAt.IsZero() {
				t.Fatalf("status = %+v, %v; want the later word alone", got, err)
			}

			// And a daemon that starts leaves nothing of it.
			if err := store.ClearStopped(); err != nil {
				t.Fatal(err)
			}
			if _, err := store.LoadStatus(); !IsNoStatus(err) {
				t.Fatalf("LoadStatus after the word was taken out = %v, want no status", err)
			}
			if _, err := os.Lstat(filepath.Join(store.Dir, statusFile)); !os.IsNotExist(err) {
				t.Fatalf("status.json: %v, want it gone", err)
			}
		})
	}
}

// A file with no instant and no word is still no status, as it always was.
func TestAFileWithNoInstantAndNoWordIsNoStatus(t *testing.T) {
	store := joinedStore(t)
	for _, raw := range []string{`{}`, `{"revision":4}`, `{"written_at":"0001-01-01T00:00:00Z","revision":4,"stopped":null}`} {
		if err := os.WriteFile(filepath.Join(store.Dir, statusFile), []byte(raw), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := store.LoadStatus(); !IsNoStatus(err) {
			t.Errorf("LoadStatus of %s = %v, want no status", raw, err)
		}
	}
}

// A device that was revoked keeps that word. It says more, and the daemon
// that wrote it has ended too.
func TestTheLastWordDoesNotReplaceRevoked(t *testing.T) {
	store := joinedStore(t)
	now := time.Now().UTC().Truncate(time.Second)
	if err := store.SaveStatus(running(now.Add(-time.Minute))); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkRevoked(now.Add(-time.Second), "0.3.5"); err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadFile(filepath.Join(store.Dir, statusFile))
	if err != nil {
		t.Fatal(err)
	}
	for _, word := range []Stopped{{At: now, Reason: StoppedAsked}, {At: now, Reason: StoppedFailed, ExitCode: 3}} {
		if err := store.MarkStopped("0.3.5", word); err != nil {
			t.Fatal(err)
		}
		after, err := os.ReadFile(filepath.Join(store.Dir, statusFile))
		if err != nil || !bytes.Equal(before, after) {
			t.Fatalf("status.json = %s, %v; want it left as %s", after, err, before)
		}
	}
	if err := store.ClearStopped(); err != nil {
		t.Fatal(err)
	}
	after, err := os.ReadFile(filepath.Join(store.Dir, statusFile))
	if err != nil || !bytes.Equal(before, after) {
		t.Fatalf("status.json after a start = %s, %v; want it left as %s", after, err, before)
	}
}

// Without an identity nothing is written, as nothing is of a revocation: a
// first join that ended before its exchange has no node.json, and the word
// would outlive it and be read as the next enrollment's.
func TestTheLastWordNeedsAnIdentity(t *testing.T) {
	store := &Store{Dir: t.TempDir()}
	if err := store.MarkStopped("0.3.5", Stopped{At: time.Now(), Reason: StoppedFailed, ExitCode: 4}); err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(store.Dir)
	if err != nil || len(entries) != 0 {
		t.Fatalf("the directory holds %v, %v; want nothing written", entries, err)
	}
}

// A daemon that starts takes the word out and nothing else: what is left is
// the snapshot the daemon before it last wrote, byte for byte. A file with
// no word is not written at all.
func TestAStartTakesTheLastWordOutAndNothingElse(t *testing.T) {
	store := joinedStore(t)
	now := time.Now().UTC().Truncate(time.Second)
	if err := store.SaveStatus(running(now.Add(-time.Minute))); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(store.Dir, statusFile)
	ran, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}

	// No word: the file is left alone, the same file.
	before, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.ClearStopped(); err != nil {
		t.Fatal(err)
	}
	if after, err := os.Stat(path); err != nil || !os.SameFile(before, after) {
		t.Fatalf("a snapshot with no last word was written again: %v", err)
	}

	if err := store.MarkStopped("0.3.5", Stopped{At: now, Reason: StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	if marked, err := os.ReadFile(path); err != nil || bytes.Equal(marked, ran) {
		t.Fatalf("the word was not written: %v", err)
	}
	if err := store.ClearStopped(); err != nil {
		t.Fatal(err)
	}
	if cleared, err := os.ReadFile(path); err != nil || !bytes.Equal(cleared, ran) {
		t.Fatalf("after a start status.json = %s, %v\nwant the snapshot as the daemon wrote it: %s", cleared, err, ran)
	}
}

// The word is written as every snapshot is: readable by anyone, in a new
// file that takes the name. A link at the name is replaced, and what it led
// to is not written to.
func TestTheLastWordIsWrittenAsASnapshotIs(t *testing.T) {
	store := joinedStore(t)
	now := time.Now().UTC().Truncate(time.Second)
	path := filepath.Join(store.Dir, statusFile)

	if err := store.SaveStatus(running(now.Add(-time.Minute))); err != nil {
		t.Fatal(err)
	}
	snapshot, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.MarkStopped("0.3.5", Stopped{At: now, Reason: StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	marked, err := os.Lstat(path)
	if err != nil || marked.Mode() != snapshot.Mode() || marked.Mode().Perm() != 0o644 {
		t.Fatalf("status.json is %v, %v; want %v, a file anyone may read, as the snapshot was", marked.Mode(), err, snapshot.Mode())
	}
	if os.SameFile(snapshot, marked) {
		t.Fatal("the word was written into the snapshot's file; want a new file that takes its name")
	}
	if err := store.ClearStopped(); err != nil {
		t.Fatal(err)
	}
	if cleared, err := os.Lstat(path); err != nil || cleared.Mode() != snapshot.Mode() || os.SameFile(cleared, marked) {
		t.Fatalf("after a start status.json is %v, %v; want a new file of the same kind", cleared, err)
	}

	// A link at the name. What it leads to is read, as every reader of
	// status.json reads through one, and is not written to.
	elsewhere := filepath.Join(t.TempDir(), "elsewhere.json")
	other := running(now.Add(-time.Hour))
	other.Name = "elsewhere.acme.6net.io"
	data, err := json.Marshal(other)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(elsewhere, data, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(elsewhere, path); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkStopped("0.3.5", Stopped{At: now, Reason: StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	if left, err := os.ReadFile(elsewhere); err != nil || !bytes.Equal(left, data) {
		t.Fatalf("what the link led to = %s, %v; want it untouched", left, err)
	}
	if info, err := os.Stat(elsewhere); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("what the link led to is %v, %v", info, err)
	}
	if info, err := os.Lstat(path); err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0o644 {
		t.Fatalf("status.json is %v, %v; want a plain file in place of the link", info, err)
	}
}

// Everything a running daemon writes is without the word: the mark of a
// device with no place and the mark of a revoked one are written over it,
// over a snapshot and over a word that is all there is.
func TestWhatADaemonWritesCarriesNoLastWord(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	for name, under := range map[string]func(*testing.T, *Store){
		"over a snapshot": func(t *testing.T, store *Store) {
			if err := store.SaveStatus(running(now.Add(-time.Minute))); err != nil {
				t.Fatal(err)
			}
		},
		"over the word alone": func(*testing.T, *Store) {},
	} {
		for mark, write := range map[string]func(*Store) error{
			"no place": func(store *Store) error { return store.MarkNoPlace(now, "0.3.5") },
			"revoked":  func(store *Store) error { return store.MarkRevoked(now, "0.3.5") },
		} {
			t.Run(mark+" "+name, func(t *testing.T) {
				store := joinedStore(t)
				under(t, store)
				if err := store.MarkStopped("0.3.5", Stopped{At: now.Add(-time.Second), Reason: StoppedAsked}); err != nil {
					t.Fatal(err)
				}
				if err := write(store); err != nil {
					t.Fatal(err)
				}
				got, err := store.LoadStatus()
				if err != nil || got.Stopped != nil || got.State == "" || !got.WrittenAt.Equal(now) {
					t.Fatalf("status = %+v, %v; want the mark, dated now, and no word", got, err)
				}
				if _, has := onDisk(t, store)["stopped"]; has {
					t.Fatal("the word is still in the file")
				}
			})
		}
	}
}

// The word that is all there is names no organization: what counts them
// from the file counts none, as it does with no file.
func TestTheWordAloneNamesNoOrganization(t *testing.T) {
	store := joinedStore(t)
	now := time.Now().UTC().Truncate(time.Second)
	if err := store.MarkStopped("0.3.5", Stopped{At: now, Reason: StoppedFailed, ExitCode: 2}); err != nil {
		t.Fatal(err)
	}
	got, err := store.LoadStatus()
	if err != nil || len(got.Holders()) != 0 || len(got.ExpiredSignIns(now)) != 0 || got.UDPProbe != nil || got.Update != nil {
		t.Fatalf("status = %+v, %v; want nothing but the word", got, err)
	}
}

// That a daemon takes no enrollments is that daemon's, and goes with a start:
// with its last word, and where it was killed and left none. Nothing else in the
// file changes. The last word takes it out already.
func TestAStartTakesOutThatTheDaemonBeforeTookNoEnrollments(t *testing.T) {
	at := time.Now().UTC().Truncate(time.Second)
	for name, stopped := range map[string]bool{"it stopped": true, "it was killed": false} {
		t.Run(name, func(t *testing.T) {
			store := joinedStore(t)
			if err := store.SaveStatus(running(at)); err != nil {
				t.Fatal(err)
			}
			want := onDisk(t, store)
			if _, there := want["enrollments"]; there {
				t.Fatalf("a daemon that says nothing of enrollments wrote %s", want["enrollments"])
			}

			without := running(at)
			without.Enrollments = &EnrollmentsStatus{Reason: EnrollmentsLeftOver}
			if err := store.SaveStatus(without); err != nil {
				t.Fatal(err)
			}
			var wire map[string]any
			if err := json.Unmarshal(onDisk(t, store)["enrollments"], &wire); err != nil ||
				!reflect.DeepEqual(wire, map[string]any{"taken": false, "reason": "left_over"}) {
				t.Fatalf("status.json has %v, %v", wire, err)
			}
			if stopped {
				if err := store.MarkStopped("0.3.5", Stopped{At: at, Reason: StoppedAsked}); err != nil {
					t.Fatal(err)
				}
				if said, there := onDisk(t, store)["enrollments"]; there {
					t.Errorf("under a last word status.json has %s", said)
				}
			}

			if err := store.ClearStopped(); err != nil {
				t.Fatal(err)
			}
			if got := onDisk(t, store); !reflect.DeepEqual(got, want) {
				t.Errorf("after a start the file is %s, want %s", got, want)
			}
		})
	}
}
