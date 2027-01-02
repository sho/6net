package supervise

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// What an install looks at it does not take: a daemon that comes for its directory
// at any moment of the check has it.
func TestNoDaemonIsBusyForTheCheck(t *testing.T) {
	shortly(t)
	startWait, startStep = 500*time.Millisecond, time.Microsecond
	m := changes(t)
	m.runner.letGo() // The daemon the fixture has running holds the directory.
	looks := 0
	m.opts.Kin = kinOfLockers
	m.opts.look.locked = func(dir string) ([]state.LockHolder, error) {
		looks++
		_, err := state.LockedBy(dir)
		return nil, err // So that it goes on looking.
	}
	over, came := make(chan struct{}), make(chan int)
	go func() {
		for n := 0; ; n++ {
			select {
			case <-over:
				came <- n
				return
			default:
			}
			release, err := state.Occupy(m.opts.StateDir)
			if err != nil {
				t.Errorf("a daemon that comes for its directory, after %d that had it: %v", n, err)
				came <- n
				return
			}
			release()
		}
	}()
	if err := m.opts.withDefaults().keptOut(t.Context(), keptOutUnit); err != nil {
		t.Error(err)
	}
	close(over)
	if n := <-came; n < 10 || looks < 10 {
		t.Errorf("%d came, beside %d looks", n, looks)
	}
}

// The refusal before anything is written names the process, as the system knows it.
func TestTheRefusalOfAHeldDirectoryIsReadFromTheLockTable(t *testing.T) {
	opts := options(t, "linux")
	asked := 0
	opts.Show = saysRunning("inactive", "0", &asked)
	seedEnrollment(t, opts.SourceStateDir)
	release, err := state.Occupy(opts.StateDir)
	must(t, err)
	defer release()
	name, err := os.ReadFile("/proc/self/comm")
	must(t, err)
	// The account the system gives for a process is its main thread's, which another
	// test may have given another account (asUser).
	status, err := os.ReadFile("/proc/self/status")
	must(t, err)
	_, uids, _ := strings.Cut(string(status), "\nUid:\t")
	uid, _, _ := strings.Cut(uids, "\t")
	err = Install(t.Context(), opts, &stepped{fakeRunner: &fakeRunner{}})
	says(t, err, fmt.Sprintf("names process %d (%s), of uid %s, as what took its lock. ", os.Getpid(), strings.TrimSpace(string(name)), uid))
}

// restarts is how often systemd has started the service again.
func restarts(t *testing.T) int {
	t.Helper()
	out, err := exec.Command("systemctl", "show", "-p", "NRestarts", realUnit).Output()
	must(t, err)
	n, err := strconv.Atoi(strings.TrimPrefix(strings.TrimSpace(string(out)), "NRestarts="))
	must(t, err)
	return n
}

// An install over a directory that another process holds writes the unit, has systemd
// start the service, and says who has the directory. systemd starts the daemon again
// for as long as that lasts, and it runs once the directory is free.
func TestRealSystemdInstallSaysWhoKeepsItsDaemonOut(t *testing.T) {
	for name, take := range map[string]func(dir string) (func(), error){
		"as a 6net takes it": state.Occupy,
		"the directory alone": func(dir string) (func(), error) {
			d, err := os.Open(dir)
			if err != nil {
				return nil, err
			}
			return func() { d.Close() }, unix.Flock(int(d.Fd()), unix.LOCK_EX|unix.LOCK_NB)
		},
	} {
		t.Run(name, func(t *testing.T) {
			m := machineAt(t, "/run/sixnet-test-kept-out")
			m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
			release, err := take(m.dir)
			must(t, err)
			defer release()

			err = Install(t.Context(), m.opts, Exec{Stderr: m.said})
			t.Logf("Install = %v\n%s", err, m.said)
			var kept *KeptOutError
			if !errors.As(err, &kept) || errors.Is(err, state.ErrBusy) {
				t.Fatalf("Install = %v", err)
			}
			if len(kept.Holders) != 1 || kept.Holders[0].PID != os.Getpid() || kept.Holders[0].UID != os.Getuid() || kept.Holders[0].Ended {
				t.Errorf("it names %+v, and this is process %d", kept.Holders, os.Getpid())
			}
			if !strings.HasSuffix(m.said.String(), "is now supervised and will come back after a reboot, a crash and a binary swap\n") {
				t.Errorf("it said\n%s", m.said)
			}
			if _, err := os.Lstat(wantsLink); err != nil {
				t.Errorf("the service is not enabled: %v", err)
			}
			// It is started again and again.
			for begun, before := time.Now(), restarts(t); restarts(t) < before+2; time.Sleep(50 * time.Millisecond) {
				if time.Since(begun) > 20*time.Second {
					t.Fatalf("systemd does not start it again: %s", systemdSays(t))
				}
			}
			release()
			m.record(t, 1)
			if now := is(t, "active"); now != "active" {
				t.Errorf("the service is %s: %s", now, systemdSays(t))
			}

			// The same install, over the daemon that runs, finds it at the first look.
			begun := time.Now()
			must(t, Install(t.Context(), m.opts, Exec{Stderr: m.said}))
			if took := time.Since(begun); took >= startWait {
				t.Errorf("an install over a daemon that runs took %v", took)
			}
		})
	}
}
