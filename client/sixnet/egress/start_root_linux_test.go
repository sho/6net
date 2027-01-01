//go:build linux && directories_root

package egress

import (
	"context"
	"errors"
	"net/netip"
	"os"
	"path/filepath"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/sixnet"
)

// As TestRootStartsWithAnInterfaceOnlyWhereTheStateIsRoots in client/sixnet,
// with a file that is in fact another account's. No node is brought up.
func TestRootStartsEgressOnlyWhereTheStateIsRoots(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	up := errors.New("reached the overlay")
	join := joinOverlay
	t.Cleanup(func() { joinOverlay = join })
	joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		return nil, nil, up
	}
	dir := t.TempDir()
	for _, name := range []string{"jobs", "claims.json"} {
		file := filepath.Join(dir, name)
		if err := os.WriteFile(file, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chown(file, 52311, 52311); err != nil {
			t.Fatal(err)
		}
		want := up
		if name == "claims.json" {
			want = sixnet.ErrStateNotRoots
		}
		env := Env{StateDir: dir, Hostname: "box", Interface: true}
		for how, err := range map[string]error{
			"RunRelay": RunRelay(t.Context(), RelayOptions{Env: env}),
			"RunProxy": RunProxy(t.Context(), ProxyOptions{Env: env, ListenAddr: "127.0.0.1:18080"}),
		} {
			if !errors.Is(err, want) {
				t.Errorf("%s with %s another account's = %v, want %v", how, name, err, want)
			}
		}
	}
}
