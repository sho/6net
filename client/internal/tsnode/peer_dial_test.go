package tsnode

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"strings"
	"testing"

	"tailscale.com/ipn/ipnstate"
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
	// The engine holds what the document grants, until a test says otherwise.
	var held []netip.Addr
	for _, grant := range grants {
		held = append(held, grant.Address)
	}
	n.status = engineHolds(held...)
	return n, &asked
}

// engineHolds is the engine's status seam saying that it holds these.
func engineHolds(held ...netip.Addr) func(context.Context) (*ipnstate.Status, error) {
	return func(context.Context) (*ipnstate.Status, error) {
		return &ipnstate.Status{Self: &ipnstate.PeerStatus{TailscaleIPs: held}}, nil
	}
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

// The engine delivers to itself whatever it holds, whatever the last config
// document named. An address of the node's that no grant names is refused all
// the same.
func TestDialPeerRefusesAnAddressTheEngineHoldsThatNoGrantNames(t *testing.T) {
	n, asked := dialled(t, Grant{Org: "acme", Address: addr(t, "fd06:6e7:0:1::1")})
	n.status = engineHolds(addr(t, "100.64.0.9"), addr(t, "fd06:6e7:0:1::1"), addr(t, "fd06:6e7:0:1::5"), addr(t, "fd06:6e7:0:4::2"))

	for _, own := range []string{"[fd06:6e7:0:1::5]:22", "[fd06:6e7:0:4::2]:22", "[fd06:6e7:0:1:0:0:0:5]:8080"} {
		_, err := n.DialPeer(context.Background(), netip.MustParseAddrPort(own))
		if !errors.Is(err, ErrOwnAddress) {
			t.Fatalf("DialPeer(%s), which the engine holds = %v, want ErrOwnAddress", own, err)
		}
	}
	if len(*asked) != 0 {
		t.Fatalf("a dial to an address the engine holds reached the engine: %v", *asked)
	}

	// The address beside it is a peer's.
	peer := netip.MustParseAddrPort("[fd06:6e7:0:1::6]:22")
	if _, err := n.DialPeer(context.Background(), peer); errors.Is(err, ErrOwnAddress) {
		t.Fatalf("DialPeer refused a peer: %v", err)
	}
	if len(*asked) != 1 || (*asked)[0] != peer {
		t.Fatalf("the engine was asked for %v, want one dial to %s", *asked, peer)
	}
}

// An engine that cannot say what it holds is not an engine that holds nothing.
func TestDialPeerDialsNothingWhenTheEngineCannotSayWhatItHolds(t *testing.T) {
	peer := netip.MustParseAddrPort("[fd06:6e7:0:1::2]:8080")
	for name, status := range map[string]func(context.Context) (*ipnstate.Status, error){
		"an error": func(context.Context) (*ipnstate.Status, error) { return nil, errors.New("the engine is not up") },
		"nothing":  func(context.Context) (*ipnstate.Status, error) { return nil, nil },
		"no self":  func(context.Context) (*ipnstate.Status, error) { return &ipnstate.Status{}, nil },
	} {
		n, asked := dialled(t, Grant{Org: "acme", Address: addr(t, "fd06:6e7:0:1::1")})
		n.status = status
		_, err := n.DialPeer(context.Background(), peer)
		if err == nil || errors.Is(err, ErrOwnAddress) || !strings.Contains(err.Error(), "is not known") {
			t.Fatalf("%s: DialPeer = %v, want an error that says it is not known whose the address is", name, err)
		}
		if len(*asked) != 0 {
			t.Fatalf("%s: the engine was asked for %v", name, *asked)
		}
		// What a grant names needs no engine to be known.
		if _, err := n.DialPeer(context.Background(), netip.MustParseAddrPort("[fd06:6e7:0:1::1]:22")); !errors.Is(err, ErrOwnAddress) {
			t.Fatalf("%s: DialPeer to a granted address = %v, want ErrOwnAddress", name, err)
		}
	}
}

func TestHoldsIsTheGrantsAndTheEnginesAddressesHoweverWritten(t *testing.T) {
	n, _ := dialled(t, Grant{Org: "acme", Address: addr(t, "fd06:6e7:0:1::1")})
	n.status = engineHolds(addr(t, "100.64.0.9"), addr(t, "fd06:6e7:0:1::1"), addr(t, "fd06:6e7:0:2::7"))

	for in, want := range map[string]bool{
		"fd06:6e7:0:1::1":      true,  // granted
		"fd06:6e7:0:2::7":      true,  // the engine's, and in no grant
		"100.64.0.9":           true,  // the engine's
		"::ffff:100.64.0.9":    true,  // the same, mapped
		"fd06:6e7:0:2::7%eth0": true,  // the same, with a zone
		"fd06:6e7:0:1::2":      false, // a peer
		"fd06:6e7:0:2::8":      false,
		"100.64.0.10":          false,
		"127.0.0.1":            false,
	} {
		got, err := n.Holds(context.Background(), netip.MustParseAddr(in))
		if err != nil || got != want {
			t.Errorf("Holds(%s) = %v, %v, want %v", in, got, err, want)
		}
	}
}
