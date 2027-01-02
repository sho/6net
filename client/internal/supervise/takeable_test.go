package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// A service with its daemon, a child of that, a child that left the service's group, one
// in the group that is nobody's child, and two that are no part of it.
const (
	childPID, strayPID, groupPID = 4250, 4251, 4252
	otherPID, anotherPID         = 777, 778
)

var takeableKin = processes{
	1:          {0, "/init.scope"},
	daemonPID:  {1, serviceGroup},
	childPID:   {daemonPID, serviceGroup + "/inner"},
	strayPID:   {daemonPID, loginGroup},
	groupPID:   {1, serviceGroup},
	otherPID:   {1, loginGroup},
	anotherPID: {1, "/system.slice/another.service"},
}

// takeableOptions are for a service with the process main, and a lock table that names
// those holders, or cannot be read.
func takeableOptions(t *testing.T, main int, unread error, holders ...state.LockHolder) Options {
	t.Helper()
	opts := options(t, "linux")
	must(t, os.MkdirAll(opts.StateDir, 0o700))
	writeUnit(t, opts, unitOf(opts))
	asked := 0
	opts.Show = saysRunning("active", fmt.Sprint(main), &asked)
	opts.Kin = takeableKin.kin
	opts.look = opts.looks()
	opts.look.locked = func(dir string) ([]state.LockHolder, error) {
		if dir != opts.StateDir {
			t.Errorf("the table is read for %s, want %s", dir, opts.StateDir)
		}
		return holders, unread
	}
	return opts
}

// takeableAs fails unless the answer is want, and no other that a caller tells it from.
// None of them tells it that there is no state directory.
func takeableAs(t *testing.T, err, want error, phrases ...string) {
	t.Helper()
	for _, one := range []error{state.ErrBusy, ErrTakeableUnknown, fs.ErrNotExist, fs.ErrPermission, state.ErrLinkedDir} {
		if errors.Is(err, one) != (one == want) {
			t.Fatalf("CheckTakeable = %v, want %v", err, want)
		}
	}
	// It is this program's own doing exactly where the error says so.
	if errors.Is(err, state.ErrHeldHere) != (err != nil && strings.Contains(err.Error(), "which is this one")) {
		t.Errorf("CheckTakeable = %v, and state.ErrHeldHere: %t", err, errors.Is(err, state.ErrHeldHere))
	}
	if (err == nil) != (want == nil) {
		t.Fatalf("CheckTakeable = %v, want %v", err, want)
	}
	if code, _ := exitcodes.Of(err); err != nil && (code == exitcodes.Temporary) != (want == state.ErrBusy) {
		t.Errorf("CheckTakeable = %v, with the code %d", err, code)
	}
	if err != nil {
		says(t, err, phrases...)
	}
}

