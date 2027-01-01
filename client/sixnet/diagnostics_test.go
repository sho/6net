package sixnet_test

import (
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
)

// The overlay ingress filter's status is read by itself: it is there before
// the daemon's first snapshot, and it is as old as it is whatever the age of
// the rest.
func TestDiagnosticsReadTheIngressFilterByItself(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	client := sixnet.Client{Dir: dir}
	now := time.Now()

	if _, err := client.Diagnostics(false); !state.IsNoStatus(err) {
		t.Fatalf("with nothing written: %v, want no status snapshot", err)
	}

	// Before the first snapshot: the filter, and that there is nothing else.
	if err := store.SaveIngress(state.IngressStatus{WrittenAt: now, Reason: "no nf_tables"}); err != nil {
		t.Fatal(err)
	}
	d, err := client.Diagnostics(false)
	if err != nil {
		t.Fatalf("with the filter's status and no snapshot: %v", err)
	}
	if !d.NoSnapshot || !d.Stale || d.Ingress == nil || d.Ingress.Installed || d.Ingress.Reason != "no nf_tables" || d.IngressStale {
		t.Fatalf("before the first snapshot: %+v (ingress %+v), want no snapshot and the filter not installed, freshly said", d, d.Ingress)
	}

	// A snapshot written now beside a filter status written long ago: the
	// first is fresh and the second is not.
	if err := store.SaveStatus(state.Status{WrittenAt: now, Revision: 1}); err != nil {
		t.Fatal(err)
	}
	old := time.Date(2020, 1, 1, 0, 0, 0, 0, time.UTC)
	for what, at := range map[string]time.Time{"long ago": old, "in the future": now.Add(time.Hour)} {
		if err := store.SaveIngress(state.IngressStatus{WrittenAt: at, Installed: true}); err != nil {
			t.Fatal(err)
		}
		d, err = client.Diagnostics(false)
		if err != nil {
			t.Fatal(err)
		}
		if d.Stale || d.NoSnapshot || d.Ingress == nil || !d.Ingress.Installed || !d.IngressStale {
			t.Fatalf("a filter status written %s beside a fresh snapshot: %+v (ingress %+v), want the snapshot fresh and the filter stale", what, d, d.Ingress)
		}
	}

	if err := store.SaveIngress(state.IngressStatus{WrittenAt: now, Installed: true}); err != nil {
		t.Fatal(err)
	}
	if d, err = client.Diagnostics(false); err != nil || d.Stale || d.IngressStale {
		t.Fatalf("both written now: %+v, %v, want neither stale", d, err)
	}
}
