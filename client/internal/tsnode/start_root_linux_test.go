//go:build linux && interface_root

package tsnode

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/overlayingress"
	"github.com/sho/6net/client/internal/product"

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

// Where the packet-filter tools give no usable answer the OS router does not
// come up. The start ends with the router's error, closes the router, and takes
// its interface with it.
func TestAFailedStartSaysWhatStoppedTheRouter(t *testing.T) {
	if os.Geteuid() != 0 || !JoinAsked {
		t.Skip("needs root, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	// Each runs, and says nothing: no rules, and no version.
	tools := t.TempDir()
	for _, name := range []string{"iptables", "ip6tables"} {
		if err := os.WriteFile(filepath.Join(tools, name), []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", tools+":"+os.Getenv("PATH"))

	// The engine logs from its own goroutines, and goes on after the test.
	var said atomic.Bool
	logf := func(format string, args ...any) {
		if strings.Contains(fmt.Sprintf(format, args...), "closing a router that did not come up") {
			said.Store(true)
		}
	}
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	node, err := Up(ctx, Options{
		ControlURL: "http://127.0.0.1:1", AuthKey: "test", Hostname: "node", Dir: t.TempDir(), Interface: true, Warnf: t.Logf, Logf: logf,
		// The start is asked for no filter where there can be none.
		RanOnInterface: NoTablesHere,
	})
	if err == nil {
		node.Close()
		t.Fatal("the start did not fail")
	}
	if !strings.Contains(err.Error(), "router.Up") || !strings.Contains(err.Error(), "netfilter") {
		t.Errorf("the start failed with %v, want the router's own error", err)
	}
	if !said.Load() {
		t.Error("the engine's log does not say what closing the router tripped over")
	}
	if _, err := net.InterfaceByName("6net0"); err == nil {
		t.Error("6net0 is still there after a start that failed")
	}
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
