package gateway

import (
	"testing"

	"github.com/sho/6net/client/internal/undelivered/undeliveredtest"
)

func TestALeasesListenerAcceptsPlainTCP(t *testing.T) {
	lease := NewLease([][]byte{testSecret}, reachable(), newDialRecorder(nil).dial, nil)
	listener, err := lease.listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	undeliveredtest.OnePath(t, listener.Addr().String())
}