func TestCheckTakeableGoesByWhoseTheLockIs(t *testing.T) {
	on := func(pid int) state.LockHolder { return state.LockHolder{PID: pid, UID: 0, Directory: true} }
	file := func(pid int) state.LockHolder { return state.LockHolder{PID: pid, UID: 0} }
	ended := state.LockHolder{PID: 999, UID: -1, Directory: true, Ended: true}
	shared := on(otherPID)
	shared.Shared = true
	waits := func(pid int) state.LockHolder { h := file(pid); h.Waits = true; return h }
	for name, c := range map[string]struct {
		main    int
		holders []state.LockHolder
		want    error
		says    []string
	}{
		"nobody":                                     {main: daemonPID},
		"nobody, and no daemon":                      {},
		"the daemon":                                 {main: daemonPID, holders: []state.LockHolder{on(daemonPID)}},
		"the daemon, the file alone":                 {main: daemonPID, holders: []state.LockHolder{file(daemonPID)}},
		"a child of the daemon":                      {main: daemonPID, holders: []state.LockHolder{on(childPID)}},
		"a child that left the group":                {daemonPID, []state.LockHolder{on(strayPID)}, ErrTakeableUnknown, []string{"process 4251", "it has left the service's control group"}},
		"the daemon, and another that waits":         {daemonPID, []state.LockHolder{on(daemonPID), waits(otherPID)}, state.ErrBusy, []string{"process 777", "waiting for a lock on it"}},
		"the daemon, and a process of it that waits": {main: daemonPID, holders: []state.LockHolder{on(daemonPID), waits(childPID)}},
		"the daemon, and one that waits, unread":     {daemonPID, []state.LockHolder{on(daemonPID), waits(998)}, ErrTakeableUnknown, []string{"process 998", "waits for a lock on it"}},
		"the daemon, and one not named that waits":   {daemonPID, []state.LockHolder{on(daemonPID), {UID: -1, Waits: true}}, ErrTakeableUnknown, []string{"does not say which"}},
		"another, and one more that waits":           {daemonPID, []state.LockHolder{on(otherPID), waits(anotherPID)}, state.ErrBusy, []string{"process 777"}},
		"a process in the group":                     {main: daemonPID, holders: []state.LockHolder{on(groupPID)}},
		"a process in the group, between starts":     {holders: []state.LockHolder{on(groupPID)}},
		"another":                                    {daemonPID, []state.LockHolder{on(otherPID)}, state.ErrBusy, []string{"process 777"}},
		"another, the file alone":                    {daemonPID, []state.LockHolder{file(otherPID)}, state.ErrBusy, []string{"process 777"}},
		"another, a shared lock":                     {daemonPID, []state.LockHolder{shared}, state.ErrBusy, []string{"process 777"}},
		"another service":                            {daemonPID, []state.LockHolder{on(anotherPID)}, state.ErrBusy, []string{"process 778"}},
		"two others":                                 {daemonPID, []state.LockHolder{on(otherPID), on(anotherPID)}, state.ErrBusy, []string{"process 777", "process 778"}},
		"the daemon has the file, and another":       {daemonPID, []state.LockHolder{file(daemonPID), on(otherPID)}, state.ErrBusy, []string{"process 777"}},
		"another, and no daemon":                     {0, []state.LockHolder{on(otherPID)}, state.ErrBusy, []string{"process 777"}},
		"this process":                               {daemonPID, []state.LockHolder{on(os.Getpid())}, state.ErrBusy, []string{fmt.Sprintf("process %d", os.Getpid()), "which is this one"}},
		"this process, and no daemon":                {0, []state.LockHolder{on(os.Getpid())}, state.ErrBusy, []string{"which is this one"}},
		"one that ended, and the daemon the file":    {daemonPID, []state.LockHolder{file(daemonPID), ended}, state.ErrBusy, []string{"process 999, which has ended since,"}},
		"one that ended, and no daemon":              {0, []state.LockHolder{ended}, state.ErrBusy, []string{"process 999"}},
		"one that ended":                             {daemonPID, []state.LockHolder{ended}, ErrTakeableUnknown, []string{"process 999", "may be the installed service's"}},
		"one that ended, and the daemon as well":     {daemonPID, []state.LockHolder{on(daemonPID), ended}, ErrTakeableUnknown, []string{"process 999"}},
		"one that cannot be read":                    {daemonPID, []state.LockHolder{on(998)}, ErrTakeableUnknown, []string{"process 998"}},
		"one that cannot be read, and no daemon":     {0, []state.LockHolder{on(998)}, ErrTakeableUnknown, []string{"process 998"}},
		"nobody named":                               {daemonPID, []state.LockHolder{{UID: -1, Directory: true}}, ErrTakeableUnknown, []string{"does not say whose"}},
		"nobody named, and no daemon":                {0, []state.LockHolder{{UID: -1}}, ErrTakeableUnknown, []string{"does not say whose"}},
		"the daemon, and nobody named":               {daemonPID, []state.LockHolder{on(daemonPID), {UID: -1}}, ErrTakeableUnknown, nil},
		"another, one unread, and one with no name":  {daemonPID, []state.LockHolder{on(998), {UID: -1}, on(otherPID)}, state.ErrBusy, []string{"process 777"}},
	} {
		t.Run(name, func(t *testing.T) {
			takeableAs(t, CheckTakeable(t.Context(), takeableOptions(t, c.main, nil, c.holders...)), c.want, c.says...)
		})
	}
}

// What could not be asked is not known, and is never that nobody has the directory, nor
// that there is none.
func TestCheckTakeableSaysWhatItCouldNotAsk(t *testing.T) {
	unread := fmt.Errorf("%w: %v", state.ErrNoLockTable, fs.ErrNotExist)
	t.Run("the table", func(t *testing.T) {
		takeableAs(t, CheckTakeable(t.Context(), takeableOptions(t, daemonPID, unread)), ErrTakeableUnknown)
	})
	silent := func(string, []string) (string, error) {
		return "", &fs.PathError{Op: "exec", Path: "systemctl", Err: fs.ErrNotExist}
	}
	for name, c := range map[string]struct {
		holder int
		want   error
	}{"systemd, and somebody has it": {otherPID, ErrTakeableUnknown}, "systemd, and nobody has it": {0, nil}, "systemd, and this process has it": {os.Getpid(), state.ErrBusy}} {
		t.Run(name, func(t *testing.T) {
			var holders []state.LockHolder
			if c.holder != 0 {
				holders = append(holders, state.LockHolder{PID: c.holder, Directory: true})
			}
			opts := takeableOptions(t, daemonPID, nil, holders...)
			opts.Show = silent
			takeableAs(t, CheckTakeable(t.Context(), opts), c.want)
		})
	}
	t.Run("the directory", func(t *testing.T) {
		opts := takeableOptions(t, daemonPID, fmt.Errorf("opening it: %w", fs.ErrPermission))
		takeableAs(t, CheckTakeable(t.Context(), opts), fs.ErrPermission)
	})
	t.Run("anything, on macOS", func(t *testing.T) {
		opts := takeableOptions(t, daemonPID, nil)
		opts.GOOS = "darwin"
		err := CheckTakeable(t.Context(), opts)
		takeableAs(t, err, ErrTakeableUnknown)
		if !errors.Is(err, errors.ErrUnsupported) {
			t.Errorf("CheckTakeable = %v, want it errors.ErrUnsupported as well", err)
		}
	})
	t.Run("a question that was called off", func(t *testing.T) {
		ctx, stop := context.WithCancel(t.Context())
		stop()
		err := CheckTakeable(ctx, takeableOptions(t, daemonPID, nil))
		if !errors.Is(err, context.Canceled) || errors.Is(err, ErrTakeableUnknown) {
			t.Errorf("CheckTakeable = %v, want it called off", err)
		}
		ctx, stop = context.WithCancel(t.Context())
		opts := takeableOptions(t, daemonPID, nil, state.LockHolder{PID: otherPID})
		show := opts.Show
		opts.Show = func(unit string, properties []string) (string, error) { stop(); return show(unit, properties) }
		if err := CheckTakeable(ctx, opts); !errors.Is(err, context.Canceled) || errors.Is(err, state.ErrBusy) {
			t.Errorf("called off while systemd was asked, CheckTakeable = %v", err)
		}
	})
}

