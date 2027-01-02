package supervise

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"

	"github.com/sho/6net/client/internal/terminal"
	"golang.org/x/sys/unix"
)

// ErrUnitNotAFile is something other than a regular file at the path of the service's
// file, the unit or the property list: a link, whatever it leads to, a pipe, a
// directory, a device or a socket.
//
// The service's file is a regular file at its own path. A new one is put there under
// that name whole (placeUnit), which would take a link away, and through a link it cannot
// be written whole.
var ErrUnitNotAFile = errors.New("the service's file is not a regular file")

// The errors here say what has to be put right, and not which command to run after it:
// that is for the program that was asked to install, to uninstall or to leave.

// unitIsAFile refuses anything but a regular file at the service's path, for an install.
// Nothing there is nil.
func (o Options) unitIsAFile(path string) error {
	info, err := os.Lstat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if err = notAFile(path, info); err == nil {
		return nil
	}
	return fmt.Errorf("%w. %s", err, o.instead(path, info))
}

// instead is what puts right what is at the service's path, info, and is no file.
func (o Options) instead(path string, info fs.FileInfo) string {
	if info.Mode()&fs.ModeSymlink == 0 {
		return "Take away what is there"
	}
	to, err := os.Stat(path)
	switch {
	case err != nil || !to.Mode().IsRegular():
		return "Remove the link"
	case o.linksToAnother(path):
		return "The link leads to another service's file: remove the link, and put no copy of that file there, which would start the other's program under this name"
	}
	return "Put a copy of the file there in place of the link"
}

// launchdReads is where launchd reads property lists from.
var launchdReads = []string{"/Library/LaunchDaemons", "/System/Library/LaunchDaemons", "/Library/LaunchAgents", "/System/Library/LaunchAgents"}

// linksToAnother says whether the link at the service's path leads to a file in a
// directory the supervisor itself reads services from.
func (o Options) linksToAnother(path string) bool {
	to, err := filepath.EvalSymlinks(path)
	return err == nil && o.readsServicesFrom(path, filepath.Dir(to))
}

// readsServicesFrom says whether in, which has no link in it, is a directory the
// supervisor reads services from: the one the service's path is in among them.
func (o Options) readsServicesFrom(path, in string) bool {
	return slices.ContainsFunc(o.serviceDirs(path), func(dir string) bool {
		dir, err := filepath.EvalSymlinks(dir)
		return err == nil && dir == in
	})
}

// serviceDirs are the directories the supervisor reads services from, the one the
// service's path is in first.
func (o Options) serviceDirs(path string) []string {
	dirs, reads := []string{filepath.Dir(path)}, launchdReads
	if o.GOOS == "linux" {
		reads = unitLoadPath
	}
	for _, dir := range reads {
		dirs = append(dirs, filepath.Join(o.Root, dir))
	}
	return dirs
}

// notAFile is nil where info, of what is at path, is a regular file's, and otherwise
// says what is there.
func notAFile(path string, info fs.FileInfo) error {
	var is string
	switch mode := info.Mode(); {
	case mode.IsRegular():
		return nil
	case mode&fs.ModeSymlink != 0:
		to, err := os.Readlink(path)
		if err != nil {
			return err
		}
		is = fmt.Sprintf("a link to %q", to)
	case mode.IsDir():
		is = "a directory"
	case mode&fs.ModeNamedPipe != 0:
		is = "a pipe"
	case mode&fs.ModeSocket != 0:
		is = "a socket"
	case mode&fs.ModeDevice != 0:
		is = "a device"
	default:
		is = "neither a file nor a link"
	}
	return fmt.Errorf("%w: %s is %s. The service's file has to be a regular file at that path itself", ErrUnitNotAFile, terminal.Text(path), is)
}

