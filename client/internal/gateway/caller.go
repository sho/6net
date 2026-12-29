package gateway

import (
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// callersEnd is the gateway's connection to a lease's caller, as the lease
// uses it. It keeps two rules the connection itself does not.
//
// **A read says the end of the stream only where the caller ended its side.**
// The system gives the error of a connection that broke to the first call
// that meets it, and every read after that says the end of the stream. The
// first may be the write of the copy going the other way. So a read that is
// told the stream has ended asks what became of the writes first (broke).
//
// **Reset does not cut an answer that ended.** Once the caller has been told
// that its service has nothing more to say, what is queued for it is the rest
// of a whole answer, and closing the connection the ordinary way delivers it.
//
// One copy reads it and one writes it, and CloseWrite and Reset may come from
// anywhere.
type callersEnd struct {
	net.Conn

	// writing is held through each write, and failed is the error one ended
	// with that was not its deadline.
	writing sync.Mutex
	failed  error
	// asked says the reading half wants to know what became of the writes,
	// answered is closed when it does, and broken is the answer. It asks once:
	// a stream ends once.
	asks     sync.Once
	asked    atomic.Bool
	answered chan struct{}
	broken   bool
	// until is the deadline the writing half set last, and resumed that it
	// has set it again after it was asked. They are the writing half's own.
	until   time.Time
	resumed bool

	// ending is held through CloseWrite and Reset, and whole says the caller
	// has been told that its answer has ended.
	ending sync.Mutex
	whole  bool
}

// callers is conn as a lease uses it.
func callers(conn net.Conn) *callersEnd {
	if c, ok := conn.(*callersEnd); ok {
		return c
	}
	return &callersEnd{Conn: conn, answered: make(chan struct{})}
}

// errCallerBroke is what a read ends with where the caller's connection broke
// and a write was told how.
var errCallerBroke = errors.New("gateway: the caller's connection broke before the caller ended its side")

func (c *callersEnd) Read(b []byte) (int, error) {
	n, err := c.Conn.Read(b)
	if errors.Is(err, io.EOF) && c.broke() {
		err = errCallerBroke
	}
	return n, err
}

// broke reports whether a write was told that the connection broke, for a
// read that has just been told that the stream ended.
//
// A write that is under way may have been told and not have come back with it
// yet, so it is waited for. On a connection that is open it could be a long
// wait, for a caller that is slow to read, so its deadline is brought forward
// and it goes on afterwards as it was (Write).
//
// EPIPE is not such an error. A system answers it to a write on a connection
// whose far end had already ended its side when it was reset, and to one on a
// connection it has nothing else to say about; the end that was read stands.
func (c *callersEnd) broke() bool {
	c.asks.Do(func() {
		c.asked.Store(true)
		_ = c.Conn.SetWriteDeadline(time.Unix(1, 0))
		c.writing.Lock()
		c.broken = c.failed != nil && !errors.Is(c.failed, syscall.EPIPE)
		c.writing.Unlock()
		close(c.answered)
	})
	return c.broken
}

func (c *callersEnd) Write(b []byte) (int, error) {
	var wrote int
	for {
		n, asked, err := c.write(b[wrote:])
		wrote += n
		if !asked {
			return wrote, err
		}
		// The reading half has asked. It is answered, and the deadline is the
		// one this half set.
		<-c.answered
		c.resumed = true
		_ = c.Conn.SetWriteDeadline(c.until)
	}
}

// write is one write, and whether it was not made, or was called back, because
// the reading half asked what had become of the writes.
//
// Whether it asked is looked at after this half last set a deadline and
// before the write, and the deadline that calls a write back is set after the
// asking. So a write either sees that it was asked or is called back.
func (c *callersEnd) write(b []byte) (n int, asked bool, err error) {
	c.writing.Lock()
	defer c.writing.Unlock()

	if !c.resumed && c.asked.Load() {
		return 0, true, nil
	}
	n, err = c.Conn.Write(b)
	switch {
	case err == nil:
	case !timedOut(err):
		if c.failed == nil {
			c.failed = err
		}
	case !c.resumed && c.asked.Load() && n >= 0 && n <= len(b):
		return n, true, nil
	}
	return n, false, err
}

func (c *callersEnd) SetWriteDeadline(at time.Time) error {
	c.until = at
	return c.Conn.SetWriteDeadline(at)
}

// CloseWrite tells the caller that its answer has ended.
func (c *callersEnd) CloseWrite() error {
	c.ending.Lock()
	defer c.ending.Unlock()
	c.whole = true
	if half, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return half.CloseWrite()
	}
	return c.Conn.Close()
}

// Reset closes the connection so that a caller whose answer has not ended
// reads an error and not the end of the stream. One whose answer has is
// closed the ordinary way.
func (c *callersEnd) Reset() error {
	c.ending.Lock()
	defer c.ending.Unlock()
	if c.whole {
		return c.Conn.Close()
	}
	reset(c.Conn)
	return nil
}
