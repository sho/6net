package supervise_test

import (
	"bytes"
	"context"
	"errors"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/supervise"
)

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

	r := &fakeRunner{
		failCalls: map[string]error{
			"systemctl disable --now gentility-connector": errors.New("not running"),
		},
	}
	err := supervise.Uninstall(t.Context(), supervise.Options{
		GOOS:     "linux",
		Root:     root,
		Label:    "ai.gentility.connector",
		StateDir: filepath.Join(root, "var/lib/gentility"),
	}, r)
	var stop *supervise.StopError
	if !errors.As(err, &stop) {
		t.Fatalf("expected *supervise.StopError, got %v", err)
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
	}, &fakeRunner{})
	if err == nil || !strings.Contains(err.Error(), "`gentility join`") || strings.Contains(err.Error(), "6net") {
		t.Fatalf("expected product-parameterized missing enrollment message, got: %v", err)
	}
}
