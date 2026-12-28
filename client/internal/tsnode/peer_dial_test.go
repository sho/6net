package tsnode

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"testing"
)

// dialled is a node whose dial seam records what it is handed and connects
// nothing.
func dialled(t *testing.T, grants ...Grant) (*Node, *[]netip.AddrPort) {
	t.Helper()
	var asked []netip.AddrPort
	n := testNode(nil)
	n.dial = func(_ context.Context, _ netip.Addr, dst netip.AddrPort) (net.Conn, error) {
		asked = append(asked, dst)
		return nil, errors.New("dialled: nothing answers in a test")
	}
	n.SetGrants(grants)
	return n, &asked
}

func TestDialPeerRefusesThisNodesOwnAddressesBeforeAnythingIsDialled(t *testing.T) {
	n, asked := dialled(t,
		Grant{Org: "acme", Address: addr(t, "fd06:6e7:0:1::1")},
		Grant{Org: "beta", Address: addr(t, "fd06:6e7:0:2::7")},
	)

	// A dial to itself never leaves the process: the engine hands it straight
	// to this node's own listeners, and the head's rules are not asked.
	for _, own := range []string{"[fd06:6e7:0:1::1]:22", "[fd06:6e7:0:2::7]:49567", "[fd06:6e7:0:1:0:0:0:1]:8080"} {
		_, err := n.DialPeer(context.Background(), netip.MustParseAddrPort(own))
		if !errors.Is(err, ErrOwnAddress) {
			t.Fatalf("DialPeer(%s) = %v, want ErrOwnAddress", own, err)
		}
	}
	if len(*asked) != 0 {
		t.Fatalf("a dial to this node's own address reached the engine: %v", *asked)
	}
}

func TestDialPeerDialsAPeerAsDialInOrgDoes(t *testing.T) {
	n, asked := dialled(t, Grant{Org: "acme", Address: addr(t, "fd06:6e7:0:1::1")})

	peer := netip.MustParseAddrPort("[fd06:6e7:0:1::2]:8080")
	if _, err := n.DialPeer(context.Background(), peer); errors.Is(err, ErrOwnAddress) {
		t.Fatalf("DialPeer refused a peer as this node's own address: %v", err)
	}
	if len(*asked) != 1 || (*asked)[0] != peer {
		t.Fatalf("the engine was asked for %v, want one dial to %s", *asked, peer)
	}

	// An organization this node is not in has no source to dial from.
	if _, err := n.DialPeer(context.Background(), netip.MustParseAddrPort("[fd06:6e7:0:9::1]:80")); !errors.Is(err, ErrNoGrant) {
		t.Fatalf("DialPeer into an organization with no grant = %v, want ErrNoGrant", err)
	}
	if len(*asked) != 1 {
		t.Fatalf("a dial with no grant reached the engine: %v", *asked)
	}
}
