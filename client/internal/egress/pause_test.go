package egress

import (
	"context"
	"net"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/synctest"
	"time"
)

// noFiles is a listener that can open no file, until it is closed.
type noFiles struct {
	net.Listener
	closed atomic.Bool
}

func (l *noFiles) Accept() (net.Conn, error) {
	if l.closed.Load() {
		return nil, net.ErrClosed
	}
	return nil, syscall.EMFILE
}

func (l *noFiles) Close() error { l.closed.Store(true); return nil }

// A loopback proxy that can accept nobody ends with its listener once its owner
// is done, and does not finish its pause. So does a relay that is shut.
func TestAnEndThatStopsDoesNotWaitForAPause(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		done, stop := context.WithCancel(t.Context())
		relay := &Relay{Log: t.Logf}
		for name, c := range map[string]struct {
			serve func(net.Listener) error
			stop  func()
		}{
			"the loopback proxy": {(&Preflight{Log: t.Logf, Done: done.Done()}).Serve, stop},
			"the relay":          {relay.Serve, func() { _ = relay.Shutdown(t.Context()) }},
		} {
			ln, over := &noFiles{}, make(chan struct{})
			go func() { _ = c.serve(ln); close(over) }()
			// The pause it is in is a second long.
			time.Sleep(1500 * time.Millisecond)
			began := time.Now()
			_ = ln.Close()
			c.stop()
			<-over
			if took := time.Since(began); took != 0 {
				t.Errorf("%s took %s to end, want no wait", name, took)
			}
		}
	})
}
