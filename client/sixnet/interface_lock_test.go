package sixnet

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"golang.org/x/sys/unix"
)

// coded is the exit code err calls for, as a command that ends on it reads
// it, and through whatever it has been wrapped in.
func coded(t *testing.T, err error) int {
	t.Helper()
	code, ok := exitcodes.Of(fmt.Errorf("serve: %w", err))
	if !ok {
		t.Fatalf("the error carries no exit code, so a daemon ends with 1 on it and is started again: %v", err)
	}
	return code
}

// answering stands in a file system whose flock answers with errs in turn,
// and then as the system does.
func answering(t *testing.T, errs ...error) (calls *int) {
	t.Helper()
	calls = new(int)
	interfaceFlock = func(fd, how int) error {
		*calls++
		if *calls <= len(errs) {
			return errs[*calls-1]
		}
		return unix.Flock(fd, how)
	}
	t.Cleanup(func() { interfaceFlock = unix.Flock })
	return calls
}

// A daemon with an interface holds one lock for the machine. A second one
// finds it held, which is ErrInterfaceBusy with the exit code Temporary, the
// answer a held state directory gives: the other daemon may stop, so starting
// again is right. It still says the sentence it said before it had a type.
// With the first one gone the lock is free.
func TestTheInterfaceHeldByAnotherConnectorIsBusy(t *testing.T) {
	path := filepath.Join(t.TempDir(), "interface.lock")
	release, err := holdInterface(path)
	if err != nil {
		t.Fatalf("the first daemon: %v", err)
	}

	_, err = holdInterface(path)
	if !errors.Is(err, ErrInterfaceBusy) {
		t.Fatalf("a second daemon = %v, want ErrInterfaceBusy", err)
	}
	if code := coded(t, err); code != exitcodes.Temporary {
		t.Errorf("a held interface is exit %d, want %d, which a supervisor starts again on", code, exitcodes.Temporary)
	}
	for _, want := range []string{"another connector owns the system interface", path, "--userspace"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal does not say %q: %v", want, err)
		}
	}
	if errors.Is(err, state.ErrBusy) || errors.Is(err, state.ErrNoLocks) {
		t.Errorf("a held interface is taken for a held or lockless state directory: %v", err)
	}

	release()
	again, err := holdInterface(path)
	if err != nil {
		t.Fatalf("once the first daemon has gone: %v", err)
	}
	again()
}

// The interface is free once its lock is let go, also while this program starts a command,
// which has the lock's file open until it runs.
func TestTheInterfaceLetGoIsFreeWhileACommandIsStarted(t *testing.T) {
	path := filepath.Join(t.TempDir(), "interface.lock")
	interfaceFlock = func(fd, how int) error {
		err := unix.Flock(fd, how)
		if err == nil && how&unix.LOCK_UN == 0 {
			again, err := unix.Dup(fd)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { unix.Close(again) })
		}
		return err
	}
	t.Cleanup(func() { interfaceFlock = unix.Flock })
	for range 2 {
		release, err := holdInterface(path)
		if err != nil {
			t.Fatalf("holdInterface = %v", err)
		}
		release()
	}
}

// A file system that refuses the lock is not a held interface, and starting
// again cannot mend it: it is state.ErrNoLocks with the exit code Usage, in
// words about the interface's lock and not about the state directory. It was
// "another connector owns the system interface" and exit 1.
func TestTheInterfaceLockOnAFileSystemWithNoLocksIsNotBusy(t *testing.T) {
	for _, said := range []error{unix.ENOLCK, unix.ENOTSUP, unix.EOPNOTSUPP, unix.ENOSYS} {
		t.Run(said.Error(), func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "interface.lock")
			answering(t, said)

			_, err := holdInterface(path)
			if !errors.Is(err, state.ErrNoLocks) {
				t.Fatalf("flock answering %v = %v, want state.ErrNoLocks", said, err)
			}
			if errors.Is(err, ErrInterfaceBusy) || strings.Contains(err.Error(), ErrInterfaceBusy.Error()) {
				t.Errorf("a file system with no locks is said to be another connector: %v", err)
			}
			if code := coded(t, err); code != exitcodes.Usage {
				t.Errorf("exit %d, want %d, which the unit does not start again on", code, exitcodes.Usage)
			}
			for _, want := range []string{path, "does not take locks", said.Error(), "--userspace"} {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal does not say %q: %v", want, err)
				}
			}
			if strings.Contains(err.Error(), "state directory") {
				t.Errorf("the refusal is about the state directory, which is not what could not be locked: %v", err)
			}

			// Nothing is left held by the try that failed.
			interfaceFlock = unix.Flock
			release, err := holdInterface(path)
			if err != nil {
				t.Fatalf("the lock after a try that was refused: %v", err)
			}
			release()
		})
	}
}

