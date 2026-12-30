package gateway

import (
	"net"
	"strconv"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/listening/listeningtest"
)

// A lease that could accept nobody, because the gateway could open no file, is
// still its caller's when it can.
func TestALeaseThatCouldNotAcceptIsStillItsCallers(t *testing.T) {
	d := newDoor(t)
	lease := d.granted(acmeDatabase)
	caller := listeningtest.Later(t, net.JoinHostPort(lease.Host, strconv.Itoa(lease.Port)), func() bool {
		return strings.Contains(d.log.String(), "gateway: a lease bound to 127.0.0.1 could not accept a connection, and is trying again: ")
	})
	settled(t, "the lease dials onward", func() bool { return d.dialled() == 1 })
	d.mu.Lock()
	service := d.far[0]
	d.mu.Unlock()
	flows(t, caller, service)
}
