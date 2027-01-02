package state

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// opened is the store an install has on a directory it holds.
func opened(t *testing.T) (*Store, *os.File) {
	t.Helper()
	dir, err := os.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { dir.Close() })
	return Opened(dir, dir.Name()).ToRewrite(), dir
}

// inTheWay is every thing that can have a file's name, each with a file outside
// it that has to stay as it is.
var inTheWay = map[string]func(t *testing.T, at, outside string) error{
	"nothing":        func(*testing.T, string, string) error { return nil },
	"a plain file":   func(_ *testing.T, at, _ string) error { return os.WriteFile(at, []byte("old"), 0o666) },
	"a second name":  func(_ *testing.T, at, outside string) error { return os.Link(outside, at) },
	"a link":         func(_ *testing.T, at, outside string) error { return os.Symlink(outside, at) },
	"a link to none": func(_ *testing.T, at, _ string) error { return os.Symlink("nowhere", at) },
	"a pipe":         func(_ *testing.T, at, _ string) error { return unix.Mkfifo(at, 0o666) },
	"a full directory": func(t *testing.T, at, outside string) error {
		return errors.Join(os.MkdirAll(filepath.Join(at, "deep", "er"), 0o700), os.Symlink(filepath.Dir(outside), filepath.Join(at, "deep", "link")))
	},
}

// What is written anew is a new file, whatever had the name. Nothing is written
// through what was there, and a handle on it does not reach the new one.
func TestWhatIsWrittenAnewIsANewFile(t *testing.T) {
	for name, put := range inTheWay {
		t.Run(name, func(t *testing.T) {
			s, dir := opened(t)
			outside := filepath.Join(t.TempDir(), "outside")
			if err := os.WriteFile(outside, []byte("another's"), 0o604); err != nil {
				t.Fatal(err)
			}
			at := filepath.Join(dir.Name(), nodeFile)
			if err := put(t, at, outside); err != nil {
				t.Fatal(err)
			}
			was, _ := os.Lstat(at)
			var held *os.File
			if name == "a plain file" || name == "a second name" {
				var err error
				if held, err = os.OpenFile(at, os.O_RDWR, 0); err != nil {
					t.Fatal(err)
				}
				defer held.Close()
			}
			if err := s.NodeAnew(Node{NodeID: "node_01", NodeCredential: "credential"}); err != nil {
				t.Fatal(err)
			}
			info, err := os.Lstat(at)
			if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != filePerm || was != nil && os.SameFile(was, info) {
				t.Fatalf("there is %v, %v, want a new plain file", info, err)
			}
			if held != nil {
				if _, err := held.WriteAt([]byte("by the old handle"), 0); err != nil {
					t.Fatal(err)
				}
			}
			if node, err := s.LoadNodeInPlace(); err != nil || node.NodeID != "node_01" {
				t.Errorf("read %+v, %v", node, err)
			}
			if name != "a second name" {
				if got, err := os.ReadFile(outside); err != nil || string(got) != "another's" {
					t.Errorf("what is outside is %q, %v", got, err)
				}
			}
			if names, err := os.ReadDir(dir.Name()); err != nil || len(names) != 1 {
				t.Errorf("the directory has %v, %v, want the one file", names, err)
			}
		})
	}
}

// A file that cannot have its name leaves nothing behind: what it holds is a secret.
func TestWhatCannotBeWrittenAnewLeavesNothing(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root removes what is in any directory")
	}
	s, dir := opened(t)
	full := filepath.Join(dir.Name(), nodeFile)
	if err := errors.Join(os.Mkdir(full, 0o700), os.WriteFile(filepath.Join(full, "file"), nil, 0o600), os.Chmod(full, 0o500)); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(full, 0o700)
	if err := s.NodeAnew(Node{NodeID: "node_01", NodeCredential: "credential"}); err == nil {
		t.Fatal("a directory that cannot be emptied was replaced: the test set up something else")
	}
	if names, err := os.ReadDir(dir.Name()); err != nil || len(names) != 1 {
		t.Errorf("the directory has %v, %v, want what was there", names, err)
	}
}

