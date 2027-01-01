package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
)

const remedy = "Do this"

// listed is every name under dir.
func listed(t *testing.T, dir string) []string {
	t.Helper()
	var names []string
	err := filepath.WalkDir(dir, func(path string, _ os.DirEntry, err error) error {
		names = append(names, strings.TrimPrefix(path, dir))
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return names
}

// kept is a state directory with something by every name the client keeps, and
// two of another program's.
func kept(t *testing.T) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(dir, 0o711); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"tailscale/profile-data/1", "jobs", "sessions"} {
		if err := os.MkdirAll(filepath.Join(dir, name), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	names := append(Names(), "tailscale/tailscaled.state", "tailscale/profile-data/1/some", "jobs/1", "sessions/1")
	for _, name := range names {
		// The locks are made by what takes them, and say here that nothing was.
		if !strings.HasSuffix(name, ".lock") {
			if err := os.WriteFile(filepath.Join(dir, name), []byte("{}"), 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	return dir
}

// starts is each way a node with an interface takes its directory, and the
// question beforehand. ran reports that it got as far as having it.
func starts(dir string) map[string]func() (ran bool, err error) {
	return map[string]func() (bool, error){
		"ExclusiveForRoot": func() (ran bool, err error) {
			err = ExclusiveForRoot(dir, remedy, func(*Store) (func(func()), error) { ran = true; return nil, nil })
			return ran, err
		},
		"OccupyForRoot": func() (bool, error) {
			release, err := OccupyForRoot(dir, remedy)
			if err != nil {
				return false, err
			}
			release()
			return true, nil
		},
		"CheckRootsStart": func() (bool, error) {
			err := CheckRootsStart(dir, remedy)
			return err == nil, err
		},
	}
}

// Each thing the client keeps that is not root's refuses the start, by name,
// with a code nothing starts the daemon again on, and with nothing made or
// written. The question beforehand answers the same.
func TestAStartWithAnInterfaceTakesOnlyWhatIsRoots(t *testing.T) {
	const user = 4242
	theirs := append(Names(), "tailscale", "tailscale/tailscaled.state", "tailscale/profile-data", "tailscale/profile-data/1/some")
	for _, name := range theirs {
		dir := kept(t)
		at := filepath.Join(dir, name)
		if strings.HasSuffix(name, ".lock") {
			if err := os.WriteFile(at, nil, 0o600); err != nil {
				t.Fatal(err)
			}
		}
		before := listed(t, dir)
		back := AsRootOnLinux(func(path string, _ uint32) uint32 {
			if path == at {
				return user
			}
			return 0
		})
		t.Cleanup(back)
		for how, start := range starts(dir) {
			ran, err := start()
			if ran || !errors.Is(err, ErrStateNotRoots) {
				t.Errorf("%s with %s the user's = %t, %v, want ErrStateNotRoots", how, name, ran, err)
				continue
			}
			if code, _ := exitcodes.Of(err); code != exitcodes.Usage {
				t.Errorf("%s with %s the user's has the code %d, want %d", how, name, code, exitcodes.Usage)
			}
			if got := err.Error(); !strings.HasPrefix(got, at+" belongs to uid 4242, ") || !strings.HasSuffix(got, ". "+remedy+". Nothing in the directory was changed") {
				t.Errorf("%s with %s the user's says %q", how, name, got)
			}
			var other *OtherOwnerError
			if errors.As(err, &other) {
				t.Errorf("%s with %s the user's says the directory is", how, name)
			}
		}
		back()
		if after := listed(t, dir); !slices.Equal(before, after) {
			t.Errorf("with %s the user's the directory held %q and holds %q", name, before, after)
		}
	}
}

// A thing of the client's that is root's, and that its group or others may write
// to, refuses the start by name and mode. A link's own mode is nothing.
func TestAStartWithAnInterfaceTakesNothingOthersMayWriteTo(t *testing.T) {
	defer AsRootOnLinux(func(string, uint32) uint32 { return 0 })()
	for name, mode := range map[string]os.FileMode{"node.json": 0o602, "tailscale": 0o770, "tailscale/tailscaled.state": 0o620} {
		dir := kept(t)
		at := filepath.Join(dir, name)
		if err := os.Chmod(at, mode); err != nil {
			t.Fatal(err)
		}
		before := listed(t, dir)
		for how, start := range starts(dir) {
			ran, err := start()
			if code, _ := exitcodes.Of(err); ran || !errors.Is(err, ErrStateNotRoots) || code != exitcodes.Usage {
				t.Errorf("%s with %s of mode %o = %t, %v, want ErrStateNotRoots", how, name, mode, ran, err)
			} else if !strings.HasPrefix(err.Error(), fmt.Sprintf("%s may be written by more than root (mode %04o), ", at, mode)) {
				t.Errorf("%s with %s of mode %o says %q", how, name, mode, err)
			}
		}
		if after := listed(t, dir); !slices.Equal(before, after) {
			t.Errorf("the directory held %q and holds %q", before, after)
		}
	}
	dir := kept(t)
	if err := os.Symlink("nowhere", filepath.Join(dir, TSNetDir, "link")); err != nil {
		t.Fatal(err)
	}
	if err := CheckRootsStart(dir, remedy); err != nil {
		t.Errorf("CheckRootsStart with a link of root's = %v", err)
	}
}

// The lock is taken on the directory that was looked at, whatever its name has
// come to lead to, and the store knows that it has.
func TestAStartWithAnInterfaceLocksWhatItLookedAt(t *testing.T) {
	dir := kept(t)
	was, swapped := dir+".was", false
	t.Cleanup(func() { os.RemoveAll(was) })
	defer AsRootOnLinux(func(path string, _ uint32) uint32 {
		if path == filepath.Join(dir, TSNetDir) && !swapped {
			swapped = true
			if err := errors.Join(os.Rename(dir, was), os.Mkdir(dir, 0o711)); err != nil {
				t.Error(err)
			}
		}
		return 0
	})()
	ran := false
	err := ExclusiveForRoot(dir, remedy, func(store *Store) (func(func()), error) {
		ran = true
		if err := store.Held(); !errors.Is(err, ErrReplaced) {
			t.Errorf("Held = %v, want ErrReplaced", err)
		}
		return nil, nil
	})
	if _, made := os.Lstat(filepath.Join(was, lockFile)); err != nil || !ran || !swapped || made != nil {
		t.Errorf("the start = %t, %v, with the lock file in the directory that was looked at: %v", ran, err, made)
	}
}

// Another program's files in the directory are whoever's they are. Where
// everything of the client's is root's, the start has the directory.
func TestAStartWithAnInterfaceAsksNothingOfAnotherProgramsFiles(t *testing.T) {
	dir := kept(t)
	defer AsRootOnLinux(func(path string, _ uint32) uint32 {
		for _, name := range []string{"jobs", "sessions"} {
			if strings.HasPrefix(path, filepath.Join(dir, name)) {
				return 4242
			}
		}
		return 0
	})()
	for how, start := range starts(dir) {
		if ran, err := start(); !ran || err != nil {
			t.Errorf("%s = %t, %v, want the directory", how, ran, err)
		}
	}
}

// The directory itself: another account's is what it is to everything else that
// takes one, and the daemon's refusal of it keeps the code it has, which is
// none. One that is root's and that others may write in is refused too.
func TestAStartWithAnInterfaceOnADirectoryThatIsNotRootsAlone(t *testing.T) {
	dir := kept(t)
	before := listed(t, dir)
	back := AsRootOnLinux(func(string, uint32) uint32 { return 4242 })
	defer func() { back() }()
	for how, start := range starts(dir) {
		ran, err := start()
		var other *OtherOwnerError
		if ran || !errors.Is(err, ErrStateNotRoots) || !errors.As(err, &other) || other.UID != 4242 || other.Dir != dir {
			t.Errorf("%s of the user's directory = %t, %v, want ErrStateNotRoots and OtherOwnerError", how, ran, err)
		}
		if err != nil && !strings.HasPrefix(err.Error(), dir+" belongs to uid 4242, ") {
			t.Errorf("%s of the user's directory says %q", how, err)
		}
		if code, fatal := exitcodes.Of(err); fatal != (how == "OccupyForRoot") || fatal && code != exitcodes.Usage {
			t.Errorf("%s of the user's directory has the code %d, %t", how, code, fatal)
		}
	}
	back()
	back = AsRootOnLinux(func(string, uint32) uint32 { return 0 })
	for _, mode := range []os.FileMode{0o770, 0o720, 0o707, 0o702} {
		if err := os.Chmod(dir, mode); err != nil {
			t.Fatal(err)
		}
		for how, start := range starts(dir) {
			if ran, err := start(); ran || !errors.Is(err, ErrOpenDir) {
				t.Errorf("%s of a directory with mode %o = %t, %v, want ErrOpenDir", how, mode, ran, err)
			}
		}
	}
	if after := listed(t, dir); !slices.Equal(before, after) {
		t.Errorf("the directory held %q and holds %q", before, after)
	}
}

// The question makes no directory, and a start makes the one it has. A link is
// followed by what follows one without an interface, and by nothing else.
func TestAStartWithAnInterfaceOnADirectoryThatIsMissingOrALink(t *testing.T) {
	defer AsRootOnLinux(func(string, uint32) uint32 { return 0 })()
	dir := filepath.Join(t.TempDir(), "state")
	if err := CheckRootsStart(dir, remedy); err != nil {
		t.Errorf("CheckRootsStart of a directory that is not there = %v", err)
	}
	if _, err := os.Lstat(dir); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("after CheckRootsStart the directory is there: %v", err)
	}
	link, nowhere := filepath.Join(t.TempDir(), "link"), filepath.Join(t.TempDir(), "link")
	for from, to := range map[string]string{link: kept(t), nowhere: dir} {
		if err := os.Symlink(to, from); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{link, nowhere} {
		for _, how := range []string{"CheckRootsStart", "ExclusiveForRoot"} {
			if ran, err := starts(name)[how](); ran || !errors.Is(err, ErrLinkedDir) {
				t.Errorf("%s by a link to %s = %t, %v, want ErrLinkedDir", how, name, ran, err)
			}
		}
	}
	if ran, err := starts(link)["OccupyForRoot"](); !ran {
		t.Errorf("OccupyForRoot by a link = %v", err)
	}
	for how, start := range starts(dir) {
		if ran, err := start(); !ran {
			t.Errorf("%s of a directory that is not there = %v", how, err)
		}
	}
}

// The rule is for root on Linux. Elsewhere, and for any other account, what
// takes the directory is what it is without an interface.
func TestOnlyRootOnLinuxIsHeldToWhatIsRoots(t *testing.T) {
	dir := kept(t)
	for name, tc := range map[string]struct {
		linux   bool
		account int
	}{"root on another system": {false, 0}, "another account": {true, 4243}} {
		back := AsRootOnLinux(func(path string, _ uint32) uint32 {
			if path == dir {
				return uint32(tc.account)
			}
			return 4242
		})
		onLinux = tc.linux
		account := As(tc.account)
		for how, start := range starts(dir) {
			if ran, err := start(); !ran {
				t.Errorf("%s: %s = %v, want the directory", name, how, err)
			}
		}
		account()
		back()
	}
}

// A name in the engine's directory may be another account's choice, and does not
// get to move the cursor of whoever reads the error.
func TestAStartWithAnInterfaceShowsANameWithNoControls(t *testing.T) {
	dir := kept(t)
	if err := os.WriteFile(filepath.Join(dir, TSNetDir, "a\x1b[2J"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	defer AsRootOnLinux(func(path string, _ uint32) uint32 {
		if strings.Contains(path, "\x1b") {
			return 4242
		}
		return 0
	})()
	if err := CheckRootsStart(dir, remedy); !errors.Is(err, ErrStateNotRoots) || strings.Contains(err.Error(), "\x1b") {
		t.Errorf("CheckRootsStart = %q", err)
	}
}

// What cannot be looked at is an error, and no pass.
func TestAStartWithAnInterfaceOnWhatCannotBeLookedAt(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads every directory")
	}
	dir := kept(t)
	closed := filepath.Join(dir, TSNetDir, "a\x1b[2J")
	if err := os.Mkdir(closed, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(closed, 0o700) })
	before := len(Names())
	defer AsRootOnLinux(func(string, uint32) uint32 { return 0 })()
	for how, start := range starts(dir) {
		if ran, err := start(); ran || !errors.Is(err, os.ErrPermission) || errors.Is(err, ErrStateNotRoots) || strings.Contains(err.Error(), "\x1b") {
			t.Errorf("%s of %d names and a directory nobody can read = %t, %q, want the system's own error", how, before, ran, err)
		}
	}
}

// What a running daemon takes away just as it is looked at is missing, and no
// reason to refuse: a directory between the look at it and its opening, and a
// name between its being read and the look at it.
func TestTheQuestionTakesWhatHasJustGoneForMissing(t *testing.T) {
	for _, how := range []string{"CheckRootsStart", "ExclusiveForRoot", "OccupyForRoot"} {
		dir := kept(t)
		engine := filepath.Join(dir, TSNetDir)
		for _, name := range []string{"first", "second"} {
			if err := os.WriteFile(filepath.Join(engine, name), nil, 0o600); err != nil {
				t.Fatal(err)
			}
		}
		gone := map[string]string{
			filepath.Join(engine, "first"):        filepath.Join(engine, "second"),
			filepath.Join(engine, "profile-data"): filepath.Join(engine, "profile-data"),
		}
		asked := 0
		back := AsRootOnLinux(func(path string, _ uint32) uint32 {
			if take, ok := gone[path]; ok {
				asked++
				if err := os.RemoveAll(take); err != nil {
					t.Error(err)
				}
			}
			return 0
		})
		ran, err := starts(dir)[how]()
		back()
		if !ran || asked != len(gone) {
			t.Errorf("%s = %t, %v, with %d of %d taken away", how, ran, err, asked, len(gone))
		}
	}
}

// The question may be asked of a directory a daemon is running on: while the
// daemon has the lock, and while its files and the engine's are being replaced.
func TestTheQuestionIsAskedBesideARunningDaemon(t *testing.T) {
	dir := kept(t)
	defer AsRootOnLinux(func(string, uint32) uint32 { return 0 })()
	err := ExclusiveForRoot(dir, remedy, func(store *Store) (func(func()), error) {
		stop, stopped := make(chan struct{}), make(chan error, 2)
		write := func(one func(n int) error) {
			for n := 0; ; n++ {
				select {
				case <-stop:
					stopped <- nil
					return
				default:
					if err := one(n); err != nil {
						stopped <- err
						return
					}
				}
			}
		}
		go write(func(n int) error { return store.SaveStatus(Status{Revision: int64(n), WrittenAt: time.Now()}) })
		engine := filepath.Join(dir, TSNetDir)
		go write(func(int) error {
			part := filepath.Join(engine, "part", "of")
			if err := os.MkdirAll(part, 0o700); err != nil {
				return err
			}
			if err := os.WriteFile(filepath.Join(part, "it"), nil, 0o600); err != nil {
				return err
			}
			if err := os.Rename(filepath.Join(part, "it"), filepath.Join(engine, "tailscaled.state")); err != nil {
				return err
			}
			return os.RemoveAll(filepath.Join(engine, "part"))
		})
		for range 1000 {
			if err := CheckRootsStart(dir, remedy); err != nil {
				t.Errorf("CheckRootsStart beside a daemon that writes = %v", err)
				break
			}
		}
		close(stop)
		return nil, errors.Join(<-stopped, <-stopped)
	})
	if err != nil {
		t.Fatal(err)
	}
}
