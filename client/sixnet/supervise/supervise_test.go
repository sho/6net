package supervise_test

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	internal "github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/supervise"
)

// A program that embeds the client tells an install refused for want of IPv6 by the name
// it is given here, so that is the install's own error.
func TestTheIPv6ErrorIsTheInstalls(t *testing.T) {
	if supervise.ErrNoIPv6 != internal.ErrNoIPv6 {
		t.Errorf("ErrNoIPv6 is %v, want the install's, %v", supervise.ErrNoIPv6, internal.ErrNoIPv6)
	}
}

type fakeRunner struct {
	ran       [][]string
	outputs   map[string]string
	failCalls map[string]error
}

func (r *fakeRunner) Run(_ context.Context, name string, args ...string) error {
	cmd := append([]string{name}, args...)
	r.ran = append(r.ran, cmd)
	key := strings.Join(cmd, " ")
	if err, ok := r.failCalls[key]; ok {
		return err
	}
	return nil
}

func (r *fakeRunner) Output(ctx context.Context, name string, args ...string) (string, error) {
	key := strings.Join(append([]string{name}, args...), " ")
	if out, ok := r.outputs[key]; ok {
		return out, r.failCalls[key]
	}
	return "", r.Run(ctx, name, args...)
}

func TestRenderUnitsWithCustomProduct(t *testing.T) {
	prod := sixnet.ProductConfig{
		Name:        "gentility",
		Label:       "ai.gentility.connector",
		ServiceUser: "gentility",
		StateDir:    "/var/lib/gentility",
		LogDir:      "/var/log/gentility",
		TunName:     "gentility0",
		StateDirEnv: "GENTILITY_STATE_DIR",
		NetDebugEnv: "GENTILITY_NET_DEBUG",
	}
	u := supervise.Unit{
		Product:    prod,
		BinaryPath: "/usr/local/bin/gentility",
		StateDir:   prod.StateDir,
		LogDir:     prod.LogDir,
		Label:      prod.Label,
		Interface:  true,
	}

	plist, err := supervise.RenderLaunchd(u)
	if err != nil {
		t.Fatalf("RenderLaunchd: %v", err)
	}
	if !strings.Contains(plist, "<string>ai.gentility.connector</string>") || !strings.Contains(plist, "<string>--interface</string>") {
		t.Fatalf("unexpected plist:\n%s", plist)
	}

	unit, err := supervise.RenderSystemd(u)
	if err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}
	if !strings.Contains(unit, "Description=gentility connector (ai.gentility.connector)") || !strings.Contains(unit, "ExecStopPost=/usr/local/bin/gentility cleanup --interface") {
		t.Fatalf("unexpected systemd unit:\n%s", unit)
	}
}

