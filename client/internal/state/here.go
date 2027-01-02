package state

import (
	"errors"
	"os"
	"sync"

	"golang.org/x/sys/unix"
)

// hereHeld is what this program holds of one directory. Its mutex is had for as long as
// a lock of that directory is taken or let go (take, held.release), so that locks is
// what this program has at every other moment: a refusal is its own doing where there
// are locks, and another's where there are none. The system may have less than that (refusal).
type hereHeld struct {
	sync.Mutex
	// locks are kept here and not only counted. An open file that nothing refers to is
	// closed as it is collected, and its lock goes with it: a node that its program
	// dropped without closing it has an engine that is still running in the directory.
	locks map[*held]struct{}
	// alone counts those of them that are exclusive.
	alone int
}

// hereDirs are the directories this program has asked for, as the system knows them, by
// device and inode: a directory has one whatever name led to it. None is taken out.
var hereDirs sync.Map

// hereOf is what this program holds of the open directory d.
func hereOf(d *os.File) (*hereHeld, error) {
	var st unix.Stat_t
	if err := unix.Fstat(int(d.Fd()), &st); err != nil {
		return nil, err
	}
	here, _ := hereDirs.LoadOrStore([2]uint64{uint64(st.Dev), uint64(st.Ino)}, &hereHeld{locks: map[*held]struct{}{}})
	return here.(*hereHeld), nil
}

// refusal is what the open directory d is refused with where this program has it
// exclusively, and nil where it does not. What the system has is not asked: a lock file
// that was removed, or a lock on the directory that was passed over, leaves this program
// with a hold that the system refuses nobody for. The mutex is the caller's.
func (h *hereHeld) refusal(d *os.File) error {
	if h.alone == 0 {
		return nil
	}
	return h.holder(inUse(d))
}

// holder is err, a lock that was not to be had, with who holds it where that is this
// same program. The mutex is the caller's.
func (h *hereHeld) holder(err error) error {
	if len(h.locks) > 0 && errors.Is(err, ErrBusy) {
		return &heldHere{err}
	}
	return err
}

// heldHere is a directory that is held, and ErrHeldHere.
type heldHere struct{ error }

func (e *heldHere) Error() string {
	return e.error.Error() + ". The holder is this same program: a node it brought up on this directory has not been closed, or its engine has not finished closing, or a call that changes the directory has not returned. Close that node before bringing one up again. If it is closed already and this lasts, start the program again"
}

func (e *heldHere) Unwrap() []error { return []error{e.error, ErrHeldHere} }
