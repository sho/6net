package state

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// An enrollment that is staged through a held store is in the directory that
// was opened, whatever the directory's name has come to lead to, and as
// SaveEnrollment would have left it there.
func TestAnEnrollmentIsStagedInTheDirectoryThatIsHeld(t *testing.T) {
	want := Enrollment{EnrollmentID: "enr_staged", PreauthKey: "key", Nonce: "nonce"}
	for name, lead := range map[string]func(t *testing.T, dir, other string){
		"the name as it was": func(*testing.T, string, string) {},
		"a link to another directory": func(t *testing.T, dir, other string) {
			must(t, os.Rename(dir, dir+"-was"))
			must(t, os.Symlink(other, dir))
		},
		"another directory": func(t *testing.T, dir, other string) {
			must(t, os.Rename(dir, dir+"-was"))
			must(t, os.Rename(other, dir))
		},
		"nothing": func(t *testing.T, dir, _ string) { must(t, os.Rename(dir, dir+"-was")) },
	} {
		for _, over := range []bool{false, true} {
			t.Run(name+map[bool]string{true: ", over another"}[over], func(t *testing.T) {
				top := t.TempDir()
				dir, other := filepath.Join(top, "6net"), filepath.Join(top, "other")
				must(t, os.Mkdir(other, 0o700))
				must(t, os.WriteFile(filepath.Join(other, "mark"), nil, 0o600))
				held, release, err := OccupyNamed(dir)
				if err != nil {
					t.Fatal(err)
				}
				defer release()
				if over {
					must(t, (&Store{Dir: dir}).SaveEnrollment(Enrollment{EnrollmentID: "enr_before", PreauthKey: "key"}))
				}
				must(t, held.held.Chmod(0o700))
				lead(t, dir, other)

				if err := held.StageEnrollment(want); err != nil {
					t.Fatalf("StageEnrollment: %v", err)
				}
				where := dir
				if name != "the name as it was" {
					where = dir + "-was"
				}
				if got, err := (&Store{Dir: where}).LoadEnrollment(); err != nil || got != want {
					t.Errorf("the directory that was held has %+v, %v, want %+v", got, err, want)
				}
				if info, err := os.Stat(filepath.Join(where, enrollmentFile)); err != nil || info.Mode().Perm() != filePerm {
					t.Errorf("the file is %v, %v, want mode %o", info, err, filePerm)
				}
				if info, err := os.Stat(where); err != nil || info.Mode().Perm() != dirPerm {
					t.Errorf("the directory is %v, %v, want mode %o", info, err, dirPerm)
				}
				for _, at := range []string{dir, other, where} {
					entries, err := os.ReadDir(at)
					if err != nil && !errors.Is(err, os.ErrNotExist) {
						t.Fatal(err)
					}
					for _, entry := range entries {
						if n := entry.Name(); n != lockFile && n != "mark" && (n != enrollmentFile || at != where) {
							t.Errorf("%s holds %s", at, n)
						}
					}
				}
			})
		}
	}
}

// What is by the enrollment's name is replaced and not written through, and
// where it cannot be, nothing is left beside it.
func TestStagingWritesThroughNoLinkAndLeavesNothingWhenRefused(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "6net")
	held, release, err := OccupyNamed(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	path, target := filepath.Join(dir, enrollmentFile), filepath.Join(t.TempDir(), "target")
	must(t, os.WriteFile(target, []byte("as it was"), 0o600))
	must(t, os.Symlink(target, path))
	must(t, held.StageEnrollment(Enrollment{EnrollmentID: "enr", PreauthKey: "key"}))
	if got, err := os.ReadFile(target); err != nil || string(got) != "as it was" {
		t.Errorf("where the link led there is %q, %v", got, err)
	}
	if info, err := os.Lstat(path); err != nil || !info.Mode().IsRegular() {
		t.Errorf("the staged enrollment is %v, %v, want a file", info, err)
	}

	must(t, os.Remove(path))
	must(t, os.Mkdir(path, 0o700))
	if err := held.StageEnrollment(Enrollment{EnrollmentID: "enr", PreauthKey: "key"}); err == nil {
		t.Error("staged over a directory")
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), "."+enrollmentFile) {
			t.Errorf("%s was left", entry.Name())
		}
	}
	if err := (&Store{Dir: dir}).StageEnrollment(Enrollment{}); err == nil {
		t.Error("staged by a store that holds no directory")
	}
}

