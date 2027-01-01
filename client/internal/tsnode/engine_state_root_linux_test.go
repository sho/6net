//go:build linux && interface_root

package tsnode_test

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/sysenv"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"tailscale.com/ipn"
)

// A joined node starts in interface mode as itself, and serves nothing that its
// state file says to serve. On a profile the engine did not name it does not
// start, and makes nothing, in its directory or outside.
//
// Only where it is asked for, as the other joined node's test is.
func TestAJoinedNodeStartsInInterfaceModeOnItsIdentityAlone(t *testing.T) {
	if os.Geteuid() != 0 || !tsnode.JoinAsked || tsnode.NoTablesHere {
		t.Skip("needs root and nf_tables, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	within := t.TempDir()
	dir := filepath.Join(within, "state", "tailscale")
	node := head.Up(t, ctx, dir, nil)
	before, err := node.AdoptAddresses(ctx)
	if err != nil {
		t.Fatal(err)
	}
	tsnodetest.Close(t, node)

	// What the engine would serve: a port of this machine's.
	local, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer local.Close()
	const served = 8443
	serve := func(profile string, state map[string][]byte) {
		state["_serve/"+strings.TrimPrefix(profile, "profile-")] = fmt.Appendf(nil, `{"TCP":{"%d":{"TCPForward":%q}}}`, served, local.Addr())
	}
	changeState(t, dir, serve)

	// As the daemon has it, so that the start says nothing of it.
	t.Setenv("PATH", os.Getenv("PATH"))
	sysenv.FixPath()

	var said []string
	opts := tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir, Interface: true,
		Warnf: func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }}
	for range 2 { // The second start is on what the first one left.
		node, err = tsnode.Up(ctx, opts)
		if err != nil {
			t.Fatal(err)
		}
		after, err := node.AdoptAddresses(ctx)
		if err != nil || fmt.Sprint(before) != fmt.Sprint(after) {
			t.Errorf("came up at %v (%v), want %v", after, err, before)
		}
		for _, address := range after {
			to := net.JoinHostPort(address.String(), fmt.Sprint(served))
			// The engine opens what it serves a moment after it is up.
			for end := time.Now().Add(3 * time.Second); time.Now().Before(end); time.Sleep(100 * time.Millisecond) {
				if conn, err := net.DialTimeout("tcp", to, time.Second); err == nil {
					conn.Close()
					t.Errorf("something answers at %s", to)
					break
				}
			}
		}
		node.Close()
		// The next start finds the state as it wants it.
		left, err := os.Stat(filepath.Join(dir, "tailscaled.state"))
		if err != nil {
			t.Fatal(err)
		}
		if err := tsnode.ReadyEngineState(opts); err != nil {
			t.Fatal(err)
		}
		if now, err := os.Stat(filepath.Join(dir, "tailscaled.state")); err != nil || !os.SameFile(left, now) {
			t.Errorf("a start on what a start left wrote the engine's state (%v)", err)
		}
	}
	if len(said) != 1 || !strings.Contains(said[0], "_serve/") {
		t.Errorf("said %q, want the serve configuration named once", said)
	}

	// The same identity, by a name that is a path out of the directory.
	const out = "../../../outside"
	changeState(t, dir, func(profile string, state map[string][]byte) {
		id := strings.TrimPrefix(profile, "profile-")
		state["profile-"+out] = state[profile]
		state[string(ipn.CurrentProfileStateKey)] = []byte("profile-" + out)
		profiles := string(state[string(ipn.KnownProfilesStateKey)])
		state[string(ipn.KnownProfilesStateKey)] = []byte(strings.ReplaceAll(profiles, id, out))
	})
	node, err = tsnode.Up(ctx, opts)
	if !errors.Is(err, tsnode.ErrEngineState) {
		if err == nil {
			node.Close()
		}
		t.Errorf("a start on the profile %q: %v, want ErrEngineState", out, err)
	}
	if _, err := net.InterfaceByName("6net0"); err == nil {
		t.Error("6net0 is there after a start that was refused")
	}
	var names []string
	for _, in := range []string{within, filepath.Join(within, "state")} {
		entries, err := os.ReadDir(in)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			names = append(names, entry.Name())
		}
	}
	if !slices.Equal(names, []string{"state", "tailscale"}) {
		t.Errorf("there is %q, want the engine's directory and nothing beside it", names)
	}
}

// A first join in interface mode presents the key it was given: the head here
// takes no node without it.
func TestANodeJoinedInInterfaceModePresentsItsKey(t *testing.T) {
	if os.Geteuid() != 0 || !tsnode.JoinAsked || tsnode.NoTablesHere {
		t.Skip("needs root and nf_tables, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	head.RequiresKey()
	node, err := tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, AuthKey: "test", Hostname: "device",
		Dir: filepath.Join(t.TempDir(), "tailscale"), Interface: true, Warnf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	defer node.Close()
	if at, err := node.AdoptAddresses(ctx); err != nil || len(at) == 0 {
		t.Errorf("it came up at %v (%v), want an address", at, err)
	}
}
