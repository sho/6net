//go:build linux && interface_root

package tsnode

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// A listener of a node in interface mode is bound to the interface, with the
// ingress filter or without it: here with none. Two namespaces of this test's
// own, made by the kernel for two children of it and gone when they exit,
// joined by a veth. The first has a TUN with an overlay address on it and two
// listeners there: one on the address alone, for checking the rig, and the
// node's. The second is a neighbour on the link, whose kernel routes the
// overlay's range to the first.
//
// The node's listener takes no connection that arrives by the link, and takes
// one from a process on its own machine, from the source the kernel gives it.
//
// Run as root, on Linux, with iproute2: nothing outside the two namespaces
// is touched.
const (
	listenRoleEnv = "OVERLAY_LISTEN_ROLE"
	listenTUN     = "ovl0"
	listenOpen    = 7101
	listenOwn     = 7102
)

var (
	listenOverlay   = netip.MustParseAddr("fd06:6e7:0:1::1")
	listenNodeLAN   = netip.MustParseAddr("2001:db8:7::1")
	listenNeighbour = netip.MustParseAddr("2001:db8:7::2")
)

func TestAnInterfaceNodesListenerTakesConnectionsFromItsInterface(t *testing.T) {
	switch os.Getenv(listenRoleEnv) {
	case "node":
		listenNode(t)
		return
	case "neighbour":
		listenFromNextDoor(t)
		return
	}
	if os.Geteuid() != 0 {
		t.Skip("needs root")
	}
	if _, err := exec.LookPath("ip"); err != nil {
		t.Skip("needs iproute2's ip")
	}
	cmd := exec.Command(os.Args[0], "-test.run", "^"+t.Name()+"$", "-test.v", "-test.count=1", "-test.timeout=2m")
	cmd.Env = append(os.Environ(), listenRoleEnv+"=node")
	cmd.SysProcAttr = &syscall.SysProcAttr{Unshareflags: syscall.CLONE_NEWNET}
	out, err := cmd.CombinedOutput()
	t.Logf("inside the node's namespace:\n%s", out)
	if err != nil {
		t.Fatalf("the test inside the node's namespace failed: %v", err)
	}
}

// listenNode is the first namespace: the overlay address on a TUN, the two
// listeners, and the neighbour started next door.
func listenNode(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	if _, err := net.InterfaceByName("eth0"); err == nil {
		t.Fatal("this is not a namespace of the test's own: it has an eth0")
	}

	tun, err := listenTUNNamed(listenTUN)
	if err != nil {
		t.Fatal(err)
	}
	defer tun.Close()
	listenRun(t, "ip", "link", "set", "lo", "up")
	listenRun(t, "ip", "addr", "add", listenOverlay.String()+"/128", "dev", listenTUN, "nodad")
	listenRun(t, "ip", "link", "set", listenTUN, "up")

	open, err := net.Listen("tcp6", netip.AddrPortFrom(listenOverlay, listenOpen).String())
	if err != nil {
		t.Fatal(err)
	}
	defer open.Close()
	own, err := interfaceNode(nil, listenTUN, func() {}).Listen(listenOverlay, listenOwn)
	if err != nil {
		t.Fatalf("the node's listener: %v", err)
	}
	defer own.Close()
	if got := boundTo(t, own); got != listenTUN {
		t.Fatalf("the node's listener is bound to %q, want %q", got, listenTUN)
	}
	for word, ln := range map[string]net.Listener{"address alone": open, "the node's": own} {
		go func() {
			for {
				c, err := ln.Accept()
				if err != nil {
					return
				}
				fmt.Fprintf(c, "%s, from %s\n", word, c.RemoteAddr())
				c.Close()
			}
		}()
	}

	// The neighbour, in a namespace of its own, which waits to be told its
	// end of the link is there.
	next := exec.CommandContext(ctx, os.Args[0], "-test.run", "^"+t.Name()+"$", "-test.v", "-test.count=1", "-test.timeout=1m")
	next.Env = append(os.Environ(), listenRoleEnv+"=neighbour")
	next.SysProcAttr = &syscall.SysProcAttr{Unshareflags: syscall.CLONE_NEWNET}
	tell, err := next.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	var said strings.Builder
	next.Stdout, next.Stderr = &said, &said
	if err := next.Start(); err != nil {
		t.Fatal(err)
	}
	listenRun(t, "ip", "link", "add", "lsn", "type", "veth", "peer", "name", "lsb")
	listenRun(t, "ip", "link", "set", "lsb", "netns", strconv.Itoa(next.Process.Pid))
	listenRun(t, "ip", "addr", "add", listenNodeLAN.String()+"/64", "dev", "lsn", "nodad")
	listenRun(t, "ip", "link", "set", "lsn", "up")
	fmt.Fprintln(tell, "the link is there")
	tell.Close()
	// This machine, to its own overlay address: both, the node's too, as the
	// kernel chooses the source and from the overlay address itself, which
	// is how the node dials. Asked while the neighbour is still there: the
	// link goes when the neighbour's namespace does, some time after its
	// process has ended, and this machine's address on the link with it.
	for _, port := range []uint16{listenOpen, listenOwn} {
		to := netip.AddrPortFrom(listenOverlay, port)
		got, err := listenDial(ctx, netip.Addr{}, to)
		if err != nil {
			t.Fatalf("a local connection to %s: %v", to, err)
		}
		t.Logf("local to %s: %s", to, got)
		if got, err = listenDial(ctx, listenOverlay, to); err != nil {
			t.Fatalf("a local connection to %s from the overlay address: %v", to, err)
		}
		t.Logf("local to %s from the overlay address: %s", to, got)
		// A local program that takes for its source another address of the
		// machine's is not answered by the node's listener: the answer would
		// have to leave by the overlay interface, where that address is not.
		// It is said here and in the README, and not asserted either way.
		got, err = listenDial(ctx, listenNodeLAN, to)
		if err != nil && port == listenOpen {
			t.Fatalf("a local connection to %s from the machine's address on the link: %v", to, err)
		}
		t.Logf("local to %s from the machine's address on the link: %q (%v)", to, got, err)
	}

	err = next.Wait()
	t.Logf("inside the neighbour's namespace:\n%s", said.String())
	if err != nil {
		t.Fatalf("the neighbour's side failed: %v", err)
	}
}

