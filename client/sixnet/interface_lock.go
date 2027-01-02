package sixnet

import (
	"errors"
	"fmt"
	"os"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"golang.org/x/sys/unix"
)

// ErrInterfaceBusy reports that another connector has the system interface:
// a daemon with an interface holds a lock for as long as it runs, one for
// the whole machine and not one for each state directory, since the host's
// routes and its resolver have one owner. Run returns it with
// exitcodes.Temporary, the same answer as a state directory that is held
// (state.ErrBusy): it clears when the other connector stops, so a supervisor
// may start the program again.
//
// Its sentence is the one that was returned before it had a type, so a
// caller that looked for those words in the error still finds them.
var ErrInterfaceBusy = errors.New("another connector owns the system interface")

// interfaceLockPath is the lock a daemon with an interface holds.
const interfaceLockPath = "/var/run/6net-interface.lock"

// interfaceFlock is the system's. A test stands in a file system that
// answers something else.
var interfaceFlock = unix.Flock

// interfaceNoLocks is the interface's lock on a file system that does not
// take locks. It is state.ErrNoLocks to a caller that asks (errors.Is), in
// words about the lock it is and not about the state directory.
type interfaceNoLocks struct {
	path string
	said error
}

func (e *interfaceNoLocks) Error() string {
	return fmt.Sprintf("the lock on the system interface, %s, is on a file system that does not take locks (flock), so nothing can tell whether another connector has the interface (the system said: %v). Run with --userspace, or where %s takes locks",
		e.path, e.said, e.path)
}

func (e *interfaceNoLocks) Is(target error) bool { return target == state.ErrNoLocks }

// holdInterface takes the lock a daemon with an interface holds at path,
// without waiting, and keeps it until release is called.
//
// What it answers says whether starting again can help, as the lock on a
// state directory does:
//
//   - held by another connector is ErrInterfaceBusy, with the exit code
//     Temporary: it is free once that connector has stopped;
//   - a file system that does not take locks is state.ErrNoLocks, with the
//     exit code Usage: it is as wrong on the next start as on this one;
//   - a lock file that cannot be opened, a link planted at its name among
//     them, is Usage for the same reason;
//   - anything else the system says is its own error, with no code.
//
// Before, every one of these but the third was one untyped sentence, "another
// connector owns the system interface", and the third was the system's bare
// error. Each ended a daemon with 1, which the unit `install` writes starts
// again every two seconds, to find the same thing where no start could mend
// it.
func holdInterface(path string) (release func(), err error) {
	lock, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
			"the lock on the system interface could not be opened, so nothing can tell whether another connector has the interface: %w. A daemon with an interface keeps that file, and it must be a plain file root can open", err))
	}
	for {
		err := interfaceFlock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB)
		switch {
		case err == nil:
			return func() {
				// Closing it is not enough: a command that is being started has it
				// open until it runs.
				interfaceFlock(int(lock.Fd()), unix.LOCK_UN)
				lock.Close()
			}, nil
		case err == unix.EINTR:
			continue
		}
		lock.Close()
		switch {
		case err == unix.EWOULDBLOCK:
			return nil, exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf(
				"%w: %s is held by a daemon that is running with an interface on this machine. Stop that daemon, or run this one with --userspace", ErrInterfaceBusy, path))
		case err == unix.ENOLCK, err == unix.ENOTSUP, err == unix.EOPNOTSUPP, err == unix.ENOSYS:
			return nil, exitcodes.Wrap(exitcodes.Usage, &interfaceNoLocks{path: path, said: err})
		default:
			return nil, fmt.Errorf("locking %s, the lock on the system interface: %w", path, err)
		}
	}
}
