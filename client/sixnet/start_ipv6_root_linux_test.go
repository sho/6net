//go:build linux && directories_root

package sixnet

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// A daemon that is to join first, on a system whose IPv6 is turned off, ends before
// it asks the head, not to be started again, with its enrollment where it was.
//
// It runs in a network namespace of its own, whose IPv6 is its own to turn off.
func TestRootStartsNoFirstJoinWithoutIPv6(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	const inside = "SIXNET_TEST_OWN_NETWORK"
	if os.Getenv(inside) == "" {
		cmd := exec.Command("/proc/self/exe", "-test.run", "^"+t.Name()+"$", "-test.v", "-test.timeout", "1m")
		cmd.Env = append(os.Environ(), inside+"=1")
		cmd.SysProcAttr = &syscall.SysProcAttr{Cloneflags: syscall.CLONE_NEWNET}
		if out, err := cmd.CombinedOutput(); err != nil || !strings.Contains(string(out), "--- PASS: "+t.Name()) {
			t.Fatalf("in a network of its own: %v\n%s", err, out)
		}
		return
	}
	if out, err := exec.Command("ip", "link", "set", "lo", "up").CombinedOutput(); err != nil {
		t.Fatalf("the rig: %v: %s", err, out)
	}
	if err := os.WriteFile("/proc/sys/net/ipv6/conf/all/disable_ipv6", []byte("1"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := CheckIPv6(); err == nil || !strings.Contains(err.Error(), "disable_ipv6 is set") {
		t.Errorf("CheckIPv6 = %v, want what the system says", err)
	}
	if _, err := os.Lstat(interfaceLockPath); errors.Is(err, os.ErrNotExist) {
		t.Cleanup(func() { os.Remove(interfaceLockPath) })
	}

	var asked atomic.Int32
	head := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		asked.Add(1)
		http.Error(w, "not in this test", http.StatusTeapot)
	}))
	defer head.Close()
	if answer, err := http.Get(head.URL); err != nil || asked.Swap(0) != 1 {
		t.Fatalf("the rig: the head cannot be asked: %v", err)
	} else {
		answer.Body.Close()
	}

	dir := t.TempDir()
	if err := os.Chmod(dir, 0o711); err != nil {
		t.Fatal(err)
	}
	e := fixture(t)
	e.Origin, e.HeadURL = "https://control.example", head.URL
	store := &state.Store{Dir: dir}
	if err := store.SaveEnrollment(e); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	err := Client{Dir: dir, Interface: true}.Run(ctx)
	if code, fatal := exitcodes.Of(err); !errors.Is(err, ErrNoIPv6) || !fatal || code != exitcodes.Usage {
		t.Fatalf("the start = %v, with the code %d, %t, want ErrNoIPv6 as a usage error", err, code, fatal)
	}
	t.Log(err)
	if n := asked.Load(); n != 0 {
		t.Errorf("the head was asked %d times", n)
	}
	if left, err := store.LoadEnrollment(); err != nil || left != e {
		t.Errorf("the enrollment after the refusal: %+v, %v", left, err)
	}
	for _, name := range []string{"node.json", filepath.Join(state.TSNetDir, "tailscaled.state")} {
		if _, err := os.Lstat(filepath.Join(dir, name)); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("a refused start left %s: %v", name, err)
		}
	}
}
