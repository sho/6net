package state

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"testing"
)

// twoDirectories are a state directory with a device in it, and another
// with another device, which swap puts where the first is named.
func twoDirectories(t *testing.T) (held, other, aside string, swap func()) {
	t.Helper()
	base := t.TempDir()
	held, other, aside = filepath.Join(base, "state"), filepath.Join(base, "other"), filepath.Join(base, "aside")
	for dir, id := range map[string]string{held: "device-held", other: "device-other"} {
		store := &Store{Dir: dir}
		if err := os.Mkdir(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := store.SaveNode(Node{NodeID: id, NodeCredential: "secret-" + id, Origin: "https://control.example"}); err != nil {
			t.Fatal(err)
		}
		if err := store.SaveStatus(Status{State: StateRevoked}); err != nil {
			t.Fatal(err)
		}
		if err := store.StartClaims(id, Claim{Via: ViaEnrollment, EnrollmentID: "enr-" + id}); err != nil {
			t.Fatal(err)
		}
		// A node key, in directories of its own, with a link in it that
		// leads out of the state directory.
		deep := filepath.Join(dir, TSNetDir, "profiles", "deep")
		if err := os.MkdirAll(deep, 0o700); err != nil {
			t.Fatal(err)
		}
		for _, file := range []string{filepath.Join(dir, TSNetDir, "tailscaled.state"), filepath.Join(deep, "key")} {
			if err := os.WriteFile(file, []byte("key of "+id), 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	swap = func() {
		t.Helper()
		if err := os.Rename(held, aside); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(other, held); err != nil {
			t.Fatal(err)
		}
	}
	return held, other, aside, swap
}

func whole(t *testing.T, dir, id string) {
	t.Helper()
	store := &Store{Dir: dir}
	node, err := store.LoadNode()
	if err != nil || node.NodeID != id {
		t.Errorf("%s does not hold %s: %+v, %v", dir, id, node, err)
	}
	for _, name := range []string{statusFile, claimsFile, filepath.Join(TSNetDir, "tailscaled.state"), filepath.Join(TSNetDir, "profiles", "deep", "key")} {
		if _, err := os.Lstat(filepath.Join(dir, name)); err != nil {
			t.Errorf("%s has lost %s: %v", dir, name, err)
		}
	}
}

// A held store is on the directory that was opened. With that directory
// renamed away and another put where it was named, everything it reads is
// still the first one's, everything it deletes is deleted there, and the
// directory that took its name is not touched.
func TestAHeldStoreReadsAndDeletesInTheDirectoryThatWasOpened(t *testing.T) {
	held, _, aside, swap := twoDirectories(t)
	// Something outside both, which a link in the node key's directory
	// leads to: deleting the key deletes the link and not what it leads to.
	outside := filepath.Join(t.TempDir(), "outside")
	if err := os.Mkdir(outside, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(outside, "kept"), []byte("kept"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(held, TSNetDir, "profiles", "out")); err != nil {
		t.Fatal(err)
	}

	store, err := Hold(held)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if err := store.Held(); err != nil {
		t.Fatalf("Held = %v before anything was moved", err)
	}
	swap()

	if err := store.Held(); !errors.Is(err, ErrReplaced) {
		t.Fatalf("Held = %v with another directory under the name", err)
	}
	if node, err := store.LoadNode(); err != nil || node.NodeID != "device-held" {
		t.Fatalf("LoadNode = %+v, %v: want the device of the directory that was opened", node, err)
	}
	if claims, err := store.LoadClaims("device-held"); err != nil || len(claims) != 1 || claims[0].EnrollmentID != "enr-device-held" {
		t.Fatalf("LoadClaims = %+v, %v", claims, err)
	}
	if has, err := store.Has(statusFile); err != nil || !has {
		t.Fatalf("Has(%s) = %t, %v", statusFile, has, err)
	}
	if !store.HoldsMachine() || store.Unexchanged() {
		t.Fatalf("HoldsMachine = %t, Unexchanged = %t", store.HoldsMachine(), store.Unexchanged())
	}
	for name, want := range map[string]bool{nodeFile: true, TSNetDir: true, enrollmentFile: false, "no-such-file": false} {
		if has, err := store.Has(name); err != nil || has != want {
			t.Errorf("Has(%s) = %t, %v, want %t", name, has, err, want)
		}
	}

	if err := store.ClearIdentity(); err != nil {
		t.Fatalf("ClearIdentity = %v", err)
	}
	if err := store.ClearEnrollment(); err != nil {
		t.Fatalf("ClearEnrollment = %v", err)
	}
	left, err := os.ReadDir(aside)
	if err != nil || len(left) != 0 {
		t.Fatalf("the directory that was opened still has %v in it, %v", left, err)
	}
	whole(t, held, "device-other")
	if _, err := os.Stat(filepath.Join(outside, "kept")); err != nil {
		t.Fatalf("what a link in the node key's directory led to was deleted: %v", err)
	}
	// Forgetting what is forgotten is no error, held or not.
	if err := store.ClearIdentity(); err != nil {
		t.Fatalf("ClearIdentity again = %v", err)
	}
}

// The names under a held store's directory are those of the directory that
// was opened, at every depth, with another put where it was named. A link is
// one of them, and what it leads to is not. A store that is not held lists
// the directory its path leads to, in the same words.
func TestAHeldStoreListsTheDirectoryThatWasOpened(t *testing.T) {
	held, other, aside, swap := twoDirectories(t)
	deep := filepath.Join(TSNetDir, "profiles", "deep")
	if err := os.WriteFile(filepath.Join(held, deep, "only-here"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(other, filepath.Join(held, TSNetDir, "out")); err != nil {
		t.Fatal(err)
	}
	theirs := []string{claimsFile, nodeFile, statusFile, TSNetDir, filepath.Join(TSNetDir, "profiles"), deep,
		filepath.Join(deep, "key"), filepath.Join(TSNetDir, "tailscaled.state")}
	want := append([]string{filepath.Join(deep, "only-here"), filepath.Join(TSNetDir, "out")}, theirs...)
	slices.Sort(theirs)
	slices.Sort(want)

	store, err := Hold(held)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	swap()
	for name, tc := range map[string]struct {
		store *Store
		want  []string
	}{
		"held":                   {store, want},
		"the same, by its name":  {&Store{Dir: aside}, want},
		"the other, by its name": {&Store{Dir: held}, theirs},
	} {
		// Twice: a listing leaves the directory as it found it to read.
		for range 2 {
			if got, err := Under(tc.store); err != nil || !slices.Equal(got, tc.want) {
				t.Errorf("%s: Under = %q, %v, want %q", name, got, err, tc.want)
			}
		}
	}

	// A directory that cannot be listed whole is an error, and not a shorter
	// listing.
	if os.Geteuid() == 0 {
		return
	}
	shut := filepath.Join(aside, deep)
	if err := os.Chmod(shut, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(shut, 0o700) })
	for name, s := range map[string]*Store{"held": store, "by its name": {Dir: aside}} {
		if got, err := Under(s); !errors.Is(err, os.ErrPermission) {
			t.Errorf("%s, with a directory in it that cannot be read: Under = %q, %v", name, got, err)
		}
	}
}

// A store that is not held goes by its path, as it always has: Hold is the
// only thing that changes where a store looks.
func TestAStoreThatIsNotHeldGoesByItsPath(t *testing.T) {
	held, _, aside, swap := twoDirectories(t)
	store := &Store{Dir: held}
	swap()
	if node, err := store.LoadNode(); err != nil || node.NodeID != "device-other" {
		t.Fatalf("LoadNode = %+v, %v", node, err)
	}
	if err := store.ClearIdentity(); err != nil {
		t.Fatal(err)
	}
	whole(t, aside, "device-held")
	if store.HoldsMachine() {
		t.Fatal("the directory under the name still holds a machine")
	}
	if err := store.Close(); err != nil {
		t.Fatalf("Close of a store that holds nothing = %v", err)
	}
	if err := store.Lock(); err == nil {
		t.Fatal("a store that holds no directory was locked")
	}
	// Nor does one Exclusive made: its lock is on the directory and its
	// files are reached by its path.
	if err := Exclusive(aside, func(s *Store) error {
		if _, ok := s.at(); ok {
			t.Error("a store Exclusive made reads through the directory it locked")
		}
		return s.Close()
	}); err != nil {
		t.Fatal(err)
	}
}

// Hold takes what Exclusive would take, and locks as it does.
func TestHoldTakesWhatExclusiveTakes(t *testing.T) {
	held, other, _, _ := twoDirectories(t)

	if _, err := Hold(filepath.Join(held, "missing")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("Hold of a directory that is not there = %v", err)
	}
	if _, err := Hold(held + "/"); !errors.Is(err, ErrUncleanDir) {
		t.Errorf("Hold of a path that is not plain = %v", err)
	}
	link := filepath.Join(filepath.Dir(held), "link")
	if err := os.Symlink(held, link); err != nil {
		t.Fatal(err)
	}
	if _, err := Hold(link); !errors.Is(err, ErrLinkedDir) {
		t.Errorf("Hold of a link = %v", err)
	}
	if err := os.Chmod(other, 0o770); err != nil {
		t.Fatal(err)
	}
	if _, err := Hold(other); !errors.Is(err, ErrOpenDir) {
		t.Errorf("Hold of a directory its group may write in = %v", err)
	}
	back := As(os.Geteuid() + 1)
	var another *OtherOwnerError
	if _, err := Hold(held); !errors.As(err, &another) {
		t.Errorf("Hold of another account's directory = %v", err)
	}
	back()

	store, err := Hold(held)
	if err != nil {
		t.Fatal(err)
	}
	// Held, and not locked: something else may still take it.
	if err := Exclusive(held, func(*Store) error { return nil }); err != nil {
		t.Fatalf("a directory that is only held could not be taken: %v", err)
	}
	// Taken by something else, it is busy.
	if err := Exclusive(held, func(*Store) error {
		if err := store.Lock(); !errors.Is(err, ErrBusy) {
			t.Errorf("Lock of a directory something else has = %v", err)
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if err := store.Lock(); err != nil {
		t.Fatalf("Lock = %v", err)
	}
	if err := Exclusive(held, func(*Store) error { return nil }); !errors.Is(err, ErrBusy) {
		t.Fatalf("a locked directory was taken again: %v", err)
	}
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	if err := Exclusive(held, func(*Store) error { return nil }); err != nil {
		t.Fatalf("the directory was not let go: %v", err)
	}
}

// What a held store is asked about is the directory that was opened too:
// whether it has a file, whether anything in it ties it to a node, whether
// it holds an enrolment that was never exchanged. Each is asked with the
// directory renamed away and another, which answers the other way, put
// where it was named.
func TestAHeldStoreAnswersForTheDirectoryThatWasOpened(t *testing.T) {
	// empty makes a state directory with nothing in it at path.
	empty := func(t *testing.T, path string) {
		t.Helper()
		if err := os.RemoveAll(path); err != nil {
			t.Fatal(err)
		}
		if err := os.Mkdir(path, 0o700); err != nil {
			t.Fatal(err)
		}
	}

	t.Run("a device, and an empty directory put in its place", func(t *testing.T) {
		held, other, _, swap := twoDirectories(t)
		empty(t, other)
		store, err := Hold(held)
		if err != nil {
			t.Fatal(err)
		}
		defer store.Close()
		swap()
		for _, name := range []string{nodeFile, TSNetDir, claimsFile} {
			if has, err := store.Has(name); !has || err != nil {
				t.Errorf("Has(%s) = %t, %v, and the directory that was opened has it", name, has, err)
			}
		}
		if !store.HoldsMachine() {
			t.Error("HoldsMachine is false, and the directory that was opened holds a device")
		}
		// The name says otherwise, to a store that goes by it.
		if (&Store{Dir: held}).HoldsMachine() {
			t.Fatal("the directory put in its place holds a device: the test set up nothing")
		}
	})

	t.Run("an empty directory, and a device put in its place", func(t *testing.T) {
		held, _, _, swap := twoDirectories(t)
		empty(t, held)
		store, err := Hold(held)
		if err != nil {
			t.Fatal(err)
		}
		defer store.Close()
		swap()
		for _, name := range []string{nodeFile, TSNetDir} {
			if has, err := store.Has(name); has || err != nil {
				t.Errorf("Has(%s) = %t, %v, and the directory that was opened has none", name, has, err)
			}
		}
		if store.HoldsMachine() {
			t.Error("HoldsMachine is true, and the directory that was opened is empty")
		}
		if !(&Store{Dir: held}).HoldsMachine() {
			t.Fatal("the directory put in its place holds no device: the test set up nothing")
		}
	})

	t.Run("a staged enrolment, and a device put in its place", func(t *testing.T) {
		held, _, _, swap := twoDirectories(t)
		empty(t, held)
		if err := (&Store{Dir: held}).SaveEnrollment(Enrollment{EnrollmentID: "enr_01", PreauthKey: "tskey-auth-fresh"}); err != nil {
			t.Fatal(err)
		}
		store, err := Hold(held)
		if err != nil {
			t.Fatal(err)
		}
		defer store.Close()
		swap()
		if !store.Unexchanged() {
			t.Error("Unexchanged is false, and the directory that was opened holds an enrolment and no identity")
		}
		if (&Store{Dir: held}).Unexchanged() {
			t.Fatal("the directory put in its place reads as unexchanged: the test set up nothing")
		}
	})
}

// A held store writes nothing. A write goes by the directory's name, so with
// the directory renamed away it would land in whatever took the name: each
// is refused, and the directory put in place is as it was.
func TestAHeldStoreRefusesToWrite(t *testing.T) {
	held, _, _, swap := twoDirectories(t)
	store, err := Hold(held)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	swap()

	for what, write := range map[string]func() error{
		"SaveNode":          func() error { return store.SaveNode(Node{NodeID: "written"}) },
		"SaveEnrollment":    func() error { return store.SaveEnrollment(Enrollment{EnrollmentID: "written"}) },
		"SaveStatus":        func() error { return store.SaveStatus(Status{State: StateRevoked}) },
		"StartClaims":       func() error { return store.StartClaims("written", Claim{Via: ViaLogin}) },
		"AdvanceRevision":   func() error { return store.AdvanceRevision(99) },
		"SaveAttachOutcome": func() error { return store.SaveAttachOutcome(AttachOutcome{}) },
		"OfferAttach":       func() error { return store.OfferAttach(AttachRequest{}) },
		"TakeAttach":        func() error { _, _, err := store.TakeAttach(); return err },
		"LockAttach": func() error {
			release, err := store.LockAttach()
			if err == nil {
				release()
			}
			return err
		},
	} {
		if err := write(); !errors.Is(err, ErrHeldWrites) {
			t.Errorf("%s on a held store = %v, want ErrHeldWrites", what, err)
		}
	}
	// What took the name is the other device's, whole, and has nothing new.
	whole(t, held, "device-other")
	entries, err := os.ReadDir(held)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		switch entry.Name() {
		case nodeFile, statusFile, claimsFile, TSNetDir:
		default:
			t.Errorf("%s was made in the directory put in place", entry.Name())
		}
	}
	// A store that goes by its path writes as it always has.
	if err := (&Store{Dir: held}).SaveStatus(Status{State: StateRevoked}); err != nil {
		t.Errorf("a store that is not held: %v", err)
	}
}

// What a leave deletes of a handoff is deleted in the directory that is
// held: the offers a stopped command left, the handoff, its outcome. The
// directory put in place keeps its own.
func TestAHeldStoreDeletesAHandoffInTheDirectoryThatWasOpened(t *testing.T) {
	held, other, aside, swap := twoDirectories(t)
	leftovers := []string{attachFile, attachOutcomeFile, attachTakenFile, ".attach.offer", attachOfferPrefix + "abc", "..attach.offer.123"}
	for _, dir := range []string{held, other} {
		for _, name := range leftovers {
			if err := os.WriteFile(filepath.Join(dir, name), []byte("{}"), 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	store, err := Hold(held)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	swap()

	if err := store.ClearIdentity(); err != nil {
		t.Fatal(err)
	}
	for _, name := range leftovers {
		if _, err := os.Lstat(filepath.Join(aside, name)); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s is still in the directory that was held: %v", name, err)
		}
		if _, err := os.Lstat(filepath.Join(held, name)); err != nil {
			t.Errorf("%s was deleted in the directory put in place: %v", name, err)
		}
	}
	whole(t, held, "device-other")
}

// A link that leads nowhere is something the store has, held or not: it is
// looked at and not followed. And a name that cannot be looked at is an
// error, never "nothing there".
func TestHasLooksAtALinkAndReportsWhatItCannotLookAt(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(dir, "nowhere"), filepath.Join(dir, TSNetDir)); err != nil {
		t.Fatal(err)
	}
	held, err := Hold(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	// Longer than any name a file system takes: not "no such file".
	unlookable := string(make([]byte, 0, 0))
	for len(unlookable) < 4096 {
		unlookable += "name"
	}
	for which, store := range map[string]*Store{"held": held, "by its path": {Dir: dir}} {
		if has, err := store.Has(TSNetDir); !has || err != nil {
			t.Errorf("%s: a link that leads nowhere: Has = %t, %v, want it there", which, has, err)
		}
		if has, err := store.Has("absent"); has || err != nil {
			t.Errorf("%s: nothing by that name: Has = %t, %v", which, has, err)
		}
		if has, err := store.Has(unlookable); has || err == nil {
			t.Errorf("%s: a name that cannot be looked at: Has = %t, %v, want an error", which, has, err)
		}
		// So the directory still holds a machine's node key, as far as a
		// leave can tell, and is not taken for a staged join.
		if store.Unexchanged() {
			t.Errorf("%s: a directory with a node key link in it reads as a staged join", which)
		}
	}
}

// The directory a held store is on is told by its device and inode, which
// do not change when its name comes to lead elsewhere.
func TestInfoIsOfTheDirectoryThatWasOpened(t *testing.T) {
	held, _, aside, swap := twoDirectories(t)
	store, err := Hold(held)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	swap()
	info, err := store.Info()
	if err != nil {
		t.Fatal(err)
	}
	was, _ := os.Stat(aside)
	named, _ := os.Stat(held)
	if !os.SameFile(info, was) || os.SameFile(info, named) {
		t.Errorf("Info is of the directory now named, and not of the one that was opened")
	}
	if _, err := (&Store{Dir: held}).Info(); err == nil {
		t.Error("a store that holds no directory gave one")
	}
}

// A link by the name of a held store's file is refused as one, and what the
// directory's name has come to lead to, a loop of links here, is not looked at.
func TestALinkInAHeldStoreIsRefusedAsOneWhateverTheNameLeadsTo(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "6net")
	must(t, os.Mkdir(dir, 0o700))
	for _, name := range []string{nodeFile, enrollmentFile} {
		must(t, os.Symlink("elsewhere", filepath.Join(dir, name)))
	}
	store, err := Hold(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	must(t, os.Rename(dir, dir+"-was"))
	must(t, os.Symlink(dir, dir))
	if _, err := store.LoadNodeInPlace(); !errors.Is(err, ErrNodeNotAFile) {
		t.Errorf("LoadNodeInPlace = %v, want %v", err, ErrNodeNotAFile)
	}
	if _, err := store.LoadStagedEnrollment(); !errors.Is(err, ErrEnrollmentNotAFile) {
		t.Errorf("LoadStagedEnrollment = %v, want %v", err, ErrEnrollmentNotAFile)
	}
}
