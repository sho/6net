package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/terminal"
)

// ErrStateNotRoots reports a start of a node with an interface, by root on
// Linux, on a state directory that is not root's, or in which something this
// program keeps is not, or may be written by its group or others, or is not what
// this program makes there. Such a node starts only where all of it is root's
// (NotRoots) and root's alone to write, where each name the store keeps
// something by (Names) is a plain file or is missing, and where the engine's
// directory (TSNetDir) is a directory or is missing.
//
// Nothing is made or written by a start that is refused with it. What is
// another program's in the directory is not asked about.
//
// It is said before anything else the directory could be refused for, with its
// own exit code, Usage, also where that would be one of three: that another
// program holds the directory (ErrBusy), that its lock file is not one this
// program made (LockFileError), and that the engine's state holds no identity
// (tsnode.ErrEngineState).
//
// The error is a NotRootsError (errors.As), which says what is at fault.
var ErrStateNotRoots = errors.New("a node with an interface runs as root and starts only on a state directory in which all that the client keeps is root's, and nobody else's to write")

// NotRootsFault is what is wrong with the thing a NotRootsError names.
type NotRootsFault int

const (
	// FaultOwner is a thing that belongs to another account than root.
	FaultOwner NotRootsFault = iota + 1
	// FaultWritable is a thing of root's that its group or others may write to.
	FaultWritable
	// FaultKind is a thing that is not what the client makes by that name: a
	// plain file, or a directory for the engine's. A link is one, whoever owns
	// it and wherever it leads.
	FaultKind
)

// NotRootsError is ErrStateNotRoots, with the first thing in the state directory
// that the start is refused for. It says no more of the directory than that.
//
// Where that thing is the directory itself, which then belongs to another
// account, the error is an OtherOwnerError as well, as it is from everything else
// that takes the directory.
type NotRootsError struct {
	// Path is the thing at fault. What is under the engine's directory may have
	// been named by another account, so Path can hold what a terminal acts on.
	// Error shows it without.
	Path string
	// Fault is what is wrong with it.
	Fault NotRootsFault
	// UID is the account it belongs to.
	UID int
	// Mode is what it is and who may write to it, for FaultWritable and
	// FaultKind. It is zero for FaultOwner.
	Mode os.FileMode

	// remedy is the sentence, without its full stop, that says what to do about
	// FaultOwner.
	remedy string
	// other is set where the thing is the state directory itself.
	other *OtherOwnerError
}

func (e *NotRootsError) Error() string {
	at := terminal.Text(e.Path)
	switch e.Fault {
	case FaultWritable:
		return fmt.Sprintf("%s may be written by more than root (mode %04o), and %v. Take that away with `chmod go-w`. Nothing in the directory was changed", at, e.Mode.Perm(), ErrStateNotRoots)
	case FaultKind:
		made := "plain file"
		if filepath.Base(e.Path) == TSNetDir {
			made = "directory"
		}
		todo := "Remove it"
		if e.Mode&os.ModeSymlink != 0 {
			// It may lead to the device's identity, which is then the thing to keep.
			todo = "Put the " + made + " itself there, or remove the link"
		}
		return fmt.Sprintf("%s is %s, and a node with an interface starts only where that is a %s, which the client makes itself, or is missing. %s. Nothing in the directory was changed", at, kindOf(e.Mode), made, todo)
	}
	return fmt.Sprintf("%s belongs to uid %d, and %v. %s. Nothing in the directory was changed", at, e.UID, ErrStateNotRoots, e.remedy)
}

func (e *NotRootsError) Is(target error) bool { return target == ErrStateNotRoots }

func (e *NotRootsError) Unwrap() error {
	if e.other == nil {
		return nil
	}
	return e.other
}

