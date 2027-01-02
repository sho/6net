package sixnet_test

import (
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/sysenv"
	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/egress"
)

// A program that embeds the client has of its environment what the client keeps
// for its product and what it names itself, and nothing else.
func TestAProgramSettlesItsEnvironment(t *testing.T) {
	was := os.Environ()
	set := func(environment []string) {
		os.Clearenv()
		for _, entry := range environment {
			name, value, _ := strings.Cut(entry, "=")
			os.Setenv(name, value)
		}
	}
	t.Cleanup(func() { set(was) })
	p := sixnet.DefaultProduct()
	p.NetDebugEnv = "ANOTHER_NET_DEBUG"
	set([]string{"PATH=/somebody/elses", "HOME=/root", "MINE=a=b", "MINE_TOO=1", "ANOTHER_NET_DEBUG=1", "SIXNET_NET_DEBUG=1", "OVERLAY_PROXY_PORT=4321", "TZ=UTC", "LANG=C.UTF-8"})

	dropped := sixnet.SettleEnvironment(p, "MINE")
	if want := []string{"HOME", "MINE_TOO", "SIXNET_NET_DEBUG"}; !slices.Equal(dropped, want) {
		t.Errorf("it names %q, want %q", dropped, want)
	}
	got := slices.Sorted(slices.Values(os.Environ()))
	if want := []string{"ANOTHER_NET_DEBUG=1", "LC_ALL=C", "MINE=a=b", "OVERLAY_PROXY_PORT=4321", "PATH=" + strings.Join(sysenv.Dirs, ":"), "TZ=UTC"}; !slices.Equal(got, want) {
		t.Errorf("the environment is %q, want %q", got, want)
	}
	// What the library reads itself is there: the port of egress.RunProxy.
	if addr, err := egress.ProxyListenAddr(nil); err != nil || addr != "127.0.0.1:4321" {
		t.Errorf("the proxy is to listen on %q, %v", addr, err)
	}
	if again := sixnet.SettleEnvironment(p, "MINE"); len(again) != 0 {
		t.Errorf("a second call names %q", again)
	}
}

// The list a program is given is its own to change.
func TestTheKeptVariablesAreTheCallersToChange(t *testing.T) {
	p := sixnet.DefaultProduct()
	for _, p.NetDebugEnv = range []string{p.NetDebugEnv, ""} {
		kept := sixnet.KeptVariables(p)
		was := slices.Clone(kept)
		for i := range kept {
			kept[i] = "HOME"
		}
		if got := sixnet.KeptVariables(p); !slices.Equal(got, was) {
			t.Errorf("the client keeps %q, want %q", got, was)
		}
	}
}
