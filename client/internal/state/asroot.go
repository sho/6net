package state

import (
	"errors"
	"fmt"
	"os"
	"runtime"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/terminal"
)

// ErrStateNotRoots reports a start of a node with an interface, by root on
// Linux, on a state directory that is not root's, or in which something this
// program keeps is not, or may be written by its group or others. Such a node
// starts only where all of it is root's (NotRoots) and root's alone to write.
//
// Nothing is made or written by a start that is refused with it. What is
// another program's in the directory is not asked about.
var ErrStateNotRoots = errors.New("a node with an interface runs as root and starts only on a state directory in which all that the client keeps is root's, and nobody else's to write")

// notRootsError is ErrStateNotRoots with the first thing that is not root's,
// whose it is, and what to do. It says no more of the directory than that.
type notRootsError struct {
	at  string
	uid uint32
	// mode is that of a thing that is root's and that others may write to.
	mode   uint32
	remedy string
	// other is set where that thing is the state directory itself, which is
	// what every other taking of the directory says of one.
	other *OtherOwnerError
}

func (e *notRootsError) Error() string {
	// A name under the engine's directory may be another account's choice.
	if e.uid == 0 {
		return fmt.Sprintf("%s may be written by more than root (mode %04o), and %v. Take that away with `chmod go-w`. Nothing in the directory was changed", terminal.Text(e.at), e.mode, ErrStateNotRoots)
	}
	return fmt.Sprintf("%s belongs to uid %d, and %v. %s. Nothing in the directory was changed", terminal.Text(e.at), e.uid, ErrStateNotRoots, e.remedy)
}

func (e *notRootsError) Is(target error) bool { return target == ErrStateNotRoots }

func (e *notRootsError) Unwrap() error {
	if e.other == nil {
		return nil
	}
	return e.other
}

// onLinux is whether this is the system the rule is for. A test stands in
// another.
var onLinux = runtime.GOOS == "linux"

// whose says whose the thing at a path is, from what the system says. A test
// stands in another: a file cannot be given away without being root.
var whose = func(_ string, uid uint32) uint32 { return uid }

// AsRootOnLinux makes every check here answer as it would to root on Linux,
// with owner to say whose each path is, until the function it returns is
// called. It is for a test, like As. No command calls it.
func AsRootOnLinux(owner func(path string, uid uint32) uint32) (back func()) {
	account, system, owners := As(0), onLinux, whose
	onLinux, whose = true, owner
	return func() {
		account()
		onLinux, whose = system, owners
	}
}

// rootsStart is whether a start with an interface is held to ErrStateNotRoots:
// by root, on Linux. Another account is refused an interface anyway, and macOS
// has no service user.
func rootsStart() bool { return onLinux && euid() == 0 }

// rootsAlone is the error a start with an interface is refused with for the
// open state directory d, or nil: the directory is root's, is writable by
// nobody else (ErrOpenDir), and so is everything the client keeps in it. A
// link's own mode says nothing, and is not asked.
//
// One look is enough of what is in the directory. Once it has passed, nobody but
// root can add a name to the directory or to one under the engine's, take one
// out, put another thing in a name's place or open a file there to write to it.
// So a start looks before it takes the lock, which would leave a file there, and
// goes on from what it found. It is not a look at what is outside: where a link
// of root's leads, and who may rename the directory itself.
func rootsAlone(d *os.File, remedy string) error {
	at, st, err := firstKept(d, func(at string, st *unix.Stat_t) bool {
		return whose(at, st.Uid) != 0 || st.Mode&unix.S_IFMT != unix.S_IFLNK && st.Mode&0o022 != 0
	})
	if err != nil {
		// A name under the engine's directory may be another account's choice.
		if of := new(os.PathError); errors.As(err, &of) {
			err = &os.PathError{Op: of.Op, Path: terminal.Text(of.Path), Err: of.Err}
		}
		return fmt.Errorf("whose everything in the state directory is could not be told: %w", err)
	}
	if at == "" {
		return nil
	}
	refused := &notRootsError{at: at, uid: whose(at, st.Uid), mode: uint32(st.Mode) & 0o7777, remedy: remedy}
	if at == d.Name() {
		if refused.uid == 0 {
			return ErrOpenDir
		}
		refused.other = &OtherOwnerError{Dir: at, UID: int(refused.uid)}
	}
	return exitcodes.Wrap(exitcodes.Usage, refused)
}

// openForRoot is OpenFit, and rootsAlone where that applies. A directory that
// is another account's is ErrStateNotRoots too, and still the OtherOwnerError
// that OpenFit says, with no exit code, as OpenFit gives it none.
func openForRoot(dir, remedy string) (*os.File, error) {
	d, err := OpenFit(dir)
	if !rootsStart() {
		return d, err
	}
	var other *OtherOwnerError
	if errors.As(err, &other) {
		return nil, &notRootsError{at: dir, uid: uint32(other.UID), remedy: remedy, other: other}
	}
	if err != nil {
		return nil, err
	}
	if err := rootsAlone(d, remedy); err != nil {
		d.Close()
		return nil, err
	}
	return d, nil
}

// CheckRootsStart is the error that ExclusiveForRoot would refuse the
// directory with, lock aside, found by the same look. It takes no lock and
// makes and writes nothing, so it may be asked while a daemon runs on the
// directory. A directory that is not there is nil, since ExclusiveForRoot makes
// it, and so is every directory where the rule does not apply (rootsStart).
func CheckRootsStart(dir, remedy string) error {
	if !rootsStart() {
		return nil
	}
	d, err := openForRoot(dir, remedy)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	return d.Close()
}

// ExclusiveForRoot is ExclusiveUntil for a daemon with an interface. By root on
// Linux it also refuses, with ErrStateNotRoots, a directory in which something
// the client keeps is not root's, before the lock file is made and before
// anything there is written. remedy is the sentence that says what to do.
func ExclusiveForRoot(dir, remedy string, fn func(*Store) (after func(letGo func()), err error)) error {
	return exclusiveUntil(dir, func(dir string) (*os.File, error) { return openForRoot(dir, remedy) }, fn)
}

// OccupyForRoot is Occupy for a node with an interface. By root on Linux it
// refuses a directory that is not root's, or in which something the client
// keeps is not (ErrStateNotRoots), and one that its group or others may write
// in (ErrOpenDir), before the lock file is made. Nothing else of the directory
// is asked, as Occupy asks nothing.
func OccupyForRoot(dir, remedy string) (release func(), err error) {
	_, release, err = occupy(dir, 0, func(d *os.File) error {
		if !rootsStart() {
			return nil
		}
		return rootsAlone(d, remedy)
	})
	return release, err
}