func TestCompanionActivateStateMachine(t *testing.T) {
	// Test Linux user unit activation + restart on change.
	r := &fakeRunner{}
	var out bytes.Buffer
	err := supervise.Activate(t.Context(), r, supervise.Activation{
		Label:    "ai.gentility.tree",
		Activate: [][]string{{"systemctl", "--user", "daemon-reload"}, {"systemctl", "--user", "enable", "--now", "gentility-tree.service"}},
		Restart:  [][]string{{"systemctl", "--user", "restart", "gentility-tree.service"}},
	}, true, true, &out)
	if err != nil {
		t.Fatalf("Activate linux: %v", err)
	}
	want := [][]string{
		{"systemctl", "--user", "daemon-reload"},
		{"systemctl", "--user", "enable", "--now", "gentility-tree.service"},
		{"systemctl", "--user", "restart", "gentility-tree.service"},
	}
	if len(r.ran) != len(want) {
		t.Fatalf("ran %v, want %v", r.ran, want)
	}
	for i := range want {
		if !slices.Equal(r.ran[i], want[i]) {
			t.Fatalf("cmd[%d] = %v, want %v", i, r.ran[i], want[i])
		}
	}

	// Test launchd already-loaded unchanged unit skips bootstrap and only restarts.
	r2 := &fakeRunner{
		outputs: map[string]string{
			"launchctl print gui/501/ai.gentility.tree": "job state = running",
		},
	}
	err = supervise.Activate(t.Context(), r2, supervise.Activation{
		Label:    "ai.gentility.tree",
		Loaded:   []string{"launchctl", "print", "gui/501/ai.gentility.tree"},
		Unload:   [][]string{{"launchctl", "bootout", "gui/501/ai.gentility.tree"}},
		Activate: [][]string{{"launchctl", "bootstrap", "gui/501", "/tmp/tree.plist"}},
		Restart:  [][]string{{"launchctl", "kickstart", "-k", "gui/501/ai.gentility.tree"}},
	}, false, true, &out)
	if err != nil {
		t.Fatalf("Activate darwin live: %v", err)
	}
	if len(r2.ran) != 1 || !slices.Equal(r2.ran[0], []string{"launchctl", "kickstart", "-k", "gui/501/ai.gentility.tree"}) {
		t.Fatalf("expected only kickstart for already-loaded unit, ran: %v", r2.ran)
	}
}

