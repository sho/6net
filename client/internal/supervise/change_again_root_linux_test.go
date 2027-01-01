//go:build linux && directories_root

package supervise

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// rootsChange is changes with the files in fact the service user's.
func rootsChange(t *testing.T) *changing {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	m := changes(t)
	m.opts.look = &rootsLook{top: m.opts.look.top, owner: func(_ string, uid uint32) uint32 { return uid }, give: giveOpen}
	for _, path := range append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir) {
		must(t, os.Lchown(path, serviceUID, serviceGID))
	}
	return m
}

// next is the install that is run again, with the service stopped.
func (m *changing) next(t *testing.T) {
	t.Helper()
	m.opts.look.give = giveOpen
	asked := 0
	m.opts.Show = saysRunning("inactive", "0", &asked)
	if err := Install(t.Context(), m.opts, m.runner); err != nil {
		t.Fatalf("the next install: %v", err)
	}
	m.finished(t)
}

// An install that ends with no word at any file it gives, as one that is killed
// does, is finished by the next.
func TestRootGivesTheRestAfterAnInstallThatWasKilled(t *testing.T) {
	for at, ended := 1, true; ended; at++ {
		t.Run(fmt.Sprint(at), func(t *testing.T) {
			m := rootsChange(t)
			n := 0
			m.opts.look.give = func(f *os.File, uid, gid int) error {
				if n++; n == at {
					runtime.Goexit()
				}
				return giveOpen(f, uid, gid)
			}
			done := make(chan bool)
			go func() {
				passed := false
				defer func() { done <- passed }()
				passed = Install(t.Context(), m.opts, m.runner) == nil
			}()
			if ended = !<-done; ended {
				m.next(t)
			} else if at < 5 {
				t.Fatalf("it gave %d things: the test set up something else", n)
			}
		})
	}
}

// Told to run again, an install that had discarded the identity and could not
// stage the enrollment goes on.
func TestRootGivesTheRestAfterADiscardWithNothingStaged(t *testing.T) {
	m := rootsChange(t)
	m.stages(t)
	way := filepath.Join(m.opts.StateDir, "enrollment.json")
	beforeStaging = func() { must(t, os.MkdirAll(filepath.Join(way, "in the way"), 0o700)) }
	t.Cleanup(func() { beforeStaging = nil })
	err := Install(t.Context(), m.opts, m.runner)
	if err == nil {
		t.Fatal("Install passed: the test set up something else")
	}
	says(t, err, "run the same command again")
	beforeStaging = nil
	must(t, os.RemoveAll(way))
	m.next(t)
	if _, err := os.Lstat(way); err != nil {
		t.Errorf("the enrollment is not staged: %v", err)
	}
}

// Refused once root has the directory, the lock file is the service user's
// again: that account's daemon does not start on one of root's.
func TestRootGivesTheLockFileBack(t *testing.T) {
	m := rootsChange(t)
	n := 0
	m.opts.look.give = func(f *os.File, uid, gid int) error {
		if n++; n == 2 {
			must(t, os.Link(filepath.Join(m.opts.StateDir, "node.json"), filepath.Join(filepath.Dir(m.opts.StateDir), "second")))
		}
		return giveOpen(f, uid, gid)
	}
	if err := Install(t.Context(), m.opts, m.runner); err == nil {
		t.Fatal("Install passed: the test set up something else")
	}
	for _, name := range []string{".", state.LockFile} {
		if got := owner(t, filepath.Join(m.opts.StateDir, name)); got != [2]uint32{serviceUID, serviceGID} {
			t.Errorf("%s is %v's", name, got)
		}
	}
}
