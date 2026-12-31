package forward

import (
	"net/netip"
	"slices"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/listening/listeningtest"
)

// saidThat is whether a line that begins so was logged.
func saidThat(lines []string, begins string) bool {
	return slices.ContainsFunc(lines, func(line string) bool { return strings.HasPrefix(line, begins) })
}

// A forward that could accept nobody, because the client could open no file,
// carries again when it can.
func TestAForwardThatCouldNotAcceptCarriesLater(t *testing.T) {
	const cannot = "could not accept a connection, and is trying again: "
	h := newHarness(t)
	h.echo()
	h.apply(document(vmrunner("approved", true)))
	conn := listeningtest.Later(t, h.listener().Addr().String(), func() bool {
		return saidThat(h.said(), "forward "+h.forwarder.Spec.String()+": "+cannot)
	})
	if got, err := roundTrip(conn, "waited"); err != nil || got != "WAITED\n" {
		t.Errorf("a peer read %q, %v", got, err)
	}
}

// So does a share.
func TestAShareThatCouldNotAcceptCarriesLater(t *testing.T) {
	h := newShared(t)
	h.apply(document(share("api", 8080, "approved")))
	at := netip.MustParseAddrPort("[" + nodeAddress + "]:8080")
	conn := listeningtest.Later(t, h.bound[at].Addr().String(), func() bool {
		return saidThat(h.said(), "share: "+at.String()+" could not accept a connection, and is trying again: ")
	})
	if got, err := roundTrip(conn, "waited"); err != nil || got != "8080 WAITED\n" {
		t.Errorf("a peer read %q, %v", got, err)
	}
}
