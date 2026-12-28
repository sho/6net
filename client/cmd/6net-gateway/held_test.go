package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// said is the gateway's output, with each piece of it shown to the test as
// it is written.
type said struct {
	lockedBuffer
	on func(string)
}

func (s *said) Write(p []byte) (int, error) {
	s.on(string(p))
	return s.lockedBuffer.Write(p)
}

// taken says whether something holds the state directory now.
func taken(t *testing.T, dir string) bool {
	t.Helper()
	release, err := state.Occupy(dir)
	if errors.Is(err, state.ErrBusy) {
		return true
	}
	if err != nil {
		t.Error(err)
		return false
	}
	release()
	return false
}

// A gateway that is serving holds its state directory, and lets it go when
// it stops.
//
// It holds it for the whole life of its node, and of the door on that node:
// the directory is taken before the node has joined, which is before the
// inbound door is opened, and it is still held when the node has been closed
// on the way out, which is after the door has closed its connections
// (drain). A second gateway that found the directory free while the first
// still had its node up would bring a second engine up on the same identity.
func TestARunningGatewayHoldsItsStateDirectory(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	held := make(chan struct{}, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case gateway.CertPath:
			var body struct {
				Addresses []netip.Addr `json:"addresses"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Error(err)
			}
			json.NewEncoder(w).Encode(selfSigned(t, body.Addresses))
		case config.Path:
			if r.URL.Query().Has("since") {
				held <- struct{}{}
				<-r.Context().Done()
				return
			}
			json.NewEncoder(w).Encode(config.Document{
				RendererVersion: config.RendererVersion, Revision: 1, NodeID: "gateway",
				Grants: []tsnode.ConfigGrant{{Org: "acme", Address: r.Header.Get(gateway.PeerHeader)}},
			})
		default:
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	defer upstream.Close()

	store := &state.Store{Dir: t.TempDir()}
	head.Enroll(t, ctx, filepath.Join(store.Dir, state.TSNetDir))
	seedNode(t, store.Dir)
	restartEnvironment(t, store.Dir)
	t.Setenv(enroll.VarHeadURL, head.URL)
	t.Setenv(gateway.VarUpstream, upstream.URL)

	stop, cancelRun := context.WithCancel(ctx)
	defer cancelRun()
	// "joined as" is said once the node is up and before the inbound door is
	// opened on it.
	var joined, heldAtJoin, closed, heldAtClose atomic.Bool
	stdout := said{on: func(line string) {
		if strings.Contains(line, "joined as") && !joined.Swap(true) {
			heldAtJoin.Store(taken(t, store.Dir))
		}
	}}
	nodeClosed = func() {
		closed.Store(true)
		heldAtClose.Store(taken(t, store.Dir))
	}
	defer func() { nodeClosed = func() {} }()
	var stderr lockedBuffer
	done := make(chan int, 1)
	go func() { done <- run(stop, nil, &stdout, &stderr) }()
	select {
	case <-held:
	case code := <-done:
		t.Fatalf("exit %d before it was running:\n%s", code, stderr.String())
	case <-time.After(45 * time.Second):
		t.Fatalf("the gateway was not serving after 45s:\n%s", stderr.String())
	}

	if err := state.Exclusive(store.Dir, func(*state.Store) error { return nil }); !errors.Is(err, state.ErrBusy) {
		t.Errorf("the directory of a serving gateway was free to take: %v, want state.ErrBusy", err)
	}
	// A second gateway on the directory, as a deploy starts one before the
	// first is gone: it ends busy, and the first serves on.
	// It does not wait for the directory. One that did not find it held
	// would come up beside the first and stay: it is given ten seconds, so
	// that it fails here by saying so.
	var out, complaint lockedBuffer
	second, stopSecond := context.WithCancel(ctx)
	defer stopSecond()
	ended := make(chan int, 1)
	go func() { ended <- run(second, nil, &out, &complaint) }()
	select {
	case code := <-ended:
		if code != exitcodes.Temporary {
			t.Errorf("a second gateway on the directory exited %d, want %d:\n%s", code, exitcodes.Temporary, complaint.String())
		}
	case <-time.After(10 * time.Second):
		t.Errorf("a second gateway on the directory was still running after 10s: it did not find the directory held. It said %q and %q", out.String(), complaint.String())
		stopSecond()
		select {
		case <-ended:
		case <-time.After(20 * time.Second):
			t.Fatal("and it did not stop when it was told to")
		}
	}
	if !strings.Contains(complaint.String(), "in use by another 6net program") || strings.Contains(out.String(), "joined as") {
		t.Errorf("the second gateway said %q and %q, want that the directory is in use and no node joined", complaint.String(), out.String())
	}
	select {
	case code := <-done:
		t.Fatalf("the first gateway exited %d beside the second:\n%s", code, stderr.String())
	default:
	}

	if !joined.Load() || !heldAtJoin.Load() {
		t.Errorf("the gateway said it had joined: %v; with its directory held by then, before the inbound door was opened: %v", joined.Load(), heldAtJoin.Load())
	}
	if closed.Load() {
		t.Error("the node of a gateway that is serving was closed")
	}

	cancelRun()
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatalf("the gateway had not stopped 30s after it was told to:\n%s", stderr.String())
	}
	if !closed.Load() || !heldAtClose.Load() {
		t.Errorf("the node was closed on the way out: %v; with the directory still held then: %v", closed.Load(), heldAtClose.Load())
	}
	if err := state.Exclusive(store.Dir, func(*state.Store) error { return nil }); err != nil {
		t.Errorf("the directory of a gateway that stopped is still held: %v", err)
	}
}

// A gateway on a state directory something else holds exits with the code
// its container's restart policy starts it again on, 75, and brings no
// node up: no engine state is made, and the head is not asked.
func TestAGatewayOnAHeldStateDirectoryExitsBusy(t *testing.T) {
	head := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		t.Error("the head was asked by a gateway whose state directory is held")
	}))
	defer head.Close()

	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	seedNode(t, dir)
	restartEnvironment(t, dir)
	t.Setenv(enroll.VarHeadURL, head.URL)
	release, err := state.Occupy(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer release()

	var stdout, stderr lockedBuffer
	started := time.Now()
	code := run(t.Context(), nil, &stdout, &stderr)
	if code != 75 || exitcodes.Temporary != 75 {
		t.Errorf("exit %d, want 75:\n%s", code, stderr.String())
	}
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Errorf("the gateway took %s to say the directory is held: it does not wait", elapsed)
	}
	if !strings.Contains(stderr.String(), "in use by another 6net program") {
		t.Errorf("the gateway said %q, want that the directory is in use", stderr.String())
	}
	if _, err := os.Lstat(filepath.Join(dir, state.TSNetDir)); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("an engine's state was made in a directory that is held: %v", err)
	}
}