func TestUnitInstalledAndUninstallStopError(t *testing.T) {
	root := t.TempDir()
	if supervise.UnitInstalled("linux", root, "ai.gentility.connector") {
		t.Fatal("expected unit not installed in empty root")
	}
	opts := supervise.Options{
		GOOS:     "linux",
		Root:     root,
		Label:    "ai.gentility.connector",
		StateDir: filepath.Join(root, "var/lib/gentility"),
		Booted:   func() bool { return true },
		Show: func(string, []string) (string, error) {
			return "MainPID=0\nActiveState=inactive\n", nil
		},
	}

	// No unit: no service is installed, nothing is stopped by its name, and
	// that is no failure.
	r := &fakeRunner{
		failCalls: map[string]error{
			"systemctl stop gentility-connector": errors.New("not running"),
		},
	}
	if err := supervise.Uninstall(t.Context(), opts, r); err != nil {
		t.Fatalf("Uninstall with no unit: %v", err)
	}
	for _, argv := range r.ran {
		if slices.Contains(argv, "stop") || slices.Contains(argv, "disable") {
			t.Fatalf("Uninstall with no unit ran %v", argv)
		}
	}

	// A unit, and a supervisor that does not stop its daemon: a StopError.
	unit := filepath.Join(root, "etc/systemd/system/gentility-connector.service")
	if err := os.MkdirAll(filepath.Dir(unit), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(unit, []byte("[Service]\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	err := supervise.Uninstall(t.Context(), opts, r)
	var stop *supervise.StopError
	if !errors.As(err, &stop) {
		t.Fatalf("expected *supervise.StopError, got %v", err)
	}

	// A link to another unit: not this service's to stop. A program tells it with
	// errors.As alone, and by a field whether systemd said whose the name is.
	for id, unconfirmed := range map[string]bool{"Id=another.service\n": false, "MainPID=0\nActiveState=inactive\n": true} {
		if err := os.WriteFile(filepath.Join(filepath.Dir(unit), "another.service"), nil, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink("another.service", unit); err != nil {
			t.Fatal(err)
		}
		opts.Show = func(string, []string) (string, error) { return id, nil }
		r := &fakeRunner{}
		err := supervise.Uninstall(t.Context(), opts, r)
		var other *supervise.OtherUnitError
		if !errors.As(err, &other) || errors.As(err, &stop) || other.Unit != "another.service" || other.Unconfirmed != unconfirmed {
			t.Errorf("Uninstall = %#v, want an OtherUnitError for another.service, unconfirmed: %t", err, unconfirmed)
		}
		if len(r.ran) != 1 || !slices.Equal(r.ran[0], []string{"systemctl", "daemon-reload"}) {
			t.Errorf("Uninstall ran %v", r.ran)
		}
	}
}

func TestInstallMessagesUseProductName(t *testing.T) {
	prod := sixnet.ProductConfig{
		Name:        "gentility",
		Label:       "ai.gentility.connector",
		ServiceUser: "gentility",
		StateDir:    "/var/lib/gentility",
		LogDir:      "/var/log/gentility",
		StateDirEnv: "GENTILITY_STATE_DIR",
	}
	err := supervise.Install(t.Context(), supervise.Options{
		Product:  prod,
		GOOS:     "freebsd",
		StateDir: "/var/lib/gentility",
	}, &fakeRunner{})
	if err == nil || !strings.Contains(err.Error(), "`gentility serve --state-dir /var/lib/gentility`") || strings.Contains(err.Error(), "6net") {
		t.Fatalf("expected product-parameterized unsupported OS message, got: %v", err)
	}

	root := t.TempDir()
	err = supervise.Install(t.Context(), supervise.Options{
		Product:        prod,
		GOOS:           "linux",
		Root:           root,
		BinaryPath:     "/usr/local/bin/gentility",
		StateDir:       filepath.Join(root, "var/lib/gentility"),
		LogDir:         filepath.Join(root, "var/log/gentility"),
		SourceStateDir: filepath.Join(root, "missing-source"),
		LookupEnv:      func(string) (string, bool) { return "", false },
		// A root that is a test's has no systemd of its own to find.
		Booted: func() bool { return true },
	}, &fakeRunner{})
	if err == nil || !strings.Contains(err.Error(), "`gentility join`") || strings.Contains(err.Error(), "6net") {
		t.Fatalf("expected product-parameterized missing enrollment message, got: %v", err)
	}
}

// The names are the ones an embedder switches on.
func TestThePlanOfAnInstallIsToldToRootAlone(t *testing.T) {
	r := &fakeRunner{}
	opts := supervise.Options{GOOS: "linux", Root: t.TempDir(), StateDir: t.TempDir(), Euid: func() int { return 1000 }}
	plan, err := supervise.PlanInstall(t.Context(), opts, r)
	if !errors.Is(err, supervise.ErrPlanNeedsRoot) || plan.Way != "" || !plan.Interrupts() || len(r.ran) != 0 {
		t.Errorf("PlanInstall = %+v, %v, after %q", plan, err, r.ran)
	}
	for got, want := range map[string]string{
		string(supervise.InstallLeaves): "leaves", string(supervise.InstallRestarts): "restarts", string(supervise.InstallStops): "stops",
		string(supervise.ReasonEnrollment): "enrollment", string(supervise.ReasonAccount): "account", string(supervise.ReasonUnit): "unit",
		string(supervise.ReasonBinary): "binary", string(supervise.ReasonUnspawned): "unspawned",
		string(supervise.ServiceUp): "up", string(supervise.ServiceDown): "down", string(supervise.ServiceUnknown): "unknown",
	} {
		if got != want {
			t.Errorf("%q, want %q", got, want)
		}
	}
}

// What an embedder tells the answers of CheckTakeable apart by.
func TestCheckTakeableAnswersByTheErrorsOfThisPackage(t *testing.T) {
	opts := supervise.Options{GOOS: "darwin", Root: t.TempDir(), StateDir: t.TempDir()}
	if err := supervise.CheckTakeable(t.Context(), opts); !errors.Is(err, supervise.ErrTakeableUnknown) || !errors.Is(err, errors.ErrUnsupported) {
		t.Errorf("on a system with no lock table, CheckTakeable = %v", err)
	}
	opts.StateDir += "/none"
	if err := supervise.CheckTakeable(t.Context(), opts); !errors.Is(err, os.ErrNotExist) || errors.Is(err, supervise.ErrTakeableUnknown) {
		t.Errorf("with no directory, CheckTakeable = %v", err)
	}
}