// openNow opens the file at path to read it, with the flags how besides, and waits for
// nobody: not for who would write to a pipe, and not for a program that has a lease on the
// file (fcntl(2), F_SETLEASE), which the system asks to let go.
func openNow(path string, how int) (*os.File, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|unix.O_NONBLOCK|unix.O_NOCTTY|how, 0)
	if errors.Is(err, unix.EAGAIN) {
		return nil, fmt.Errorf("another program has a lease on it, and has been asked to let go of it. Try again in a moment: %w", err)
	}
	return f, err
}

// readUnit reads the service's file. It follows no link at path, and where something
// other than a regular file is there it is ErrUnitNotAFile, with nothing opened that
// waits for another program.
func readUnit(path string) ([]byte, error) { return readUnitBy(path, os.Lstat, unix.O_NOFOLLOW) }

// readUnitLed is readUnit for the commands that write nothing at path: a link there is
// followed, and what it leads to is held to the same.
func readUnitLed(path string) ([]byte, error) { return readUnitBy(path, os.Stat, 0) }

func readUnitBy(path string, look func(string) (fs.FileInfo, error), how int) ([]byte, error) {
	// A device may act on being opened, and a pipe gives whoever writes to it a reader.
	info, err := look(path)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, notRead(path, info)
	}
	f, err := openNow(path, how)
	if errors.Is(err, unix.ELOOP) {
		return nil, fmt.Errorf("%w: %s has become a link since it was looked at. Take away what is there", ErrUnitNotAFile, terminal.Text(path))
	}
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if info, err = f.Stat(); err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, notRead(path, info)
	}
	return io.ReadAll(f)
}

// notRead is notAFile for what was found where the service's file is read. What a link
// leads to is said as the link.
func notRead(path string, info fs.FileInfo) error {
	if at, err := os.Lstat(path); err == nil && !at.Mode().IsRegular() {
		info = at
	}
	return fmt.Errorf("%w. Take away what is there", notAFile(path, info))
}

// unitDirTakesAFile refuses a directory of the supervisor's that no file can be put in,
// one on a file system that is read-only among them. One that is not there is made.
func unitDirTakesAFile(dir string) error {
	err := unix.Access(dir, unix.W_OK)
	if err == nil || errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	return fmt.Errorf("the service's file cannot be written in %s: %w", terminal.Text(dir), err)
}

// unitCanBeReplaced refuses a service's file that something is mounted on: no other file
// can be given its name, so the new one could only be written into it.
func unitCanBeReplaced(path string) error {
	if !unitMountedOn(path) {
		return nil
	}
	return fmt.Errorf("the service's file %s is itself a mount point, and cannot be replaced whole: %w. Take the mount away, so that the file is one in its directory", terminal.Text(path), unix.EBUSY)
}

// unitDirLinksAFile refuses a directory in which a file cannot be given a second name,
// which is how the service's file is put there where none was (placeUnit). It makes a
// file there and takes it away. One that is not there is made later, and not asked about.
func unitDirLinksAFile(path string) error {
	dir := filepath.Dir(path)
	f, err := newUnit(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("the service's file cannot be written in %s: %w", terminal.Text(dir), err)
	}
	defer f.Close()
	defer os.Remove(f.Name())
	// Of the names clearUnits knows, should this be killed between the two.
	second := f.Name() + "0"
	if err := linkUnit(f.Name(), second); err != nil {
		err = fmt.Errorf("a file in %s cannot be given a second name (a hard link), and that is how the service's file is put in place whole where there is none: %w", terminal.Text(dir), err)
		// What a file system that has no hard links answers, or one link to a file. A
		// full disk, say, is another matter.
		if errors.Is(err, unix.EPERM) || errors.Is(err, unix.EMLINK) || errors.Is(err, errors.ErrUnsupported) {
			err = fmt.Errorf("%w. The file system there has to support hard links", err)
		}
		return err
	}
	os.Remove(second)
	return nil
}