// listenFromNextDoor is the neighbour: its kernel sends to the overlay
// address across the link.
func listenFromNextDoor(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 40*time.Second)
	defer cancel()
	if _, err := bufio.NewReader(os.Stdin).ReadString('\n'); err != nil {
		t.Fatalf("waiting for the link: %v", err)
	}
	if _, err := net.InterfaceByName("eth0"); err == nil {
		t.Fatal("this is not a namespace of the test's own: it has an eth0")
	}
	listenRun(t, "ip", "link", "set", "lo", "up")
	listenRun(t, "ip", "addr", "add", listenNeighbour.String()+"/64", "dev", "lsb", "nodad")
	listenRun(t, "ip", "link", "set", "lsb", "up")
	listenRun(t, "ip", "-6", "route", "add", "fd06:6e7::/48", "via", listenNodeLAN.String(), "dev", "lsb")

	// The rig: no filter is written here, and the listener on the address
	// alone answers the neighbour. The link takes a moment to carry anything.
	open := netip.AddrPortFrom(listenOverlay, listenOpen)
	var (
		got string
		err error
	)
	for start := time.Now(); ; time.Sleep(100 * time.Millisecond) {
		if got, err = listenDial(ctx, netip.Addr{}, open); err == nil {
			break
		}
		if time.Since(start) > 15*time.Second {
			t.Fatalf("the rig: the neighbour did not reach the listener on the address alone, which it does when no filter is written: %v", err)
		}
	}
	t.Logf("the neighbour, to the listener on the address alone: %s", got)

	own := netip.AddrPortFrom(listenOverlay, listenOwn)
	for range 3 {
		if got, err := listenDial(ctx, netip.Addr{}, own); err == nil {
			t.Fatalf("the neighbour reached the node's own listener: %q", got)
		} else {
			t.Logf("the neighbour, to the node's own listener: %v", err)
		}
	}
	// And still the other, so the refusals above were not the link going.
	if _, err := listenDial(ctx, netip.Addr{}, open); err != nil {
		t.Fatalf("the rig: the listener on the address alone stopped answering the neighbour: %v", err)
	}
}

// listenDial connects to to, from from where that is given, and returns the
// line it is told.
func listenDial(ctx context.Context, from netip.Addr, to netip.AddrPort) (string, error) {
	dialer := &net.Dialer{Timeout: 3 * time.Second}
	if from.IsValid() {
		dialer.LocalAddr = &net.TCPAddr{IP: from.AsSlice()}
	}
	conn, err := dialer.DialContext(ctx, "tcp6", to.String())
	if err != nil {
		return "", err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	line, err := io.ReadAll(conn)
	if err != nil {
		return "", err
	}
	if len(line) == 0 {
		return "", fmt.Errorf("connected to %s and was told nothing", to)
	}
	return strings.TrimSpace(string(line)), nil
}

// listenTUNNamed makes the TUN named name and returns its other end, which
// keeps the interface there and its carrier up while it is open.
func listenTUNNamed(name string) (*os.File, error) {
	if _, err := os.Stat("/dev/net/tun"); err != nil {
		os.MkdirAll("/dev/net", 0o755)
		if err := unix.Mknod("/dev/net/tun", unix.S_IFCHR|0o600, int(unix.Mkdev(10, 200))); err != nil {
			return nil, fmt.Errorf("no /dev/net/tun, and making it: %w", err)
		}
	}
	fd, err := unix.Open("/dev/net/tun", unix.O_RDWR|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("/dev/net/tun: %w", err)
	}
	ifr, err := unix.NewIfreq(name)
	if err != nil {
		return nil, err
	}
	ifr.SetUint16(unix.IFF_TUN | unix.IFF_NO_PI)
	if err := unix.IoctlIfreq(fd, unix.TUNSETIFF, ifr); err != nil {
		return nil, fmt.Errorf("TUNSETIFF %s: %w", name, err)
	}
	return os.NewFile(uintptr(fd), "/dev/net/tun"), nil
}

func listenRun(t *testing.T, name string, args ...string) {
	t.Helper()
	if out, err := exec.Command(name, args...).CombinedOutput(); err != nil {
		t.Fatalf("%s %s: %v\n%s", name, strings.Join(args, " "), err, out)
	}
}
