//go:build linux

package supervise

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"strings"
	"testing"
)

// An uninstall called off before it begins leaves the service running as it
// was, and one called off while systemd is stopping the service removes it:
// the daemon is stopped, the unit is gone, and systemd knows it is.
func TestRealSystemdUninstallCalledOff(t *testing.T) {
	m := machine(t).served(t, false)
	daemon, before := mainPID(t), everything(t, m.dir)

	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	runner := &between{Exec: Exec{Stderr: m.said}}
	err := Uninstall(ctx, m.opts, runner)
	t.Logf("called off before it began: ran %q and answered: %v", runner.lines, err)
	if !errors.Is(err, context.Canceled) || len(runner.lines) != 0 {
		t.Errorf("Uninstall = %v, and ran %q", err, runner.lines)
	}
	if _, err := os.Lstat(m.unitPath); err != nil {
		t.Errorf("the unit: %v", err)
	}
	if state, pid := is(t, "active"), mainPID(t); state != "active" || pid != daemon {
		t.Errorf("the service is %s with process %s, and was active with %s: %s", state, pid, daemon, systemdSays(t))
	}
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}

	ctx, cancel = context.WithCancel(t.Context())
	defer cancel()
	runner = &between{Exec: Exec{Stderr: m.said}, before: func(string) error { cancel(); return nil }}
	err = Uninstall(ctx, m.opts, runner)
	t.Logf("called off as it stopped the service: ran %q and answered: %v\n%s", runner.lines, err, m.said)
	if err != nil {
		t.Errorf("Uninstall = %v", err)
	}
	if _, err := os.Lstat(m.unitPath); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the unit is still there: %v", err)
	}
	if state := is(t, "inactive"); state != "inactive" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	out, err := exec.Command("systemctl", "show", "--property=LoadState", realUnit).Output()
	if got := strings.TrimSpace(string(out)); err != nil || got != "LoadState=not-found" {
		t.Errorf("systemd says %q of the unit, %v, want it not found", got, err)
	}
	whole(t, m.dir, m.node)
}
