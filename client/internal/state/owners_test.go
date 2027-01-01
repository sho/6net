package state

import (
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// What is asked about is the directory, every name the store uses and all that
// is under the engine's directory, each as it is and not as what it leads to.
// Nothing else in the directory counts.
func TestNotRootsNamesTheFirstThingThatIsNotRoots(t *testing.T) {
	const user = 4242
	dir := t.TempDir()
	in := func(name string) string { return filepath.Join(dir, name) }
	for _, name := range []string{"tailscale/profile-data/1", "jobs"} {
		if err := os.MkdirAll(in(name), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	linked := Names()[0]
	for _, name := range append(Names()[1:], "tailscale/profile-data/1/some", "jobs/file", "other") {
		if err := os.WriteFile(in(name), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for link, to := range map[string]string{linked: in("other"), "tailscale/link": in("jobs")} {
		if err := os.Symlink(to, in(link)); err != nil {
			t.Fatal(err)
		}
	}
	d, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	asked := func(theirs ...string) (string, uint32) {
		t.Helper()
		at, uid, err := NotRoots(d, func(path string, _ uint32) uint32 {
			for _, name := range theirs {
				if path == in(name) {
					return user
				}
			}
			return 0
		})
		if err != nil {
			t.Fatalf("NotRoots with %q the user's: %v", theirs, err)
		}
		return at, uid
	}

	counts := append(Names(), ".", "tailscale", "tailscale/link", "tailscale/profile-data", "tailscale/profile-data/1", "tailscale/profile-data/1/some")
	for _, name := range counts {
		if at, uid := asked(name); at != in(name) || uid != user {
			t.Errorf("with %s the user's: %q, uid %d", name, at, uid)
		}
	}
	if at, _ := asked("other", "jobs", "jobs/file"); at != "" {
		t.Errorf("with only others' names the user's: %q, want nothing", at)
	}
	if at, _ := asked(append(counts, "other")...); at != dir {
		t.Errorf("with everything the user's: %q, want the directory first", at)
	}

	// The system's own word, where no other is given.
	var st unix.Stat_t
	if err := unix.Stat(dir, &st); err != nil {
		t.Fatal(err)
	}
	want := dir
	if st.Uid == 0 {
		want = ""
	}
	if at, uid, err := NotRoots(d, nil); err != nil || at != want || uid != st.Uid {
		t.Errorf("NotRoots by the system's word = %q, uid %d, %v, want %q, uid %d", at, uid, err, want, st.Uid)
	}
}

// What is missing is nobody's, and what cannot be looked into is an error and
// not root's.
func TestNotRootsOfWhatIsMissingOrCannotBeRead(t *testing.T) {
	dir := t.TempDir()
	d, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	roots := func(string, uint32) uint32 { return 0 }
	if at, _, err := NotRoots(d, roots); err != nil || at != "" {
		t.Errorf("NotRoots of an empty directory = %q, %v", at, err)
	}
	if os.Geteuid() == 0 {
		t.Skip("root reads every directory")
	}
	if err := os.Mkdir(filepath.Join(dir, TSNetDir), 0); err != nil {
		t.Fatal(err)
	}
	if at, _, err := NotRoots(d, roots); err == nil {
		t.Errorf("NotRoots with an engine's directory nobody can read = %q, want an error", at)
	}
}

// A name that cannot be looked at is an error, and not root's.
func TestNotRootsOfANameThatCannotBeLookedAt(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root looks at every name")
	}
	dir := t.TempDir()
	engines := filepath.Join(dir, TSNetDir)
	if err := os.Mkdir(engines, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(engines, "some"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	// Its names can be read, and not looked up.
	if err := os.Chmod(engines, 0o400); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(engines, 0o700) })
	d, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if at, _, err := NotRoots(d, func(string, uint32) uint32 { return 0 }); err == nil {
		t.Errorf("NotRoots = %q, want an error", at)
	}
}