// modeOf is what a refusal says of st: who may read, write and run it, and
// which kind of thing it is, in the os package's bits. A device of either sort is
// os.ModeDevice alone, and the setuid, setgid and sticky bits are left out.
func modeOf(st *unix.Stat_t) os.FileMode {
	mode := os.FileMode(st.Mode & 0o777)
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG:
	case unix.S_IFDIR:
		mode |= os.ModeDir
	case unix.S_IFLNK:
		mode |= os.ModeSymlink
	case unix.S_IFIFO:
		mode |= os.ModeNamedPipe
	case unix.S_IFSOCK:
		mode |= os.ModeSocket
	default:
		mode |= os.ModeDevice
	}
	return mode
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
// nobody else (ErrOpenDir), and so is everything the client keeps in it. Each of
// the client's own names in d is what the client makes by it, or is missing. A
// link's own mode says nothing, and is not asked.
//
// One look is enough of what is in the directory. Once it has passed, nobody but
// root can add a name to the directory or to one under the engine's, take one
// out, put another thing in a name's place or open a file there to write to it.
// So a start looks before it takes the lock, which would leave a file there, and
// goes on from what it found. It is not a look at what is outside: where a link
// of root's under the engine's directory leads, and who may rename the directory
// itself.
func rootsAlone(d *os.File, remedy string) error {
	top := filepath.Clean(d.Name())
	fault := func(at string, st *unix.Stat_t) NotRootsFault {
		kind := st.Mode & unix.S_IFMT
		own := at != d.Name() && filepath.Dir(at) == top
		switch {
		case own && filepath.Base(at) == TSNetDir && kind != unix.S_IFDIR,
			own && filepath.Base(at) != TSNetDir && kind != unix.S_IFREG:
			return FaultKind
		case whose(at, st.Uid) != 0:
			return FaultOwner
		case kind != unix.S_IFLNK && st.Mode&0o022 != 0:
			return FaultWritable
		}
		return 0
	}
	at, st, err := firstKept(d, func(at string, st *unix.Stat_t) bool { return fault(at, st) != 0 })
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
	refused := &NotRootsError{Path: at, Fault: fault(at, &st), UID: int(whose(at, st.Uid)), remedy: remedy}
	if refused.Fault != FaultOwner {
		refused.Mode = modeOf(&st)
	}
	if at == d.Name() {
		if refused.Fault == FaultWritable {
			return ErrOpenDir
		}
		refused.other = &OtherOwnerError{Dir: at, UID: refused.UID}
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
		return nil, &NotRootsError{Path: dir, Fault: FaultOwner, UID: other.UID, remedy: remedy, other: other}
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

// ForSupervisor is err, which a daemon is refused its state directory with, with
// the exit code that says not to start it again, where only a person can mend the
// directory: its group or others may write in it (ErrOpenDir), it is named by a
// link (ErrLinkedDir), or it is another account's (OtherOwnerError) and the daemon
// has an interface.
//
// Without an interface another account's directory is left without a code, for
// the daemon to be started again: a volume that is mounted after the service has
// started is not there yet, and the directory in its place is root's. A daemon with
// an interface runs as root on Linux, and is not refused that one.
func ForSupervisor(err error, iface bool) error {
	var other *OtherOwnerError
	if !errors.Is(err, ErrOpenDir) && !errors.Is(err, ErrLinkedDir) && !(iface && errors.As(err, &other)) {
		return err
	}
	return exitcodes.Wrap(exitcodes.Usage, err)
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
// the client keeps is not as that says, before the lock file is made and before
// anything there is written. remedy is the sentence that says what to do about a
// thing of another account's.
func ExclusiveForRoot(dir, remedy string, fn func(*Store) (after func(letGo func()), err error)) error {
	return exclusiveUntil(dir, func(dir string) (*os.File, error) { return openForRoot(dir, remedy) }, fn)
}

// OccupyForRoot is Occupy for a node with an interface. By root on Linux it
// refuses a directory that is not root's, or in which something the client
// keeps is not as ErrStateNotRoots says, and one that its group or others may write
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