// Nothing but a plain file is read, and nothing is waited on.
func TestOnlyAPlainFileIsReadToBeWrittenAnew(t *testing.T) {
	for name, put := range inTheWay {
		if name == "nothing" {
			continue
		}
		plain := name == "a plain file" || name == "a second name"
		for _, file := range []string{nodeFile, enrollmentFile, claimsFile, statusFile} {
			s, dir := opened(t)
			outside := filepath.Join(t.TempDir(), "outside")
			if err := os.WriteFile(outside, []byte("{}"), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := put(t, filepath.Join(dir.Name(), file), outside); err != nil {
				t.Fatal(err)
			}
			_, err := ReadIn(dir, file, 1024)
			if (err == nil) != plain {
				t.Errorf("%s by the name of %s: read: %v", name, file, err)
			}
			if plain {
				continue
			}
			var said error
			switch file {
			case nodeFile:
				_, said = s.LoadNodeInPlace()
			case enrollmentFile:
				_, said = s.LoadStagedEnrollment()
			case claimsFile:
				if _, said = s.LoadClaimsInPlace("node_01"); !errors.Is(said, ErrClaimsNotRead) {
					t.Errorf("%s for the record: %v, want ErrClaimsNotRead", name, said)
				}
			case statusFile:
				if s.LoadUpdateInPlace() == nil {
					continue
				}
			}
			if said == nil || IsNotEnrolled(said) || IsNoEnrollment(said) || errors.Is(said, ErrNoClaims) {
				t.Errorf("%s by the name of %s is taken for a file, or for none: %v", name, file, said)
			}
		}
	}
	_, dir := opened(t)
	if err := os.WriteFile(filepath.Join(dir.Name(), "long"), bytes.Repeat([]byte("a"), 9), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadIn(dir, "long", 8); err == nil {
		t.Error("a file longer than asked for was read")
	}
}

// A record of who the device was given to is kept whole or is an error. Only one
// that is missing, or is another node's, is none.
func TestARecordOfClaimsIsKeptWholeOrRefused(t *testing.T) {
	good := []Claim{{EnrollmentID: "enr_01", NetworkID: "net_01", Via: ViaLogin, At: "2026-09-06T12:00:00Z"}, {Via: ViaUnknown}}
	s, dir := opened(t)
	if _, err := s.LoadClaimsInPlace("node_01"); !errors.Is(err, ErrNoClaims) {
		t.Errorf("with none LoadClaimsInPlace = %v, want ErrNoClaims", err)
	}
	if err := s.ClaimsAnew("node_01", good); err != nil {
		t.Fatal(err)
	}
	if got, err := s.LoadClaimsInPlace("node_01"); err != nil || !slices.Equal(got, good) {
		t.Errorf("LoadClaimsInPlace = %+v, %v, want %+v", got, err, good)
	}
	if got, err := (&Store{Dir: dir.Name()}).LoadClaims("node_01"); err != nil || !slices.Equal(got, good) {
		t.Errorf("LoadClaims = %+v, %v, want %+v", got, err, good)
	}
	if _, err := s.LoadClaimsInPlace("node_02"); !errors.Is(err, ErrNoClaims) {
		t.Errorf("another node's: %v, want ErrNoClaims", err)
	}
	for name, text := range map[string]string{
		"not JSON":                 `{`,
		"of another version":       `{"version": 99, "node_id": "node_01"}`,
		"claimed in another way":   `{"version": 1, "node_id": "node_01", "claims": [{"via": "other"}]}`,
		"with a line in a name":    `{"version": 1, "node_id": "node_01", "claims": [{"via": "login", "network_id": "a\nb"}]}`,
		"with a name that is long": `{"version": 1, "node_id": "node_01", "claims": [{"via": "login", "at": "` + strings.Repeat("a", maxClaimField+1) + `"}]}`,
		"too large":                strings.Repeat(" ", maxClaims+1),
		// "<" is written as six bytes.
		"too large once written": `{"version": 1, "node_id": "node_01", "claims": [{"via": "login"}` +
			strings.Repeat(`, {"via": "login", "at": "`+strings.Repeat("<", maxClaimField)+`"}`, maxClaims/512) + `]}`,
	} {
		if err := os.WriteFile(filepath.Join(dir.Name(), claimsFile), []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		if got, err := s.LoadClaimsInPlace("node_01"); !errors.Is(err, ErrClaimsNotRead) || got != nil {
			t.Errorf("%s: LoadClaimsInPlace = %+v, %v, want ErrClaimsNotRead", name, got, err)
		}
	}
}

// A status file that an install wrote says where a release is told of, and nothing
// of a daemon: to who reads a snapshot there is none, and the marks a daemon
// leaves keep what it says.
func TestAnInstallsStatusFileIsNoDaemonsWord(t *testing.T) {
	s, dir := opened(t)
	daemon := &Store{Dir: dir.Name()}
	if update, err := daemon.LoadUpdate(); update != nil || !errors.Is(err, ErrNoStatus) {
		t.Errorf("with no file LoadUpdate = %+v, %v, want ErrNoStatus", update, err)
	}
	if err := daemon.SaveNode(Node{NodeID: "node_01", NodeCredential: "credential"}); err != nil {
		t.Fatal(err)
	}
	const address = "https://releases.example/manifest.json"
	if err := s.UpdateAnew(UpdateStatus{ManifestURL: address}); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(filepath.Join(dir.Name(), statusFile))
	if err != nil || info.Mode().Perm() != publicFilePerm {
		t.Errorf("the status file: %v, %v", info, err)
	}
	if got, err := daemon.LoadStatus(); !errors.Is(err, ErrNoStatus) {
		t.Errorf("LoadStatus = %+v, %v, want ErrNoStatus", got, err)
	}
	if ran, evidence := daemon.RanOnInterface(); ran {
		t.Errorf("the node is said to have run on an interface: %s", evidence)
	}
	changed := time.Date(2026, 9, 6, 10, 0, 0, 0, time.UTC)
	if err := s.ModeAnew(Mode{NodeID: "node_01", At: changed, Changed: changed}); err != nil {
		t.Fatal(err)
	}
	if ran, evidence := daemon.RanOnInterface(); ran || evidence != "it was changed from userspace mode on 2026-09-06T10:00:00Z, and has not come up in interface mode since" {
		t.Errorf("RanOnInterface = %t, %s", ran, evidence)
	}
	kept := func(when string) {
		t.Helper()
		if update, err := daemon.LoadUpdate(); err != nil || update == nil || update.ManifestURL != address {
			t.Errorf("%s: LoadUpdate = %+v, %v", when, update, err)
		}
	}
	kept("as it was written")
	now := time.Date(2026, 9, 6, 11, 0, 0, 0, time.UTC)
	if err := daemon.MarkStopped("0.3.4", Stopped{At: now, Reason: StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	if last, err := daemon.LoadStatus(); err != nil || last.Stopped == nil {
		t.Errorf("with a daemon's last word LoadStatus = %+v, %v: the test set up something else", last, err)
	}
	kept("with a daemon's last word")
	if err := daemon.ClearStopped(); err != nil {
		t.Fatal(err)
	}
	kept("with that taken back")
}

// What a daemon says of enrollments is the same on a status file that an install
// wrote as where there is none: an install writes nothing of them, a start and a last
// word add nothing, and a daemon that waits for a place says it until its last word.
func TestAnInstallsStatusFileSaysNothingOfEnrollments(t *testing.T) {
	const address = "https://releases.example/manifest.json"
	now := time.Date(2026, 9, 6, 11, 0, 0, 0, time.UTC)
	none := &EnrollmentsStatus{Reason: EnrollmentsLeftOver}

	s, dir := opened(t)
	installed, fresh := &Store{Dir: dir.Name()}, &Store{Dir: t.TempDir()}
	node := Node{NodeID: "node-1", NodeCredential: "cred"}
	// Over what a daemon that took none had written.
	if err := errors.Join(
		installed.SaveNode(node), fresh.SaveNode(node),
		installed.SaveStatus(Status{WrittenAt: now, Revision: 7, Enrollments: none}),
		s.UpdateAnew(UpdateStatus{ManifestURL: address}),
	); err != nil {
		t.Fatal(err)
	}

	start := func(s *Store) error { return s.ClearStopped() }
	lastWord := func(s *Store) error { return s.MarkStopped("0.3.5", Stopped{At: now, Reason: StoppedAsked}) }
	for _, step := range []struct {
		what      string
		do        func(*Store) error
		says      bool
		addressed bool
	}{
		{"a start", start, false, true},
		{"a last word with nothing before it", lastWord, false, true},
		{"the start after it", start, false, true},
		{"waiting for a place", func(s *Store) error { return s.MarkWaiting(now, "0.3.5", none) }, true, false},
		{"the last word after it", lastWord, false, false},
	} {
		if err := errors.Join(step.do(installed), step.do(fresh)); err != nil {
			t.Fatalf("%s: %v", step.what, err)
		}
		got, gotErr := installed.LoadStatus()
		want, wantErr := fresh.LoadStatus()
		if errors.Is(gotErr, ErrNoStatus) != errors.Is(wantErr, ErrNoStatus) {
			t.Errorf("%s: %v after an install, and %v with no file", step.what, gotErr, wantErr)
		}
		if said := got.Enrollments != nil; said != step.says {
			t.Errorf("%s: enrollments are %+v", step.what, got.Enrollments)
		}
		// And in the file, which a program may read for itself.
		file, err := os.ReadFile(filepath.Join(installed.Dir, statusFile))
		if err != nil || bytes.Contains(file, []byte(`"enrollments"`)) != step.says {
			t.Errorf("%s: the file is %s, %v", step.what, file, err)
		}
		// The address is the one thing the install kept.
		update, err := installed.LoadUpdate()
		if addressed := err == nil && update != nil && update.ManifestURL == address; addressed != step.addressed {
			t.Errorf("%s: a release is told of at %+v, %v", step.what, update, err)
		}
		if got.Update = nil; !reflect.DeepEqual(got, want) {
			t.Errorf("%s: %+v after an install, and %+v with no file", step.what, got, want)
		}
	}
}

// An install removes the client's own names and no other, and no more than what is
// in the directory.
func TestOnlyTheClientsOwnNamesAreRemoved(t *testing.T) {
	s, dir := opened(t)
	outside := filepath.Join(t.TempDir(), "outside")
	if err := os.WriteFile(outside, []byte("another's"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, name := range append(Names(), TSNetDir, LoginDir) {
		for kind, put := range inTheWay {
			if err := put(t, filepath.Join(dir.Name(), name), outside); err != nil {
				t.Fatal(err)
			}
			if err := s.RemoveOwn(name); err != nil {
				t.Errorf("RemoveOwn(%s), which is %s: %v", name, kind, err)
			}
		}
	}
	for _, name := range []string{"machine.json", "jobs", "..", ".", "", "accounts/42", ".machine.json.7"} {
		if err := s.RemoveOwn(name); err == nil {
			t.Errorf("RemoveOwn(%q) passed", name)
		}
	}
	if left, err := os.ReadDir(dir.Name()); err != nil || len(left) != 0 {
		t.Errorf("there is %v, %v, want nothing", left, err)
	}
	if got, err := os.ReadFile(outside); err != nil || string(got) != "another's" {
		t.Errorf("what is outside is %q, %v", got, err)
	}
	// A store that holds no directory writes and removes nothing.
	named := (&Store{Dir: dir.Name()}).ToRewrite()
	if err := named.NodeAnew(Node{}); !errors.Is(err, errNotHeld) {
		t.Errorf("NodeAnew by a name = %v", err)
	}
	if err := named.RemoveOwn(nodeFile); !errors.Is(err, errNotHeld) {
		t.Errorf("RemoveOwn by a name = %v", err)
	}
}
