package socks

import (
	"testing"

	"github.com/sho/6net/client/internal/undelivered/undeliveredtest"
)

func TestTheProxyAcceptsPlainTCP(t *testing.T) {
	address, _, _ := loopback(t, "")
	undeliveredtest.OnePath(t, address)
}