// A process that ended between the table and the look at it had the directory, and has it no
// more.
func TestCheckTakeableLooksAgainAtOneThatHasEnded(t *testing.T) {
	for _, main := range []int{daemonPID, 0} {
		opts, looks := takeableOptions(t, main, nil), 0
		opts.look.locked = func(string) ([]state.LockHolder, error) {
			if looks++; looks > 1 {
				return nil, nil
			}
			return []state.LockHolder{{PID: 999, UID: -1, Directory: true, Ended: true}}, nil
		}
		takeableAs(t, CheckTakeable(t.Context(), opts), nil)
	}
}

// The service's process ends after systemd named it, as one does that finds the directory
// taken: who has it is another program all the same, or is in the service's group.
func TestCheckTakeableOfAServiceWhoseProcessHasJustEnded(t *testing.T) {
	const gone = 4299 // No process of takeableKin.
	for holder, want := range map[state.LockHolder]error{
		{PID: otherPID, Directory: true}:         state.ErrBusy,
		{PID: groupPID, Directory: true}:         nil,
		{PID: 998, Directory: true}:              ErrTakeableUnknown,
		{PID: 999, Directory: true, Ended: true}: ErrTakeableUnknown,
	} {
		takeableAs(t, CheckTakeable(t.Context(), takeableOptions(t, gone, nil, holder)), want)
	}
}

// Where systemd does not run the machine there is no service, and who is named is another.
func TestCheckTakeableWithoutSystemd(t *testing.T) {
	opts := takeableOptions(t, 0, nil, state.LockHolder{PID: groupPID})
	opts.Show, opts.Booted = nil, func() bool { return false }
	takeableAs(t, CheckTakeable(t.Context(), opts), state.ErrBusy, "process 4252")
}

// The directory is looked at before anything is asked about it, on every system.
func TestCheckTakeableLooksAtTheDirectory(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			asked := func(t *testing.T, make func(dir string)) error {
				opts := takeableOptions(t, daemonPID, errors.New("the lock table was read"))
				opts.GOOS = goos
				must(t, os.Remove(opts.StateDir))
				make(opts.StateDir)
				return CheckTakeable(t.Context(), opts)
			}
			takeableAs(t, asked(t, func(string) {}), fs.ErrNotExist)
			takeableAs(t, asked(t, func(dir string) { must(t, os.Symlink(t.TempDir(), dir)) }), state.ErrLinkedDir)
			if err := asked(t, func(dir string) { must(t, os.WriteFile(dir, nil, 0o600)) }); err == nil || !strings.Contains(err.Error(), "not a directory") {
				t.Errorf("for a file, CheckTakeable = %v", err)
			}
		})
	}
	t.Run("a link, with a slash after it", func(t *testing.T) {
		opts := takeableOptions(t, daemonPID, nil)
		link := filepath.Join(t.TempDir(), "link")
		must(t, os.Symlink(opts.StateDir, link))
		opts.StateDir = link + "/"
		takeableAs(t, CheckTakeable(t.Context(), opts), state.ErrLinkedDir)
	})
	t.Run("another than the one that is held open", func(t *testing.T) {
		opts := takeableOptions(t, daemonPID, nil)
		held, err := os.Stat(opts.StateDir)
		must(t, err)
		opts.Held = held
		takeableAs(t, CheckTakeable(t.Context(), opts), nil)
		must(t, os.Rename(opts.StateDir, opts.StateDir+"-was"))
		must(t, os.Mkdir(opts.StateDir, 0o700))
		takeableAs(t, CheckTakeable(t.Context(), opts), ErrTakeableUnknown)
	})
}
