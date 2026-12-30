package tsnode

import (
	"testing"

	"github.com/sho/6net/client/internal/undelivered/undeliveredtest"
)

// A node with an interface of its own listens on the system's sockets.
func TestAListenerOfAnInterfaceNodeAcceptsPlainTCP(t *testing.T) {
	listener, err := interfaceNode(nil, "", nil).listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	undeliveredtest.OnePath(t, listener.Addr().String())
}
