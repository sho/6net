//go:build linux

package sixnet

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"golang.org/x/sys/unix"
)

// The daemon itself, with an interface, on a machine: Run takes the lock in
// /var/run before it takes the state directory, and what the lock answers is
// what Run ends with. Held by something else it is ErrInterfaceBusy and 75.
// Refused by the system it is state.ErrNoLocks and 2. Free, Run goes on to
// the state directory, where a machine that is not enrolled is refused for
// that and not for the interface.
//
// It is root's, and it makes and locks /var/run/6net-interface.lock, so it
// runs only on a machine that is nobody's, with
// SIXNET_TEST_REAL_SYSTEMD=throwaway, as the tests of real systemd do. It
// brings no interface up: nothing here is enrolled.
func TestRunWithAnInterfaceEndsOnWhatTheInterfaceLockAnswers(t *testing.T) {
	if os.Getenv("SIXNET_TEST_REAL_SYSTEMD") != "throwaway" {
		t.Skip("set SIXNET_TEST_REAL_SYSTEMD=throwaway, on a machine that is nobody's, to run this: it locks " + interfaceLockPath)
	}
	if os.Geteuid() != 0 {
		t.Skip("a daemon with an interface is root's")
	}
	if err := (Service{}).CheckOwner(); err != nil {
		t.Skipf("this machine has another product's service: %v", err)
	}
	if _, err := os.Lstat(interfaceLockPath); errors.Is(err, os.ErrNotExist) {
		t.Cleanup(func() { os.Remove(interfaceLockPath) })
	}

	p := DefaultProduct()
	p.StateDir = t.TempDir()
	daemon := Client{Product: p, Interface: true}
	run := func() error {
		ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
		defer cancel()
		return daemon.Run(ctx)
	}

	// Another daemon has the interface.
	other, err := holdInterface(interfaceLockPath)
	if err != nil {
		t.Fatalf("taking %s: %v", interfaceLockPath, err)
	}
	err = run()
	if !errors.Is(err, ErrInterfaceBusy) {
		t.Fatalf("Run beside a daemon that has the interface = %v, want ErrInterfaceBusy", err)
	}
	if code, ok := exitcodes.Of(err); !ok || code != exitcodes.Temporary {
		t.Errorf("exit %d (%t), want %d", code, ok, exitcodes.Temporary)
	}
	if (&state.Store{Dir: p.StateDir}).HoldsMachine() {
		t.Error("Run wrote in the state directory before it had the interface")
	}
	// And it is the interface's that Run asks for first, where both are held.
	letGo := heldByAnother(t, p.StateDir)
	if err := run(); !errors.Is(err, ErrInterfaceBusy) || errors.Is(err, state.ErrBusy) {
		t.Errorf("Run where the state directory is held too = %v, want ErrInterfaceBusy", err)
	}
	letGo()
	other()

	// The system refuses the lock.
	interfaceFlock = func(int, int) error { return unix.ENOSYS }
	err = run()
	interfaceFlock = unix.Flock
	if !errors.Is(err, state.ErrNoLocks) || errors.Is(err, ErrInterfaceBusy) {
		t.Fatalf("Run where flock is refused = %v, want state.ErrNoLocks", err)
	}
	if code, ok := exitcodes.Of(err); !ok || code != exitcodes.Usage {
		t.Errorf("exit %d (%t), want %d", code, ok, exitcodes.Usage)
	}

	// Free: Run gets past the interface, and is refused for what the state
	// directory holds, which is nothing.
	err = run()
	if err == nil || errors.Is(err, ErrInterfaceBusy) || errors.Is(err, state.ErrNoLocks) {
		t.Fatalf("Run with the interface free = %v, want the refusal of a machine that is not enrolled", err)
	}
	if code, ok := exitcodes.Of(err); !ok || code != exitcodes.Usage {
		t.Errorf("Run on a machine that is not enrolled: exit %d (%t), want %d: %v", code, ok, exitcodes.Usage, err)
	}
	// And it let the interface go when it ended.
	again, err := holdInterface(interfaceLockPath)
	if err != nil {
		t.Fatalf("the interface after Run ended: %v", err)
	}
	again()
}

