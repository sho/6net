package state

import (
	"errors"
	"os"
	"path/filepath"
	"slices"

	"golang.org/x/sys/unix"
)

// NotRoots answers the first thing the daemon opens in the open state
// directory dir that is not root's, by its path, and whose it is, and "" where
// everything is root's.
//
// It asks of the directory itself, of every name the store keeps something by
// (Names), and of the engine's directory (TSNetDir) with everything under it.
// Each is asked about as it is and not as what it leads to, so a link is its
// own owner's. What is missing is nobody's. Any other name in the directory is
// one the daemon does not open, and is not asked about.
//
// Whose they are is all it answers. It says nothing of who may write to them, of
// a file's other names, of where a link of root's leads, or of whether a thing is
// the file or the directory the daemon wants there. An install asks those of its
// own before it lets root's daemon have the directory.
//
// owner says whose the thing at a path is, from what the system says. Nil is
// the system's own word, which is the only one a real machine ever wants.
func NotRoots(dir *os.File, owner func(path string, uid uint32) uint32) (at string, uid uint32, err error) {
	if owner == nil {
		owner = whose
	}
	at, st, err := firstKept(dir, func(at string, st *unix.Stat_t) bool { return owner(at, st.Uid) != 0 })
	if err != nil || at == "" {
		return "", 0, err
	}
	return at, owner(at, st.Uid), nil
}

// firstKept is the first thing NotRoots asks about that is so, by its path, with
// what the system says of it, and "" where none is.
func firstKept(dir *os.File, is func(at string, st *unix.Stat_t) bool) (string, unix.Stat_t, error) {
	var first unix.Stat_t
	at, err := FirstOpened(dir, append(Names(), TSNetDir), func(at string, st *unix.Stat_t) (bool, error) {
		if !is(at, st) {
			return false, nil
		}
		first = *st
		return true, nil
	})
	return at, first, err
}

// FromADaemon is every name in the state directory that a daemon has to have
// run there for: what the daemon opens (Names, TSNetDir), but for an enrollment
// that waits for one and the lock file, which a command leaves too.
func FromADaemon() []string {
	names := slices.DeleteFunc(Names(), func(name string) bool { return name == enrollmentFile || name == lockFile })
	return append(names, TSNetDir)
}

// FirstOpened answers the path of the first thing that is answers yes for, of
// the open state directory dir itself, what is there by names, and everything
// under the engine's directory where that is one of them, and "" where there is
// none. is is told of each as it is, and not of what it leads to. What is
// missing is passed over.
func FirstOpened(dir *os.File, names []string, is func(path string, st *unix.Stat_t) (bool, error)) (string, error) {
	var st unix.Stat_t
	if err := fstatat(int(dir.Fd()), ".", &st); err != nil {
		return "", &os.PathError{Op: "stat", Path: dir.Name(), Err: err}
	}
	if yes, err := is(dir.Name(), &st); err != nil || yes {
		return dir.Name(), err
	}
	for _, name := range names {
		if at, err := firstAt(dir, name, name == TSNetDir, is); err != nil || at != "" {
			return at, err
		}
	}
	return "", nil
}

// firstAt is FirstOpened of name in the open directory in, and where under says
// so, of everything below it.
func firstAt(in *os.File, name string, under bool, is func(string, *unix.Stat_t) (bool, error)) (string, error) {
	at := filepath.Join(in.Name(), name)
	var st unix.Stat_t
	switch err := fstatat(int(in.Fd()), name, &st); {
	case errors.Is(err, os.ErrNotExist):
		return "", nil
	case err != nil:
		return "", &os.PathError{Op: "stat", Path: at, Err: err}
	}
	if yes, err := is(at, &st); err != nil || yes {
		return at, err
	}
	if !under || st.Mode&unix.S_IFMT != unix.S_IFDIR {
		return "", nil
	}
	fd, err := openat(int(in.Fd()), name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW)
	if errors.Is(err, os.ErrNotExist) {
		return "", nil // Gone since, which is missing.
	}
	if err != nil {
		return "", &os.PathError{Op: "open", Path: at, Err: err}
	}
	dir := os.NewFile(uintptr(fd), at)
	defer dir.Close()
	names, err := dir.Readdirnames(-1)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return "", err
	}
	slices.Sort(names)
	for _, name := range names {
		if at, err := firstAt(dir, name, true, is); err != nil || at != "" {
			return at, err
		}
	}
	return "", nil
}
