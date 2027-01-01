package tsnode_test

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"tailscale.com/ipn"
)

// changeState changes the state file the engine left in dir, and answers the
// name of its current profile.
func changeState(t *testing.T, dir string, change func(profile string, state map[string][]byte)) {
	t.Helper()
	path := filepath.Join(dir, "tailscaled.state")
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var state map[string][]byte
	if err := json.Unmarshal(raw, &state); err != nil {
		t.Fatal(err)
	}
	change(string(state[string(ipn.CurrentProfileStateKey)]), state)
	if raw, err = json.Marshal(state); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}
}

// A node that joined a head comes back as itself on what a start in interface
// mode keeps of its state: with no key to join with, and at the same address.
// The state is one a real engine wrote, and nothing of it is found wrong.
func TestANodeComesBackOnItsIdentityAlone(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := t.TempDir()
	node := head.Up(t, ctx, dir, nil)
	before, err := node.AdoptAddresses(ctx)
	if err != nil {
		t.Fatal(err)
	}
	tsnodetest.Close(t, node)

	var said string
	warnf := func(format string, args ...any) { said += fmt.Sprintf(format, args...) }
	opts := tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir, Warnf: warnf}
	if err := tsnode.ReadyEngineState(opts); err != nil {
		t.Fatal(err)
	}
	if said != "" {
		t.Errorf("of what an engine leaves, this is said: %s", said)
	}
	if left, err := os.ReadDir(dir); err != nil || len(left) != 1 {
		t.Errorf("what is left is %v (%v), want the state file", left, err)
	}
	changeState(t, dir, func(_ string, state map[string][]byte) {
		if len(state) != 4 {
			t.Errorf("the state has %d keys, want the identity's 4", len(state))
		}
	})

	again, err := tsnode.Up(ctx, opts)
	if err != nil {
		t.Fatalf("coming back: %v", err)
	}
	defer tsnodetest.Close(t, again)
	after, err := again.AdoptAddresses(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprint(before) != fmt.Sprint(after) {
		t.Errorf("came back at %v, want %v", after, before)
	}
}

// A node that is started on another URL of its head's, and by another name, is
// the same node there: with no key to join with, the key it had and the address
// it had.
func TestANodeComesBackOnAnotherControlURL(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := t.TempDir()
	node := head.Up(t, ctx, dir, nil)
	before, err := node.AdoptAddresses(ctx)
	if err != nil {
		t.Fatal(err)
	}
	tsnodetest.Close(t, node)

	stored := func() (prefs ipn.Prefs) {
		t.Helper()
		changeState(t, dir, func(profile string, state map[string][]byte) {
			if err := json.Unmarshal(state[profile], &prefs); err != nil || prefs.Persist == nil {
				t.Fatalf("the profile on disk has no key block (%v)", err)
			}
		})
		return prefs
	}
	nodeKey := stored().Persist.PrivateNodeKey
	opts := tsnode.Options{ControlURL: strings.Replace(head.URL, "127.0.0.1", "localhost", 1), Hostname: "renamed", Dir: dir, Warnf: t.Errorf}
	if opts.ControlURL == head.URL {
		t.Fatalf("the head is at %s, and this test knows no other URL of it", head.URL)
	}
	if err := tsnode.ReadyEngineState(opts); err != nil {
		t.Fatal(err)
	}
	if got := stored(); got.ControlURL != opts.ControlURL || got.Hostname != opts.Hostname {
		t.Errorf("the engine finds %s and %q, want %s and %q", got.ControlURL, got.Hostname, opts.ControlURL, opts.Hostname)
	}

	again, err := tsnode.Up(ctx, opts)
	if err != nil {
		t.Fatalf("coming back: %v", err)
	}
	defer tsnodetest.Close(t, again)
	after, err := again.AdoptAddresses(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprint(before) != fmt.Sprint(after) {
		t.Errorf("came back at %v, want %v", after, before)
	}
	if !stored().Persist.PrivateNodeKey.Equal(nodeKey) {
		t.Error("the node came back on another key")
	}
}
