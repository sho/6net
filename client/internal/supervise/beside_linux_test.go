//go:build linux

package supervise

import (
	"errors"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// A lock file of root's own, in a directory that is root's with something of the service
// user's in it, may be held by a command of root's. It stays the one it is.
func TestAnAttachLockOfRootsOwnStays(t *testing.T) {
	m := changes(t)
	belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
	belongs(serviceUID, filepath.Join(m.opts.StateDir, state.TSNetDir, "certs/key"))
	store := &state.Store{Dir: m.opts.StateDir}
	release, err := store.LockAttach()
	must(t, err)
	defer release()
	belongs(0, filepath.Join(m.opts.StateDir, ".attach.lock"))
	must(t, Install(t.Context(), m.opts, m.runner))
	if !wasRun(m.runner, m.c.stop) {
		t.Fatal("the service was not stopped: the test set up something else")
	}
	if again, err := store.LockAttach(); !errors.Is(err, state.ErrAttachBusy) {
		if err == nil {
			again()
		}
		t.Errorf("a second command's lock beside the first = %v, want busy", err)
	}
}
