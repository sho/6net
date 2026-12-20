package tsnode

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func reported(text string) (string, []any) {
	return receivedErrorFormat, []any{fmt.Errorf("PollNetMap: %w", errors.New(text))}
}

func TestOnlyTheHeadsAnswerIsARevocation(t *testing.T) {
	if format, args := reported("initial fetch failed 404: node not found"); !headHoldsNoSuchNode(format, args) {
		t.Fatal("the head's answer was not recognised")
	}

	for _, text := range []string{
		"initial fetch failed 404: 404 page not found",
		"initial fetch failed 404: ",
		"initial fetch failed 404: node not found in registration cache",
		"initial fetch failed 404: node key in request does not match the one associated with this machine key",
		"initial fetch failed 400: node not found",
		"initial fetch failed 500: internal server error",
		"initial fetch failed 502: node not found",
		"initial fetch failed 503: Service Unavailable",
		io.EOF.Error(),
		io.ErrUnexpectedEOF.Error(),
		context.DeadlineExceeded.Error(),
		`Post "https://head.example/machine/map": initial fetch failed 404: node not found`,
	} {
		if format, args := reported(text); headHoldsNoSuchNode(format, args) {
			t.Errorf("%q was read as a revocation", text)
		}
	}

	// The same words on a line that is not the control client's error, such as
	// one that prints a peer's name.
	for _, args := range [][]any{nil, {nodeNotFound}, {errors.New(nodeNotFound), 1}} {
		if headHoldsNoSuchNode(receivedErrorFormat, args) {
			t.Errorf("arguments %v were read as a revocation", args)
		}
	}
	if headHoldsNoSuchNode("peer said: %v", []any{errors.New(nodeNotFound)}) {
		t.Error("another line was read as a revocation")
	}
}

// The callback runs under LocalBackend's mutex. It has to return with nobody
// listening, any number of times, while something that needs the mutex waits.
func TestTheSignalNeverWaits(t *testing.T) {
	var held sync.Mutex
	revoked := newRevocation()
	lines := 0
	logf := revoked.watch(func(string, ...any) { lines++ })
	ctx, cancel := untilClosed(t.Context(), revoked.ch)
	defer cancel(nil)

	closed := make(chan struct{})
	go func() {
		defer close(closed)
		<-ctx.Done()
		held.Lock() // as Close does
		held.Unlock()
	}()

	returned := make(chan struct{})
	go func() {
		defer close(returned)
		held.Lock()
		defer held.Unlock()
		for range 100 {
			format, args := reported("initial fetch failed 404: node not found")
			logf(format, args...)
		}
	}()
	for what, done := range map[string]chan struct{}{"the callback": returned, "the close": closed} {
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatalf("%s is blocked", what)
		}
	}
	if !errors.Is(context.Cause(ctx), ErrNodeRevoked) || !revoked.raised() || lines != 100 {
		t.Fatalf("cause %v, raised %v, %d lines passed on", context.Cause(ctx), revoked.raised(), lines)
	}
}

func TestUntilRevokedEndsWithItsParentAndIsNotARevocation(t *testing.T) {
	var none *Node
	parent, stopParent := context.WithCancel(t.Context())
	ctx, stop := none.UntilRevoked(parent)
	defer stop()
	stopParent()
	<-ctx.Done()
	if errors.Is(context.Cause(ctx), ErrNodeRevoked) {
		t.Fatal("a cancelled parent was read as a revocation")
	}
}

// The signal is read off a log line, so the line is a contract with the pinned
// genscale. A pin that rewords any part of it must fail here.
func TestThePinnedGenscaleStillSaysIt(t *testing.T) {
	out, err := exec.Command("go", "list", "-m", "-f", "{{.Dir}}", "tailscale.com").Output()
	if err != nil {
		t.Fatalf("go list: %v", err)
	}
	root := strings.TrimSpace(string(out))
	for file, lines := range map[string][]string{
		"control/controlclient/direct.go": {
			`return fmt.Errorf("initial fetch failed %d: %.200s",`,
			`res.StatusCode, strings.TrimSpace(string(msg)))`,
		},
		"control/controlclient/auto.go": {
			`err = fmt.Errorf("%s: %w", msg, err)`,
			`report(err, "PollNetMap")`,
		},
		"ipn/ipnlocal/local.go": {`b.logf("` + receivedErrorFormat + `", st.Err)`},
	} {
		source, err := os.ReadFile(filepath.Join(root, file))
		if err != nil {
			t.Fatal(err)
		}
		for _, line := range lines {
			if !strings.Contains(string(source), line) {
				t.Errorf("genscale's %s no longer has %s; see revoked.go", file, line)
			}
		}
	}
	// The same formats, put together as genscale does.
	got := fmt.Errorf("%s: %w", "PollNetMap", fmt.Errorf("initial fetch failed %d: %.200s", 404, "node not found"))
	if got.Error() != nodeNotFound {
		t.Errorf("genscale's error is %q, and this package looks for %q", got, nodeNotFound)
	}
}
