package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path"
	"strings"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
	"github.com/sho/6net/client/internal/tsnode"
)

// leasePatience is how long one look of an install waits for leases in all, and
// leaseAsked how often it asks. Linux takes a lease back after 45 seconds
// (/proc/sys/fs/lease-break-time).
var (
	leasePatience = 50 * time.Second
	leaseAsked    = 50 * time.Millisecond
)

// leases is one look's waiting for them.
type leases struct {
	left time.Duration
	// said are the files it was said of that they are waited for.
	said map[string]bool
	// open is every file that was opened. While it is, nobody has a new lease on
	// it that a reader would wait for.
	open []*os.File
}

func newLeases() *leases { return &leases{left: leasePatience, said: map[string]bool{}} }

func (l *leases) close() {
	for _, f := range l.open {
		f.Close()
	}
	l.open = nil
}

// unleased opens every file that an install to root reads or gives in the open
// state directory dir, so that whoever has a lease on any of them (fcntl(2),
// F_SETLEASE) is told at once, and waits for those that are leased. What cannot be
// opened for another reason is for who reads it to say.
func (o Options) unleased(ctx context.Context, dir *os.File, l *leases, late bool) error {
	var names []string
	for _, name := range state.Names() {
		if does := treatments[name]; does != removed && does != unsaid {
			names = append(names, name)
		}
	}
	names = append(names, state.TSNetDir+"/"+tsnode.EngineStateFile)
	for {
		var leased []string
		for _, name := range names {
			flags := 0
			if name == state.LockFile {
				// It is opened as it will be once the daemon is stopped
				// (state.OccupyNamed).
				flags = unix.O_RDWR
			}
			f, err := openPlain(dir, name, flags)
			if errors.Is(err, unix.EAGAIN) {
				leased = append(leased, name)
			} else if err == nil {
				l.open = append(l.open, f)
			}
		}
		if names = leased; len(names) == 0 {
			return nil
		}
		which := strings.Join(names, ", ")
		if l.left <= 0 {
			return &unfitError{which, o.StateDir, fmt.Errorf("a program that has it open has a lease on it, and did not let go: %w", unix.EAGAIN), late}
		}
		var unsaid []string
		for _, name := range names {
			if !l.said[name] {
				l.said[name] = true
				unsaid = append(unsaid, name)
			}
		}
		if len(unsaid) > 0 {
			fmt.Fprintf(o.Out, "waiting for %s in %s: a program that has it open has a lease on it, which the system takes back\n", strings.Join(unsaid, ", "), terminal.Text(o.StateDir))
		}
		asked := time.Now()
		select {
		case <-ctx.Done():
			return context.Cause(ctx)
		case <-time.After(min(leaseAsked, l.left)):
		}
		l.left -= time.Since(asked)
	}
}

// openPlain opens the plain file by name, which may be one in a directory there, in
// the open directory in, with flags besides what openToLook has.
func openPlain(in *os.File, name string, flags int) (*os.File, error) {
	if above, below, nested := strings.Cut(name, "/"); nested {
		dir, err := openToLook(in, above, unix.O_DIRECTORY)
		if err != nil {
			return nil, err
		}
		defer dir.Close()
		in, name = dir, below
	}
	var st unix.Stat_t
	if err := lookAt(in, name, &st); err != nil {
		return nil, err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG {
		return nil, fmt.Errorf("%s is not a plain file", path.Join(in.Name(), name))
	}
	return openToLook(in, name, flags)
}
