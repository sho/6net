//go:build !linux

package tsnode

import (
	"net"

	"github.com/sho/6net/client/internal/undelivered"
)

// overlayListen is interface mode's listen where the listener is bound to the
// overlay address alone. Binding it to the interface as well is Linux's
// (listen_linux.go), where the ingress filter is.
func overlayListen(string) func(network, addr string) (net.Listener, error) {
	return undelivered.Listen
}
