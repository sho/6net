package tsnode_test

import (
	"context"
	"errors"
	"io/fs"
	"net/netip"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A node asks itself about itself, and looks for nobody's credentials to do it:
// the engine's client would run lsof for those of the Tailscale app.
func TestANodeLooksForNoCredentialsToAskItself(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()

	// The lsof that is found first says that it ran.
	bin := t.TempDir()
	ran := filepath.Join(bin, "ran")
	if err := os.WriteFile(filepath.Join(bin, "lsof"), []byte("#!/bin/sh\necho x >> '"+ran+"'\nexit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	lookedFor := func(when string) {
		t.Helper()
		if said, err := os.ReadFile(ran); !errors.Is(err, fs.ErrNotExist) {
			t.Fatalf("%s it had run lsof %d times (%v), want never", when, len(said)/2, err)
		}
	}

	head := tsnodetest.NewHead(t)
	dir := t.TempDir()
	joined := head.Up(t, ctx, dir, nil)
	lookedFor("once it had joined")
	tsnodetest.Close(t, joined)

	node, err := tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(node.Close)
	lookedFor("once it had joined again")

	held, err := node.Addresses(ctx)
	if err != nil || len(held) == 0 {
		t.Fatalf("its addresses are %v, %v", held, err)
	}
	lookedFor("once it had said its addresses")
	// Whether anybody is there does not matter: it is asked.
	_, _ = node.WhoIs(ctx, netip.AddrPortFrom(held[0], 1), held[0])
	lookedFor("once it had said whose an address is")
}