// Stood in for by the tests: whether something is mounted on the service's file, what
// gives a file its name, what writes the text, and what puts the file, and then the
// directory with its name, on disk.
var (
	unitMountedOn = mountedOn
	linkUnit      = os.Link
	writeUnitText = func(f *os.File, text []byte) error { _, err := f.Write(text); return err }
	syncUnit      = (*os.File).Sync
)

// unsynced is a service's file that is in place, whole, in a directory that could not be
// put on disk: until the system does that in its own time, the earlier file is what a
// machine that loses its power comes back with.
type unsynced struct{ error }

// placeUnit puts the service's file at path, whole or not at all: what is there is the
// earlier file or the new one, at every moment and after any error but unsynced.
//
// It is written beside path, under a name that is no unit's (ours), and put on
// disk before it has the service's name. replaces is whether a file was there when the
// install looked. Where none was the new file is linked to the name, which fails where
// the name has come to be since, so a unit masked meanwhile stays masked. A file system
// that links no files is that error, and not a reason to go another way.
//
// Where one was, the name is looked at again and the new file renamed to it. A link made
// by hand between that look and the rename is replaced. `systemctl mask` makes none
// where a file is.
func placeUnit(path string, text []byte, mode os.FileMode, replaces bool) error {
	dir := filepath.Dir(path)
	clearUnits(path)
	f, err := newUnit(path)
	if err != nil {
		return err
	}
	defer f.Close()
	defer os.Remove(f.Name())
	if err := writeUnitText(f, text); err != nil {
		return err
	}
	if err := f.Chmod(mode); err != nil {
		return err
	}
	if err := syncUnit(f); err != nil {
		return err
	}
	if replaces {
		info, err := os.Lstat(path)
		if err == nil {
			err = notAFile(path, info)
		}
		if replaces = !errors.Is(err, fs.ErrNotExist); replaces && err != nil {
			return err
		}
	}
	if replaces {
		err = os.Rename(f.Name(), path)
	} else {
		err = linkUnit(f.Name(), path)
	}
	if err != nil {
		return err
	}
	d, err := os.Open(dir)
	if err == nil {
		defer d.Close()
		err = syncUnit(d)
	}
	if err != nil {
		return unsynced{err}
	}
	return nil
}

// newUnit makes the file placeUnit writes in. It is held until it has the service's name,
// and then closed: clearUnits leaves it alone. Another install may clear it between its
// making and its lock, so one that is not there once it is held, or that another holds, is
// made again. Where the file system has no locks nothing clears it.
func newUnit(path string) (*os.File, error) {
	for try := 0; ; try++ {
		f, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".")
		if err != nil {
			return nil, err
		}
		if err = flockUnit(f); err != unix.EWOULDBLOCK {
			if _, err = os.Lstat(f.Name()); err == nil {
				return f, nil
			}
		}
		os.Remove(f.Name())
		f.Close()
		if try == 100 {
			return nil, err
		}
	}
}

// ours matches the names placeUnit writes under for the service's file base. It begins
// with a dot and ends in digits, so it is the name of no unit and of no
// directory of drop-ins, and does not end as a property list's does.
func ours(base string) *regexp.Regexp {
	return regexp.MustCompile(`^\.` + regexp.QuoteMeta(base) + `\.[0-9]+$`)
}

// clearUnits removes what an install that was killed left beside the service's file. One
// that another install is writing is locked, and is left alone, and so is everything
// where the file system has no locks. Nothing waits on it: what cannot be cleared stays.
func clearUnits(path string) {
	dir, name := filepath.Dir(path), ours(filepath.Base(path))
	entries, _ := os.ReadDir(dir)
	for _, entry := range entries {
		if !entry.Type().IsRegular() || !name.MatchString(entry.Name()) {
			continue
		}
		left := filepath.Join(dir, entry.Name())
		f, err := os.OpenFile(left, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
		if err != nil {
			continue
		}
		if flockUnit(f) == nil {
			os.Remove(left)
		}
		f.Close()
	}
}

func flockUnit(f *os.File) error {
	for {
		if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != unix.EINTR {
			return err
		}
	}
}
