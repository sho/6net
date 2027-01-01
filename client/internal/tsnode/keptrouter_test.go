package tsnode

import (
	"errors"
	"runtime"
	"strings"
	"testing"
	"time"

	"tailscale.com/net/tstun"
	"tailscale.com/tsd"
	"tailscale.com/wgengine"
	"tailscale.com/wgengine/router"
)

// refusingRouter refuses what it is told to, and counts what it is asked.
type refusingRouter struct {
	up, clear, set error
	asked          []string
}

func (r *refusingRouter) Up() error { r.asked = append(r.asked, "up"); return r.up }
func (r *refusingRouter) Set(cfg *router.Config) error {
	if cfg == nil {
		r.asked = append(r.asked, "clear")
		return r.clear
	}
	r.asked = append(r.asked, "set")
	return r.set
}
func (r *refusingRouter) Close() error { r.asked = append(r.asked, "close"); return nil }

// An engine is made whatever its router refuses while it is made, and what was
// refused is kept for the start. The engine can then be closed whole: nothing of it
// is left running.
func TestAnEngineWhoseRouterRefusesIsMadeAndClosedWhole(t *testing.T) {
	refused := errors.New("refused by the test")
	for name, tc := range map[string]struct {
		router refusingRouter
		asked  string
		says   string // what is kept, and nothing where nothing was refused
	}{
		"it comes up":         {asked: "up clear close"},
		"it does not come up": {router: refusingRouter{up: refused, clear: errors.New("another's")}, asked: "up close", says: "router.Up: refused by the test"},
		"it is not cleared":   {router: refusingRouter{clear: refused}, asked: "up clear close", says: "router.Set(nil): refused by the test"},
	} {
		t.Run(name, func(t *testing.T) {
			before := engineGoroutines()
			sys := tsd.NewSystem()
			defer sys.Bus.Get().Close()
			kept := &keptRouter{Router: &tc.router}
			engine, err := wgengine.NewUserspaceEngine(func(string, ...any) {}, wgengine.Config{
				Tun: tstun.NewFake(), Router: kept, EventBus: sys.Bus.Get(), HealthTracker: sys.HealthTracker.Get(),
				Metrics: sys.UserMetricsRegistry(), SetSubsystem: sys.Set,
			})
			if err != nil {
				t.Fatalf("no engine was made: %v", err)
			}
			if tc.says == "" && kept.refused != nil || tc.says != "" && (!errors.Is(kept.refused, refused) || kept.refused.Error() != tc.says) {
				t.Errorf("kept %v, want %q", kept.refused, tc.says)
			}
			if engineGoroutines() <= before {
				t.Fatal("the rig: an engine that was made runs nothing that is counted")
			}
			engine.Close()
			if asked := strings.Join(tc.router.asked, " "); asked != tc.asked {
				t.Errorf("the router was asked to %q, want %q", asked, tc.asked)
			}
			noEngineMoreThan(t, before)
		})
	}
}

// A configuration is the router's to answer, and its answer is the engine's.
func TestAConfigurationGoesToTheRouter(t *testing.T) {
	refused := errors.New("refused by the test")
	r := &refusingRouter{set: refused}
	kept := &keptRouter{Router: r}
	if err := kept.Set(&router.Config{}); err != refused || kept.refused != nil || len(r.asked) != 1 {
		t.Errorf("Set = %v with %v kept, after the router was asked %v", err, kept.refused, r.asked)
	}
}

// engineGoroutines is how many goroutines of this process are in an engine.
func engineGoroutines() (n int) {
	all := make([]byte, 16<<20)
	for _, one := range strings.Split(string(all[:runtime.Stack(all, true)]), "\n\n") {
		if strings.Contains(one, "tailscale.com/wgengine") || strings.Contains(one, "/wireguard-go/") {
			n++
		}
	}
	return n
}

// noEngineMoreThan waits until no more goroutines are in an engine than there were
// before one was made.
func noEngineMoreThan(t *testing.T, before int) {
	t.Helper()
	for end := time.Now().Add(10 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		n := engineGoroutines()
		if n <= before {
			return
		}
		if time.Now().After(end) {
			t.Fatalf("%d goroutines are in an engine, and %d were before it was made", n, before)
		}
	}
}
