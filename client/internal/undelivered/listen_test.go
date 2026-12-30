package undelivered

import (
	"net"
	"testing"

	"github.com/sho/6net/client/internal/undelivered/undeliveredtest"
)

// What a listener is told holds on every system, and what a caller gets where
// there is Multipath TCP.
func TestAListenerAcceptsPlainTCP(t *testing.T) {
	var usual net.ListenConfig
	if config := onePath(); !usual.MultipathTCP() || config.MultipathTCP() {
		t.Errorf("a listener takes Multipath TCP: %v, and one that is told nothing: %v", config.MultipathTCP(), usual.MultipathTCP())
	}
	listener, err := Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	undeliveredtest.OnePath(t, listener.Addr().String())
}
