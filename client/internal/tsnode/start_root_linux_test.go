//go:build linux && interface_root

package tsnode

import (
	"context"
	"net"
	"net/netip"
	"os"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/overlayingress"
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
