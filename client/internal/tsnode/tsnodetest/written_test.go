package tsnodetest

import (
	"testing"

	"tailscale.com/util/execqueue"
)

// What an engine has in hand when its queue is shut is waited for.
func TestAQueueThatIsShutIsWaitedFor(t *testing.T) {
	written(t)
	var queue execqueue.ExecQueue
	started, goOn := make(chan struct{}), make(chan struct{})
	queue.Add(func() {
		close(started)
		<-goOn
	})
	<-started
	queue.Shutdown()
	if !working() {
		t.Error("a queue that is shut was not at work while it still had something in hand")
	}
	close(goOn)
	written(t)
}
