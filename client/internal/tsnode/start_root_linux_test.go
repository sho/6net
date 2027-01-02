//go:build linux && interface_root

package tsnode

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/overlayingress"
	"github.com/sho/6net/client/internal/product"

	"tailscale.com/envknob"
	"tailscale.com/ipn"
	"tailscale.com/net/netmon"
	"tailscale.com/net/tstun"
	"tailscale.com/tsd"
	"tailscale.com/wgengine/router"
)

// The filter is asked for before the overlay interface is there, and a start
// that fails once it is removes the filter last: after the engine, which takes
// the interface down as it closes.
//
// Only where it is asked for, as the joined node's test is, and for its reason.
func TestAFailedStartHasTheFilterFirstAndLast(t *testing.T) {
	if os.Geteuid() != 0 || !JoinAsked || NoTablesHere {
		t.Skip("needs root and nf_tables, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	const tun = "6net0"
	wasInstall, wasClose := installIngress, closeIngress
	t.Cleanup(func() { installIngress, closeIngress = wasInstall, wasClose })
	installIngress = func(name string, overlay netip.Prefix, logf func(string, ...any)) (*overlayingress.Filter, error) {
		if _, err := net.InterfaceByName(tun); err == nil {
			t.Error("the filter is asked for with the interface there already")
		}
		return wasInstall(name, overlay, logf)
	}
	removed := false
	closeIngress = func(f *overlayingress.Filter) error {
		removed = true
		switch dev, err := net.InterfaceByName(tun); {
		case err != nil:
			t.Errorf("the rig: the start failed before it made the interface, or the filter does not hold it: %v", err)
		case dev.Flags&net.FlagUp != 0:
			t.Error("the filter is being removed with the interface still up")
		}
		return wasClose(f)
	}
	// Nothing listens there, so the start gets as far as the engine and ends
	// with its context.
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	node, err := Up(ctx, Options{
		ControlURL: "http://127.0.0.1:1", AuthKey: "test", Hostname: "node", Dir: t.TempDir(), Interface: true, Warnf: t.Logf,
	})
	if err == nil {
		node.Close()
		t.Fatal("the start did not fail")
	}
	if !removed {
		t.Error("the filter was left by a start that failed")
	}
	if _, err := net.InterfaceByName(tun); err == nil {
		t.Errorf("%s is still there after a start that failed", tun)
	}
}

// A panic that passes through a start, here one of the caller's own Logf with the
// engine made and the backend starting, finds undone what the start did to the
// machine, in the order in which one that fails undoes it.
func TestAFailedStartThatPanicsUndoesWhatItDid(t *testing.T) {
	if os.Geteuid() != 0 || !JoinAsked {
		t.Skip("needs root, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	const tun = "6net0"
	wasClose := closeIngress
	t.Cleanup(func() { closeIngress = wasClose })
	dir := t.TempDir()
	var removed atomic.Bool
	closeIngress = func(f *overlayingress.Filter) error {
		if dev, err := net.InterfaceByName(tun); err != nil || dev.Flags&net.FlagUp != 0 {
			t.Errorf("the filter is being removed with the interface still up, or gone already (%v)", err)
		}
		// What needs the directory to itself waits for this too.
		free := make(chan struct{})
		AfterClosing(dir, func() { close(free) })
		select {
		case <-free:
			t.Error("the directory is let go before the start is undone")
		case <-time.After(50 * time.Millisecond):
		}
		removed.Store(true)
		return wasClose(f)
	}
	var panicked atomic.Bool
	logf := func(string, ...any) {
		// The start's own goroutine, and none that the library began.
		if strings.Contains(string(debug.Stack()), "tsnode.startBackend(") && panicked.CompareAndSwap(false, true) {
			panic("the caller's own")
		}
	}

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	before := engineGoroutines()
	func() {
		defer func() {
			if got := recover(); got != "the caller's own" {
				t.Errorf("what came through the start was %v, want the panic as it was", got)
			}
		}()
		node, err := Up(ctx, Options{
			ControlURL: "http://127.0.0.1:1", AuthKey: "test", Hostname: "node", Dir: dir, Interface: true, Logf: logf, Warnf: t.Logf,
			// The start is asked for no filter where there can be none.
			RanOnInterface: NoTablesHere,
		})
		if node != nil {
			node.Close()
		}
		t.Errorf("the start returned (%v)", err)
	}()
	if _, err := net.InterfaceByName(tun); err == nil {
		t.Errorf("%s is still there after a start that panicked", tun)
	}
	if !removed.Load() && !NoTablesHere {
		t.Error("the filter was left by a start that panicked")
	}
	noEngineMoreThan(t, before)
}

// Where the router does not come up the start ends with the router's error, and
// takes its interface and its engine with it.
func TestAFailedStartSaysWhatStoppedTheRouter(t *testing.T) {
	if os.Geteuid() != 0 || !JoinAsked {
		t.Skip("needs root, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	// The router sets its routes by a command, which refuses.
	tools := t.TempDir()
	if err := os.WriteFile(filepath.Join(tools, "ip"), []byte("#!/bin/sh\necho refused by the test >&2\nexit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", tools+":"+os.Getenv("PATH"))
	envknob.Setenv("TS_DEBUG_USE_IP_COMMAND", "true")
	t.Cleanup(func() { envknob.Setenv("TS_DEBUG_USE_IP_COMMAND", "") })

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	before := engineGoroutines()
	node, err := Up(ctx, Options{
		ControlURL: "http://127.0.0.1:1", AuthKey: "test", Hostname: "node", Dir: t.TempDir(), Interface: true, Warnf: t.Logf,
		// The start is asked for no filter where there can be none.
		RanOnInterface: NoTablesHere,
	})
	if err == nil {
		node.Close()
		t.Fatal("the start did not fail")
	}
	if !strings.Contains(err.Error(), "router.Up") || !strings.Contains(err.Error(), "refused by the test") {
		t.Errorf("the start failed with %v, want the router's own error", err)
	}
	if _, err := net.InterfaceByName("6net0"); err == nil {
		t.Error("6net0 is still there after a start that failed")
	}
	noEngineMoreThan(t, before)
}

// A start can fail before the router is asked to come up, and closes it then
// too.
func TestAFailedStartClosesARouterThatWasNeverUp(t *testing.T) {
	if os.Geteuid() != 0 || !JoinAsked {
		t.Skip("needs root, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	sys := tsd.NewSystem()
	defer sys.Bus.Get().Close()
	netMon, err := netmon.New(sys.Bus.Get(), t.Logf)
	if err != nil {
		t.Fatal(err)
	}
	defer netMon.Close()
	dev, _, err := tstun.New(t.Logf, "6net0")
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	rtr, err := router.New(t.Logf, dev, netMon, sys.HealthTracker.Get(), sys.Bus.Get())
	if err != nil {
		t.Fatal(err)
	}
	// It must return: whether with an error is the engine's.
	t.Logf("closing it: %v", (&overlayRouter{Router: rtr, logf: t.Logf}).Close())
}

// A start in interface mode puts the engine's stored prefs right before the
// engine is made: one that fails at making its interface, which is earlier, has
// left the state file with the start's prefs, and with the node's key.
func TestAFailedStartHasPutTheStoredPrefsRight(t *testing.T) {
	if os.Geteuid() != 0 || !JoinAsked {
		t.Skip("needs root, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	// The filter is another test's.
	was := installIngress
	t.Cleanup(func() { installIngress = was })
	installIngress = func(string, netip.Prefix, func(string, ...any)) (*overlayingress.Filter, error) {
		return nil, errors.New("not in this test")
	}
	stored := ipn.NewPrefs()
	stored.RunSSH = true
	stored.AdvertiseRoutes = []netip.Prefix{netip.MustParsePrefix("192.0.2.0/24")}
	opts := Options{
		ControlURL: "http://127.0.0.1:1", Hostname: "node", Dir: t.TempDir(), Interface: true, RanOnInterface: true, Warnf: t.Logf,
		Product: product.ProductConfig{TunName: "too-long-for-an-interface"},
	}
	state := anIdentity(t, "0a9f", stored)
	writeState(t, opts.Dir, state)
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	node, err := Up(ctx, opts)
	if err == nil {
		node.Close()
	}
	if err == nil || !strings.Contains(err.Error(), "creating the TUN") {
		t.Fatalf("the rig: the start ended with %v, want it to fail at making the interface", err)
	}
	var before, after ipn.Prefs
	if err := errors.Join(json.Unmarshal(state["profile-0a9f"], &before), json.Unmarshal(readState(t, opts.Dir)["profile-0a9f"], &after)); err != nil {
		t.Fatal(err)
	}
	if after.Persist == nil || !after.Persist.Equals(before.Persist) {
		t.Error("the node's keys are not as they were")
	}
	after.Persist = nil
	if want := interfacePrefs(opts); !after.Equals(want) {
		t.Errorf("the state file has %s, want %s", after.Pretty(), want.Pretty())
	}
}

// An undo that panics, as one that says something to the caller's own Logf or Warnf may,
// leaves what nobody closes, and never counts as an engine that is down.
func TestAFailedStartWhoseUndoPanicsKeepsItsDirectory(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("a start with an interface is root's")
	}
	wasInstall, wasClose := installIngress, closeIngress
	t.Cleanup(func() { installIngress, closeIngress = wasInstall, wasClose })
	installIngress = func(string, netip.Prefix, func(string, ...any)) (*overlayingress.Filter, error) {
		return new(overlayingress.Filter), nil
	}
	closeIngress = func(*overlayingress.Filter) error { panic("as it is undone") }
	// It fails at its directory, before it has made anything.
	file := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(file, "state")
	func() {
		defer func() {
			if got := recover(); got != "as it is undone" {
				t.Errorf("what came through the start was %v, want the panic as it was", got)
			}
		}()
		_, err := Up(t.Context(), Options{
			ControlURL: "http://127.0.0.1:1", AuthKey: "test", Hostname: "node", Dir: dir, Interface: true, RanOnInterface: true, Warnf: t.Logf,
		})
		t.Errorf("the start returned (%v)", err)
	}()
	free := make(chan struct{})
	AfterClosing(dir, func() { close(free) })
	select {
	case <-free:
		t.Error("the directory is let go with the start not undone")
	case <-time.After(50 * time.Millisecond):
	}
}