// A daemon whose join panicked, in a program that recovers, keeps the interface as it
// keeps its state directory: until the engine that the join left closing is down.
func TestRunWithAnInterfaceKeepsItUntilTheEngineOfAJoinThatPanickedIsDown(t *testing.T) {
	if os.Getenv("SIXNET_TEST_REAL_SYSTEMD") != "throwaway" {
		t.Skip("set SIXNET_TEST_REAL_SYSTEMD=throwaway, on a machine that is nobody's, to run this: it locks " + interfaceLockPath)
	}
	if os.Geteuid() != 0 {
		t.Skip("a daemon with an interface is root's")
	}
	if _, err := os.Lstat(interfaceLockPath); errors.Is(err, os.ErrNotExist) {
		t.Cleanup(func() { os.Remove(interfaceLockPath) })
	}
	c := aDevice(t)
	c.Interface = true
	if err := os.Chmod(c.Dir, 0o700); err != nil {
		t.Fatal(err)
	}
	deps := attending(t, func(context.Context, *state.Store) error { return nil })
	tsnodetest.HeldAfterPanicking(t, c.Dir, "in the join", func(panics func()) {
		deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			panics()
			return serve.Session{}, nil
		}
		defer func() {
			if release, err := holdInterface(interfaceLockPath); !errors.Is(err, ErrInterfaceBusy) {
				t.Errorf("the interface beside the engine that is closing = %v, want ErrInterfaceBusy", err)
				if err == nil {
					release()
				}
			}
		}()
		c.run(t.Context(), deps)
	})
	var err error
	for until := time.Now().Add(10 * time.Second); time.Now().Before(until); time.Sleep(time.Millisecond) {
		var release func()
		if release, err = holdInterface(interfaceLockPath); err == nil {
			release()
			return
		}
	}
	t.Errorf("once the engine was down the interface was not let go: %v", err)
}

// A daemon with an interface that is refused the state directory lets the interface go
// as it ends: the engine that is closing there has no interface.
func TestRunWithAnInterfaceThatIsRefusedTheDirectoryLetsTheInterfaceGo(t *testing.T) {
	if os.Getenv("SIXNET_TEST_REAL_SYSTEMD") != "throwaway" {
		t.Skip("set SIXNET_TEST_REAL_SYSTEMD=throwaway, on a machine that is nobody's, to run this: it locks " + interfaceLockPath)
	}
	if os.Geteuid() != 0 {
		t.Skip("a daemon with an interface is root's")
	}
	if _, err := os.Lstat(interfaceLockPath); errors.Is(err, os.ErrNotExist) {
		t.Cleanup(func() { os.Remove(interfaceLockPath) })
	}
	c := aDevice(t)
	if err := os.Chmod(c.Dir, 0o700); err != nil {
		t.Fatal(err)
	}
	deps := attending(t, func(context.Context, *state.Store) error { return nil })
	tsnodetest.HeldAfterPanicking(t, c.Dir, "in the join", func(panics func()) {
		defer func() {
			withOne := c
			withOne.Interface = true
			for range 2 {
				if err := withOne.run(t.Context(), deps); !errors.Is(err, state.ErrHeldHere) {
					t.Errorf("Run with an interface beside the engine that is closing = %v, want state.ErrHeldHere", err)
				}
			}
			release, err := holdInterface(interfaceLockPath)
			if err != nil {
				t.Errorf("the interface after a Run that was refused the directory: %v", err)
				return
			}
			release()
		}()
		joins := deps
		joins.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			panics()
			return serve.Session{}, nil
		}
		c.run(t.Context(), joins)
	})
}