// One that cannot take its name is gone as Stage answers, since an install may
// have let the directory go by the time it removes what it did not stage.
func TestAnEnrollmentThatCannotBeStagedIsNotLeft(t *testing.T) {
	dir := t.TempDir()
	must(t, os.Chmod(dir, 0o700)) // Whatever the umask.
	held, err := Hold(dir)
	must(t, err)
	u, err := held.WriteEnrollment(Enrollment{EnrollmentID: "enr", PreauthKey: "key"})
	must(t, err)
	must(t, os.Mkdir(filepath.Join(dir, enrollmentFile), 0o700))
	if err := u.Stage(); err == nil {
		t.Error("staged over a directory")
	}
	must(t, held.Close())
	u.Remove()
	entries, err := os.ReadDir(dir)
	must(t, err)
	if len(entries) != 1 || entries[0].Name() != enrollmentFile {
		t.Errorf("the directory has %v, want only what was in the way", entries)
	}
}

// An enrollment that is written and not staged is an unfinished file, which no
// daemon reads. There is one at most, whoever left another, and none once an
// enrollment is cleared.
func TestAnEnrollmentThatIsNotStagedYetIsAnUnfinishedFile(t *testing.T) {
	dir := t.TempDir()
	must(t, os.Chmod(dir, 0o700)) // Whatever the umask.
	held, err := Hold(dir)
	must(t, err)
	defer held.Close()
	unfinished := func() (names []string) {
		t.Helper()
		entries, err := os.ReadDir(dir)
		must(t, err)
		for _, entry := range entries {
			if Unfinished(entry.Name()) {
				names = append(names, entry.Name())
			}
		}
		return names
	}
	leave := func() {
		must(t, os.WriteFile(filepath.Join(dir, ".enrollment.json.77"), []byte("{}"), 0o600))
		must(t, os.Symlink(filepath.Join(dir, ".status.json.77"), filepath.Join(dir, ".enrollment.json.78")))
	}
	// The store makes no directory, so none by such a name is its own.
	for _, name := range []string{".enrollment.json.79", ".enrollment.json.80/in it"} {
		must(t, os.MkdirAll(filepath.Join(dir, name), 0o700))
	}
	theirs := []string{".enrollment.json.79", ".enrollment.json.80", ".status.json.77"}
	must(t, os.WriteFile(filepath.Join(dir, ".status.json.77"), nil, 0o600))

	leave()
	u, err := held.WriteEnrollment(Enrollment{EnrollmentID: "enr", PreauthKey: "key"})
	must(t, err)
	if got := unfinished(); len(got) != len(theirs)+1 || slices.Contains(got, ".enrollment.json.77") || slices.Contains(got, ".enrollment.json.78") {
		t.Errorf("unfinished files: %q, want the one written and %q", got, theirs)
	}
	if _, err := held.LoadEnrollment(); !IsNoEnrollment(err) {
		t.Errorf("LoadEnrollment = %v before it is staged", err)
	}
	must(t, u.Stage())
	u.Remove()
	if got, err := held.LoadEnrollment(); err != nil || got.EnrollmentID != "enr" {
		t.Errorf("LoadEnrollment = %v, %v once it is staged", got, err)
	}

	u, err = held.WriteEnrollment(Enrollment{EnrollmentID: "another", PreauthKey: "key"})
	must(t, err)
	u.Remove()
	if got, err := held.LoadEnrollment(); err != nil || got.EnrollmentID != "enr" || !slices.Equal(unfinished(), theirs) {
		t.Errorf("LoadEnrollment = %v, %v, with %q, once another is given up", got, err, unfinished())
	}

	for name, store := range map[string]*Store{"held": held, "by its path": {Dir: dir}} {
		leave()
		must(t, store.ClearEnrollment())
		if got := unfinished(); !slices.Equal(got, theirs) {
			t.Errorf("%s: %q are left, want %q", name, got, theirs)
		}
		if _, err := os.Stat(filepath.Join(dir, ".enrollment.json.80", "in it")); err != nil {
			t.Errorf("%s: what is in a directory that is not the store's: %v", name, err)
		}
	}
}
