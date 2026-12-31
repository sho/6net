package forward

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

// A binding that can accept nobody and is stopped does not finish its pause.
func TestStoppingABindingDoesNotWaitForAPause(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := serve(t.Context(), target{}, "", &noFiles{}, t.Logf, func(context.Context, *binding, net.Conn) {})
		// The pause it is in is a second long.
		time.Sleep(1500 * time.Millisecond)
		began := time.Now()
		b.stop()
		if took := time.Since(began); took != 0 {
			t.Errorf("the stop took %s, want no wait", took)
		}
	})
}
