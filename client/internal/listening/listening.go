// Package listening is how whoever has a listener goes on accepting from it.
//
// An accept can fail while the listener is open: the process, or the system,
// has as many files open as it may, or is short of memory. What was missing
// comes back, and so do callers: on Linux those that were waiting still are, and
// on macOS the system has closed the one there was no file for. So a loop over a
// listener ends when the listener is closed, and not before.
package listening

import (
	"errors"
	"net"
	"os"
	"time"
)

// The pause after an accept that failed is shortest at first, twice as long
// after each that fails next, and never more than longest.
const (
	shortest = 5 * time.Millisecond
	longest  = time.Second
)

// every is how often a loop says that it cannot accept, at the most.
const every = 10 * time.Second

// Loop is one loop over a listener. It is for one goroutine.
type Loop struct {
	Listener net.Listener
	// Done, where it is set, ends the loop as the listener's closing does. It is
	// for whoever cannot say that a listener that was closed answers
	// net.ErrClosed, and for a loop that is not to finish its pause.
	Done <-chan struct{}
	// Log is told why nothing can be accepted, once in every at the most, in a
	// line that begins with Name. Nil is silence.
	Log  func(format string, args ...any)
	Name string

	said time.Time
}

// Accept is the next connection. An error is the loop's end: the listener is
// closed, or the time it was given (SetDeadline) is up, or Done is closed. After
// any other the accept is made again.
func (l *Loop) Accept() (net.Conn, error) {
	for pause := shortest; ; pause = min(2*pause, longest) {
		conn, err := l.Listener.Accept()
		if err == nil || errors.Is(err, net.ErrClosed) || errors.Is(err, os.ErrDeadlineExceeded) {
			return conn, err
		}
		select {
		case <-l.Done:
			return nil, err
		default:
		}
		if now := time.Now(); l.Log != nil && (l.said.IsZero() || now.Sub(l.said) >= every) {
			l.said = now
			l.Log("%scould not accept a connection, and is trying again: %v", l.Name, err)
		}
		select {
		case <-l.Done:
			return nil, err
		case <-time.After(pause):
		}
	}
}
