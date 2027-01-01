package tsnodetest

import (
	"bytes"
	"runtime"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
)

// Close closes node and waits until its engine writes nothing more in the
// node's directory. A test that then starts a node there, or removes the
// directory, closes the one before with it.
//
// The node's own Close can be over while the library is still taking on the last
// netmap its head sent, which it writes to the cache that a start removes. Only
// nodes that follow one another in one process can meet that.
func Close(t *testing.T, node *tsnode.Node) {
	t.Helper()
	node.Close()
	written(t)
}

// written waits until no engine in this process is taking on what its head said.
// An engine does that in a queue, which does not say when it has stopped once it
// is shut, so this looks for the goroutine that does the work. A closed engine
// starts no other, and one that is up is soon idle.
func written(t *testing.T) {
	t.Helper()
	for end := time.Now().Add(30 * time.Second); working(); time.Sleep(time.Millisecond) {
		if time.Now().After(end) {
			t.Fatal("an engine was still taking on what its head had said")
		}
	}
}

// working reports whether a queue of the library's is at work.
func working() bool {
	for size := 1 << 20; ; size *= 2 {
		stacks := make([]byte, size)
		if n := runtime.Stack(stacks, true); n < size {
			return bytes.Contains(stacks[:n], []byte("tailscale.com/util/execqueue.(*ExecQueue).run("))
		}
	}
}
