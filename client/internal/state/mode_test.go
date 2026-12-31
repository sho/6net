package state

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Whether a node last came up on a kernel interface is read off the mode
// file where there is one for its identity, and off the last status snapshot
// where there is no mode file. Nothing else says so.
func TestRanOnInterfaceIsTheModeFileAndThenTheLastStatus(t *testing.T) {
	at := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	node := enrolled()
	for _, c := range []struct {
		what     string
		identity bool
		mode     *Mode
		status   *Status
		want     bool
		says     string
	}{
		{what: "no identity, whatever else is there", mode: &Mode{Interface: "6net0", NodeID: node.NodeID, At: at},
			status: &Status{WrittenAt: at, Interface: "6net0"}, says: "no identity"},
		{what: "an identity and nothing else", identity: true, says: "no record of it on a kernel interface: no mode.json and no status.json"},
		{what: "last up on an interface", identity: true, mode: &Mode{Interface: "6net0", NodeID: node.NodeID, At: at}, want: true, says: "6net0"},
		{what: "last up in userspace mode, after a snapshot on an interface", identity: true,
			mode: &Mode{NodeID: node.NodeID, At: at}, status: &Status{WrittenAt: at, Interface: "6net0"}, says: "userspace mode"},
		{what: "a mode file for another identity", identity: true,
			mode: &Mode{Interface: "6net0", NodeID: "another", At: at}, status: &Status{WrittenAt: at, Interface: "6net0"}, says: "mode.json, the record of how it last came up, is another identity's"},
		{what: "no mode file, and a snapshot on an interface", identity: true, status: &Status{WrittenAt: at, Interface: "6net0"}, want: true, says: "there is no mode.json, and its last status, of 2026-12-20T10:00:00Z, has it on 6net0"},
		{what: "no mode file, and a snapshot in userspace mode", identity: true, status: &Status{WrittenAt: at}, says: "no record of it on a kernel interface: no mode.json, and status.json names no interface"},
		{what: "the mark of a revoked device", identity: true, status: &Status{WrittenAt: at, State: StateRevoked, Interface: "6net0"}, says: "no record of it on a kernel interface: no mode.json, and status.json is the mark of a revoked device"},
	} {
		s := &Store{Dir: t.TempDir()}
		if c.identity {
			if err := s.SaveNode(node); err != nil {
				t.Fatal(err)
			}
		}
		if c.mode != nil {
			if err := s.SaveMode(*c.mode); err != nil {
				t.Fatal(err)
			}
		}
		if c.status != nil {
			if err := s.SaveStatus(*c.status); err != nil {
				t.Fatal(err)
			}
		}
		if ran, evidence := s.RanOnInterface(); ran != c.want || !strings.Contains(evidence, c.says) {
			t.Errorf("%s: ran on an interface %v (%s), want %v, saying %q", c.what, ran, evidence, c.want, c.says)
		}
	}

	// A mode file that cannot be read is no evidence, and the snapshot is not
	// taken in its place. What was found says so, and that this is why: the
	// snapshot names the interface, and a person reading the refusal has to
	// be able to tell that it was seen and passed over.
	s := &Store{Dir: t.TempDir()}
	if err := s.SaveNode(node); err != nil {
		t.Fatal(err)
	}
	if err := s.SaveStatus(Status{WrittenAt: at, Interface: "6net0"}); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(s.Dir, modeFile), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	ran, evidence := s.RanOnInterface()
	if ran {
		t.Errorf("with a mode file that cannot be read: yes (%s), want no", evidence)
	}
	for _, want := range []string{
		"mode.json, the record of how it last came up, cannot be read (",
		"its last status has it on 6net0, which is not taken in place of a record that is there and unreadable",
	} {
		if !strings.Contains(evidence, want) {
			t.Errorf("with a mode file that cannot be read, what was found does not say %q: %s", want, evidence)
		}
	}
	// With no snapshot to pass over, it says only that the record is unreadable.
	if err := os.Remove(filepath.Join(s.Dir, statusFile)); err != nil {
		t.Fatal(err)
	}
	if ran, evidence := s.RanOnInterface(); ran || !strings.Contains(evidence, "cannot be read (") || strings.Contains(evidence, "last status") {
		t.Errorf("with a mode file that cannot be read and no status: %v (%s)", ran, evidence)
	}
}

// The mode file is the daemon's alone, and goes with the identity.
func TestTheModeFileIsPrivateAndGoesWithTheIdentity(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	if _, err := s.LoadMode(); !errors.Is(err, ErrNoMode) {
		t.Fatalf("LoadMode with none written: %v, want ErrNoMode", err)
	}
	node := enrolled()
	if err := s.SaveNode(node); err != nil {
		t.Fatal(err)
	}
	want := Mode{Interface: "6net0", NodeID: node.NodeID, At: time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)}
	if err := s.SaveMode(want); err != nil {
		t.Fatal(err)
	}
	if got, err := s.LoadMode(); err != nil || got != want {
		t.Fatalf("LoadMode = %+v, %v; want %+v", got, err, want)
	}
	if info, err := os.Stat(filepath.Join(s.Dir, modeFile)); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("the mode file is %v, %v; want owner-only", info.Mode().Perm(), err)
	}
	if err := s.ClearIdentity(); err != nil {
		t.Fatal(err)
	}
	if _, err := s.LoadMode(); !errors.Is(err, ErrNoMode) {
		t.Fatalf("after the identity was cleared, LoadMode: %v, want ErrNoMode", err)
	}
	if err := s.ClearMode(); err != nil {
		t.Fatalf("clearing what is not there: %v", err)
	}
}