// A lock file that cannot be opened is as wrong on the next start: exit code
// Usage. A link planted at its name is one, and is not followed; a place
// that is not there is another. Each was the system's bare error and exit 1.
func TestAnInterfaceLockThatCannotBeOpenedIsNotStartedAgainOn(t *testing.T) {
	dir := t.TempDir()
	elsewhere := filepath.Join(dir, "elsewhere")
	if err := os.WriteFile(elsewhere, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "interface.lock")
	if err := os.Symlink(elsewhere, link); err != nil {
		t.Fatal(err)
	}
	for name, path := range map[string]string{
		"a link at its name":        link,
		"a place that is not there": filepath.Join(dir, "none", "interface.lock"),
	} {
		t.Run(name, func(t *testing.T) {
			calls := answering(t)
			_, err := holdInterface(path)
			if err == nil {
				t.Fatal("holdInterface = nil error")
			}
			if code := coded(t, err); code != exitcodes.Usage {
				t.Errorf("exit %d, want %d", code, exitcodes.Usage)
			}
			for _, want := range []string{"could not be opened", path} {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal does not say %q: %v", want, err)
				}
			}
			if errors.Is(err, ErrInterfaceBusy) || errors.Is(err, state.ErrNoLocks) {
				t.Errorf("a lock that could not be opened is taken for one that is held or lockless: %v", err)
			}
			if *calls != 0 {
				t.Errorf("a lock that could not be opened was tried %d times", *calls)
			}
		})
	}
}

// A lock interrupted by a signal is tried again, and anything else the
// system says is its own error with no exit code, as it is for the lock on
// a state directory: it is not read as busy, and not as a file system with
// no locks.
func TestWhatElseTheInterfaceLockAnswers(t *testing.T) {
	t.Run("interrupted", func(t *testing.T) {
		calls := answering(t, unix.EINTR, unix.EINTR)
		release, err := holdInterface(filepath.Join(t.TempDir(), "interface.lock"))
		if err != nil {
			t.Fatalf("a lock interrupted twice: %v", err)
		}
		if *calls != 3 {
			t.Errorf("flock was called %d times, want 3", *calls)
		}
		release()
	})
	t.Run("something else", func(t *testing.T) {
		answering(t, unix.EIO)
		_, err := holdInterface(filepath.Join(t.TempDir(), "interface.lock"))
		if !errors.Is(err, unix.EIO) {
			t.Fatalf("flock answering EIO = %v", err)
		}
		if code, ok := exitcodes.Of(err); ok {
			t.Errorf("an error the system gave is exit %d, want no code of its own", code)
		}
		if errors.Is(err, ErrInterfaceBusy) || errors.Is(err, state.ErrNoLocks) {
			t.Errorf("EIO is taken for a held or lockless interface: %v", err)
		}
	})
}

// Another product's service installed on the machine owns its routes and its
// resolver until somebody uninstalls it. The refusal says what it said, and
// now carries the exit code Usage, so a daemon that meets it is not started
// again every two seconds. Nothing installed, or this product's own service,
// is no refusal.
func TestAnotherProductsServiceOnTheHostIsNotStartedAgainOn(t *testing.T) {
	root := t.TempDir()
	if err := (Service{}).checkOwner("darwin", root); err != nil {
		t.Fatalf("with nothing installed: %v", err)
	}
	daemons := filepath.Join(root, "Library", "LaunchDaemons")
	if err := os.MkdirAll(daemons, 0o755); err != nil {
		t.Fatal(err)
	}
	own := filepath.Join(daemons, DefaultProduct().Label+".plist")
	if err := os.WriteFile(own, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := (Service{}).checkOwner("darwin", root); err != nil {
		t.Fatalf("with this product's own service installed: %v", err)
	}
	if err := os.WriteFile(filepath.Join(daemons, "ai.gentility.connector.plist"), nil, 0o644); err != nil {
		t.Fatal(err)
	}

	err := (Service{}).checkOwner("darwin", root)
	if err == nil {
		t.Fatal("with another product's service installed = nil error")
	}
	if err.Error() != "another connector owns this host, uninstall it before switching products" {
		t.Errorf("the refusal is worded %q", err)
	}
	if code := coded(t, err); code != exitcodes.Usage {
		t.Errorf("exit %d, want %d", code, exitcodes.Usage)
	}
}
