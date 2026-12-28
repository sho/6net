package main

import (
	"context"
	"io"
	"os"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/sixnet"
)

// leave and logout give the service the lock on the directory they opened
// to ask about, each time they ask it anything: when they decide whether it
// is this directory's, and when they remove it. That lock is what tells a
// daemon that is on the directory from one that is on another the names
// have come to lead away from (sixnet.Service.Probing).
func TestLeaveAndLogoutAskTheServiceForTheLockOnTheDirectoryTheyOpened(t *testing.T) {
	for name, tc := range map[string]struct {
		args  []string
		setup func(t *testing.T) (dir string)
	}{
		"leave": {[]string{"leave", "--yes"}, func(t *testing.T) string {
			origin, _ := withdrawals(t, fifthA)
			dir := t.TempDir()
			claimed(t, dir, origin, fifthA, 1)
			return dir
		}},
		"logout": {[]string{"logout"}, func(t *testing.T) string {
			accounts := (&account{seen: &events{}, removes: joinedNode}).server(t)
			dir, _, _ := signedIn(t, accounts.URL)
			return dir
		}},
	} {
		t.Run(name, func(t *testing.T) {
			dir := tc.setup(t)
			// What the service is asked for is the lock on this directory:
			// free with nothing on it, and held with a daemon on it.
			asked := map[string][]bool{}
			ask := func(when string, svc sixnet.Service) {
				free, probes, err := svc.Unheld()
				if !probes || err != nil {
					t.Errorf("%s: the service was given no lock to ask about (%v)", when, err)
					return
				}
				daemon, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
				mustDo(t, err)
				mustDo(t, unix.Flock(int(daemon.Fd()), unix.LOCK_EX|unix.LOCK_NB))
				held, _, err := svc.Unheld()
				mustDo(t, daemon.Close())
				asked[when] = []bool{free, held}
				if err != nil {
					t.Errorf("%s: %v", when, err)
				}
			}
			deps := accountDeps{
				IsTerminal:       func(io.Reader) bool { return false },
				ServiceInstalled: func(sixnet.Service) bool { return true },
				ServiceSupervises: func(svc sixnet.Service) (bool, error) {
					ask("supervises", svc)
					return true, nil
				},
				UninstallService: func(_ context.Context, svc sixnet.Service) error {
					ask("uninstall", svc)
					return nil
				},
				Euid: func() int { return 0 },
			}
			var out, stderr strings.Builder
			if code := runWithDeps(t.Context(), append(tc.args, "--state-dir", dir), nil, &out, &stderr, sixnet.Service.CheckOwner, deps); code != 0 {
				t.Fatalf("%s = %d: %s%s", name, code, out.String(), stderr.String())
			}
			for _, when := range []string{"supervises", "uninstall"} {
				if got := asked[when]; len(got) != 2 || !got[0] || got[1] {
					t.Errorf("%s: the lock the service was given answered %v, want free with nothing on the directory and held with a daemon on it", when, got)
				}
			}
		})
	}
}
