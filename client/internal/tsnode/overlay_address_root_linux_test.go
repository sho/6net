//go:build linux && interface_root

package tsnode_test

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A node that came up in interface mode has its address on the interface, whether
// ip6tables is installed or not. Where this system's IPv6 is turned off it has none:
// the start ends, and says which address and why, and comes up once it is on again.
// A start that waits for its address ends the same way where the interface does not
// take it.
//
// Only where it is asked for, as the other joined node's test is. A kernel without
// nf_tables holds the same: OVERLAY_INGRESS_NO_NFTABLES says that it is one.
func TestAJoinedNodeHasItsAddressOnTheInterface(t *testing.T) {
	if os.Geteuid() != 0 || !tsnode.JoinAsked {
		t.Skip("needs root, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	set := ipv6Switch(t)
	set("0")

	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Minute)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := filepath.Join(t.TempDir(), "tailscale")
	node := head.Up(t, ctx, dir, nil)
	own, err := node.AdoptAddresses(ctx)
	if err != nil || len(own) == 0 {
		t.Fatalf("the rig: the node has %v (%v)", own, err)
	}
	tsnodetest.Close(t, node)

	up := func() error {
		t.Helper()
		node, err := tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir, Interface: true, Warnf: t.Logf,
			// The start is asked for no filter where there can be none.
			RanOnInterface: tsnode.NoTablesHere})
		if err != nil {
			return err
		}
		defer tsnodetest.Close(t, node)
		iface, err := net.InterfaceByName("6net0")
		if err != nil {
			t.Fatal(err)
		}
		held, err := iface.Addrs()
		if err != nil {
			t.Fatal(err)
		}
		for _, address := range own {
			if !slices.ContainsFunc(held, func(a net.Addr) bool { return netip.MustParsePrefix(a.String()).Addr() == address }) {
				t.Errorf("a node that came up has not %s on its interface, which has %v", address, held)
			}
		}
		return nil
	}

	// An iptables that answers as one does, and no ip6tables beside it.
	tools := t.TempDir()
	if err := os.WriteFile(filepath.Join(tools, "iptables"), []byte("#!/bin/sh\necho 'iptables v1.8.10 (nf_tables)'\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	was := os.Getenv("PATH")
	t.Setenv("PATH", tools)
	if err := up(); err != nil {
		t.Errorf("without ip6tables: %v", err)
	}
	t.Setenv("PATH", was)
	if err := up(); err != nil {
		t.Errorf("with the system's own commands: %v", err)
	}

	set("1")
	err = up()
	if !errors.Is(err, tsnode.ErrNoOverlayAddress) || !strings.Contains(err.Error(), own[0].String()) || !strings.Contains(err.Error(), "disable_ipv6 is set") {
		t.Errorf("with IPv6 turned off the start = %v, want ErrNoOverlayAddress, %s and why", err, own[0])
	}
	if _, err := net.InterfaceByName("6net0"); err == nil {
		t.Error("6net0 is still there after a start that failed")
	}
	set("0")
	if err := up(); err != nil {
		t.Errorf("with IPv6 on again: %v", err)
	}

	// It comes up with no address, and is given one that its interface cannot have.
	head.NoAddress()
	node, err = tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir, Interface: true, Warnf: t.Logf, RanOnInterface: tsnode.NoTablesHere})
	if err != nil {
		t.Fatalf("a start with no address yet: %v", err)
	}
	defer tsnodetest.Close(t, node)
	if got, err := node.AdoptAddresses(ctx); !errors.Is(err, tsnode.ErrNoAddress) {
		t.Fatalf("the rig: the node has %v (%v), want none yet", got, err)
	}
	set("1")
	head.Address(t)
	for end := time.Now().Add(30 * time.Second); ; time.Sleep(50 * time.Millisecond) {
		if own, err = node.AdoptAddresses(ctx); !errors.Is(err, tsnode.ErrNoAddress) || time.Now().After(end) {
			break
		}
	}
	if !errors.Is(err, tsnode.ErrNoOverlayAddress) || len(own) != 0 || !strings.Contains(err.Error(), "disable_ipv6 is set") {
		t.Errorf("an address that the interface did not take was adopted as %v (%v), want ErrNoOverlayAddress and why", own, err)
	}
}

// A first join in interface mode is refused where this system's IPv6 is turned off,
// before the head is asked and with nothing made, and the same key joins once it is
// on again.
//
// Only where it is asked for, as above.
func TestNoNodeIsJoinedInInterfaceModeWithoutIPv6(t *testing.T) {
	if os.Geteuid() != 0 || !tsnode.JoinAsked || tsnode.NoTablesHere {
		t.Skip("needs root and nf_tables, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	set := ipv6Switch(t)
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	head := tsnodetest.NewHead(t)
	head.RequiresKey()
	dir := filepath.Join(t.TempDir(), "tailscale")
	join := func() (*tsnode.Node, error) {
		return tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, AuthKey: "test", Hostname: "device", Dir: dir, Interface: true, Warnf: t.Logf})
	}

	set("1")
	asked := head.Asked()
	node, err := join()
	if err == nil {
		tsnodetest.Close(t, node)
	}
	if !errors.Is(err, tsnode.ErrNoIPv6) || !strings.Contains(err.Error(), "disable_ipv6 is set") {
		t.Fatalf("a first join with IPv6 turned off = %v, want ErrNoIPv6 and why", err)
	}
	if n := head.Asked() - asked; n != 0 {
		t.Errorf("the head was asked %d times", n)
	}
	if _, err := os.Lstat(dir); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the engine's directory after a refused join: %v, want none", err)
	}
	if _, err := net.InterfaceByName("6net0"); err == nil {
		t.Error("a refused join made its interface")
	}

	set("0")
	if node, err = join(); err != nil {
		t.Fatalf("the same key with IPv6 on again: %v", err)
	}
	defer tsnodetest.Close(t, node)
	if head.Asked() == asked {
		t.Error("the rig: a node joined and the head counted nothing")
	}
}

// ipv6Switch turns this system's IPv6 off ("1") and on ("0"), and leaves it as it was.
func ipv6Switch(t *testing.T) (set func(string)) {
	t.Helper()
	const knob = "/proc/sys/net/ipv6/conf/all/disable_ipv6"
	before, err := os.ReadFile(knob)
	if err != nil {
		t.Fatal(err)
	}
	set = func(value string) {
		t.Helper()
		if err := os.WriteFile(knob, []byte(value), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() { set(strings.TrimSpace(string(before))) })
	return set
}
