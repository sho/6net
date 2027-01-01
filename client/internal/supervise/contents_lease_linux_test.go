package supervise

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// A lease is a lock that an open asks for, and not one a reader can pass by: who has
// it is told, and the install waits for it to be let go.
func TestALeaseOnAFileStopsNoInstall(t *testing.T) {
	for _, name := range []string{"node.json", "claims.json", "status.json", state.TSNetDir + "/tailscaled.state"} {
		m := changes(t)
		m.lived(t)
		f, err := os.OpenFile(filepath.Join(m.opts.StateDir, name), os.O_RDWR, 0)
		must(t, err)
		_, err = unix.FcntlInt(f.Fd(), unix.F_SETLEASE, unix.F_WRLCK)
		must(t, err)
		time.AfterFunc(200*time.Millisecond, func() { f.Close() })
		if err := Install(t.Context(), m.opts, m.runner); err != nil {
			t.Errorf("%s: Install = %v", name, err)
			continue
		}
		m.finished(t)
		whole(t, m.opts.StateDir, m.node)
		if update, err := (&state.Store{Dir: m.opts.StateDir}).LoadUpdate(); err != nil || update == nil || update.ManifestURL != manifest {
			t.Errorf("%s: LoadUpdate = %+v, %v", name, update, err)
		}
	}
}
