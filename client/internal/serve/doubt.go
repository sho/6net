package serve

import (
	"sync"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/overlayhttp"
)

// doubt has the status say that the gateway shows a certificate that this node's
// roots do not vouch for, from when it does until the gateway has answered one
// request that was verified. It is for a node that has applied no document: the
// roots are then the ones it was enrolled with, and no document can bring others.
// The requests go on as they do over any other failure.
type doubt struct {
	// mark begins the word in the status.
	mark func() *enroll.UnconfirmedMark

	mu      sync.Mutex
	marked  *enroll.UnconfirmedMark
	settled bool
}

// heard takes what one request to the gateway ended with. A nil doubt hears
// nothing.
func (d *doubt) heard(err error) {
	if d == nil {
		return
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	switch {
	case err == nil:
		d.end()
	case overlayhttp.Untrusted(err) && !d.settled && d.marked == nil:
		d.marked = d.mark()
	}
}

// settle ends it for good: a document has been applied, or the daemon is ending.
func (d *doubt) settle() {
	if d == nil {
		return
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	d.settled = true
	d.end()
}

func (d *doubt) end() {
	if d.marked != nil {
		d.marked.End()
		d.marked = nil
	}
}
