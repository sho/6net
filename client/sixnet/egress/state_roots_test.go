package egress

import (
	"context"
	"errors"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	internal "github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/exitcodes"
	"github.com/sho/6net/client/sixnet/state"
)

// Root on Linux brings a node with an interface up only on a directory that is
// root's and nobody else may write in, with everything the client keeps in it
// root's. Refused, the directory is as it was. Without an interface, and for
// another program's files, nothing is asked.
func TestANodeWithAnInterfaceStartsOnlyWhereTheStateIsRoots(t *testing.T) {
	up := errors.New("reached the overlay")
	join := joinOverlay
	t.Cleanup(func() { joinOverlay = join })
	joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		return nil, nil, up
	}
	for how, start := range map[string]func(Env) error{
		"RunRelay": func(env Env) error { return RunRelay(t.Context(), RelayOptions{Env: env}) },
		"RunProxy": func(env Env) error {
			return RunProxy(t.Context(), ProxyOptions{Env: env, ListenAddr: "127.0.0.1:18080"})
		},
	} {
		for name, tc := range map[string]struct {
			theirs string
			mode   os.FileMode
			iface  bool
			want   error
		}{
			"all root's":              {"", 0o700, true, up},
			"another program's file":  {"jobs", 0o700, true, up},
			"the identity":            {"node.json", 0o700, true, sixnet.ErrStateNotRoots},
			"the directory":           {".", 0o700, true, sixnet.ErrStateNotRoots},
			"writable by its group":   {"", 0o770, true, state.ErrOpenDir},
			"no interface, identity":  {"node.json", 0o700, false, up},
			"no interface, directory": {".", 0o700, false, up},
			"no interface, writable":  {"", 0o770, false, up},
		} {
			t.Run(how+", "+name, func(t *testing.T) {
				dir, err := filepath.EvalSymlinks(t.TempDir())
				if err != nil {
					t.Fatal(err)
				}
				for _, file := range []string{"node.json", "jobs"} {
					if err := os.WriteFile(filepath.Join(dir, file), nil, 0o600); err != nil {
						t.Fatal(err)
					}
				}
				if err := os.Chmod(dir, tc.mode); err != nil {
					t.Fatal(err)
				}
				at := filepath.Join(dir, tc.theirs)
				defer internal.AsRootOnLinux(func(path string, _ uint32) uint32 {
					if tc.theirs != "" && path == at {
						return 4242
					}
					return 0
				})()
				err = start(Env{StateDir: dir, Hostname: "box", Interface: tc.iface})
				if !errors.Is(err, tc.want) {
					t.Fatalf("the start = %v, want %v", err, tc.want)
				}
				_, lock := os.Lstat(filepath.Join(dir, ".lock"))
				if made := lock == nil; made != (tc.want == up) {
					t.Errorf("the lock file was made: %t", made)
				}
				if tc.want != sixnet.ErrStateNotRoots {
					return
				}
				if code, _ := exitcodes.Of(err); code != exitcodes.Usage {
					t.Errorf("its code is %d, want %d", code, exitcodes.Usage)
				}
				if says := err.Error(); !strings.HasPrefix(says, at+" belongs to uid 4242, ") || !strings.Contains(says, ". Give it to root. ") || strings.Contains(says, "install") {
					t.Errorf("the refusal says %q", says)
				}
			})
		}
	}
}
