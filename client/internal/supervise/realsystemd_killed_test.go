//go:build linux

package supervise

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

// killedInstall says to the test's own program, run once more, that it is an
// install that is killed: how many things it gives first, and after a space the
// person's directory the enrollment is in.
const killedInstall = "SIXNET_TEST_KILLED_INSTALL"

// TestKilledInstall is that install, and no test of its own.
func TestKilledInstall(t *testing.T) {
	gives, source, is := strings.Cut(os.Getenv(killedInstall), " ")
	if !is {
		t.Skip("run by TestRealSystemdInstallKilledBeforeTheEnrollmentIsStaged")
	}
	left, err := strconv.Atoi(gives)
	must(t, err)
	opts := Options{
		GOOS: "linux", StateDir: installDir, LogDir: installLogs, BinaryPath: "/usr/local/bin/6net",
		SourceStateDir: source, LookupEnv: environment(nil), ReplaceIdentity: true,
	}
	opts.look = opts.looks()
	opts.look.give = func(f *os.File, uid, gid int) error {
		if f.Name() != installDir && !strings.HasPrefix(f.Name(), installDir+"/") {
			return giveOpen(f, uid, gid)
		}
		if left == 0 {
			syscall.Kill(os.Getpid(), syscall.SIGKILL)
			select {}
		}
		left--
		return giveOpen(f, uid, gid)
	}
	t.Fatalf("Install = %v, and was not killed", Install(t.Context(), opts, Exec{Stderr: os.Stderr}))
}

// An install for the service user that is killed before the enrollment is staged
// leaves root's old daemon nothing to join with: it finds no identity and no
// enrollment in a directory that is root's still, and does not start on one that
// is the service user's. What was on offer is where it was, and the same install
// run again goes on to the end.
func TestRealSystemdInstallKilledBeforeTheEnrollmentIsStaged(t *testing.T) {
	// The enrollment, the directory and the lock file are given, in that order,
	// and what the daemon wrote is another program's.
	for name, given := range map[string]int{"before anything is given": 0, "with the directory given": 2} {
		t.Run(name, func(t *testing.T) {
			m := machine(t)
			const account = "6net"
			if exec.Command("getent", "passwd", account).Run() != nil {
				t.Cleanup(func() {
					exec.Command("userdel", account).Run()
					exec.Command("groupdel", account).Run()
				})
			}
			m.opts.CheckIngress, m.opts.CheckIPv6 = func(string) error { return nil }, func() error { return nil }
			m.served(t, false)
			had := read(t, m.unitPath)

			source := &state.Store{Dir: filepath.Join(t.TempDir(), "person")}
			offered := mintedEnrollment()
			offered.ExpiresAt = time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339)
			must(t, source.SaveEnrollment(offered))
			program, err := os.Executable()
			must(t, err)
			child := exec.Command(program, "-test.run", "^TestKilledInstall$", "-test.timeout", "60s")
			child.Env = append(os.Environ(), killedInstall+"="+strconv.Itoa(given)+" "+source.Dir)
			out, err := child.CombinedOutput()
			if status, is := child.ProcessState.Sys().(syscall.WaitStatus); !is || !status.Signaled() || status.Signal() != syscall.SIGKILL {
				t.Fatalf("the install ended with %v, want it killed:\n%s", err, out)
			}

			names := enrollmentsIn(t, m.dir)
			if len(names) != 1 || !state.Unfinished(names[0]) {
				t.Errorf("the killed install left %q, want one enrollment that is not staged", names)
			}
			if got, err := source.LoadEnrollment(); err != nil || got != offered {
				t.Errorf("what was on offer is %+v, %v", got, err)
			}
			if got := is(t, "active"); got != "inactive" || read(t, m.unitPath) != had {
				t.Errorf("the service is %s, or its unit was written", got)
			}
			info, err := os.Lstat(m.dir)
			must(t, err)
			users := info.Sys().(*syscall.Stat_t).Uid != 0
			if users != (given > 0) {
				t.Fatalf("the directory is the service user's: %t: the test killed the install somewhere else", users)
			}

			if users {
				// The stand-in for the daemon asks less than the daemon does.
				var others *state.OtherOwnerError
				err := state.ExclusiveBeside(m.dir, true, "", func(*state.Store, *state.PassedOver) (func(func()), error) { return nil, nil })
				if !errors.As(err, &others) || !errors.Is(err, state.ErrStateNotRoots) {
					t.Errorf("root's daemon gets %v, want it refused the service user's directory", err)
				}
			} else {
				// What a boot of the machine does.
				if out, err := exec.Command("systemctl", "start", realUnit).CombinedOutput(); err != nil {
					t.Fatalf("systemctl start: %v: %s", err, out)
				}
				record := m.record(t, 3)
				found := strings.Fields(record[2])
				if found[0] != "start" || slices.Contains(found, "node.json") || slices.Contains(found, "enrollment.json") || slices.Contains(found, state.TSNetDir) {
					t.Errorf("root's daemon found %q, want no identity and no enrollment", record[2])
				}
			}

			m.opts.Interface, m.opts.SourceStateDir, m.opts.LookupEnv = false, source.Dir, environment(nil)
			if err := m.install(t, &between{}); err != nil {
				t.Fatalf("the same install again: %v", err)
			}
			if got := enrollmentsIn(t, m.dir); !slices.Equal(got, []string{"enrollment.json"}) {
				t.Errorf("the directory has %q, want one enrollment", got)
			}
			if _, err := source.LoadEnrollment(); !state.IsNoEnrollment(err) {
				t.Errorf("what was on offer is still there: %v", err)
			}
			if at := (&changing{opts: m.opts}).firstNot(t, uint32(account6net(t))); at != "" {
				t.Errorf("%s is not the service user's", at)
			}
			if got := is(t, "active"); got != "active" || read(t, m.unitPath) == had {
				t.Errorf("the service is %s, or runs by the unit it had: %s", got, systemdSays(t))
			}
		})
	}
}
