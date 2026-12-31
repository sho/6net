package socks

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

// A proxy that can accept nobody and is closed does not finish its pause.
func TestCloseDoesNotWaitForAPause(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p := &Proxy{ln: &noFiles{}, logf: t.Logf, done: make(chan struct{})}
		p.life, p.end = context.WithCancel(t.Context())
		p.accepting, p.accepted = context.WithCancel(p.life)
		go p.accept()
		// The pause it is in is a second long.
		time.Sleep(1500 * time.Millisecond)
		began := time.Now()
		p.Close()
		if took := time.Since(began); took != 0 {
			t.Errorf("Close took %s, want no wait", took)
		}
	})
}
