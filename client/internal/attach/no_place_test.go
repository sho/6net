package attach

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// A daemon that begins to wait for a place finds a handoff that was left
// before it did, for the daemon that ran before it. It answers that one as it
// answers any other while it waits, at once and before its first look: the
// device has no place, and running the command again would not help until it
// has one. "The daemon was starting" would send the person round again.
func TestAHandoffWaitingWhenTheDaemonBeginsToWaitIsToldTheDeviceHasNoPlace(t *testing.T) {
	store := joined(t)
	hold(t, store.Dir)

	done := make(chan error, 1)
	go func() {
		_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 10 * time.Second},
			Deps{Poll: 5 * time.Millisecond})
		done <- err
	}()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := os.Lstat(filepath.Join(store.Dir, "attach.json")); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the command left nothing for the daemon")
		}
		time.Sleep(2 * time.Millisecond)
	}

	// The daemon begins to wait, and never looks again: no tick comes.
	ctx, stop := context.WithCancel(t.Context())
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		Watcher{Store: store, Ticks: make(chan time.Time)}.RunWithNoPlace(ctx)
	}()
	t.Cleanup(func() { stop(); <-stopped })

	select {
	case err := <-done:
		if code, _ := exitcodes.Of(err); !errors.Is(err, ErrNoPlace) || code != exitcodes.Usage {
			t.Fatalf("run = %v (exit %d), want it said that the device has no place, exit %d", err, code, exitcodes.Usage)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the handoff that was waiting was not answered before the daemon's first look")
	}
	if claims := mustClaims(t, store); len(claims) != 1 {
		t.Fatalf("claims = %+v, want nothing recorded", claims)
	}
	noSecretOnDisk(t, store.Dir)
}
