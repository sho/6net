package tsnodetest

import (
	"context"
	"encoding/pem"
	"net/http/httptest"
	"net/netip"
	"sync/atomic"
	"testing"

	"github.com/sho/6net/client/internal/tsnode"
	"tailscale.com/tailcfg"
)

// names is what a map says of names where it names 6net's gateway at each of
// gateways: the platform's name, and the search domain of an organization under
// another.
func names(gateways []string) *tailcfg.DNSConfig {
	said := &tailcfg.DNSConfig{Domains: []string{"acme.mesh.example"}}
	for _, addr := range gateways {
		said.ExtraRecords = append(said.ExtraRecords, tailcfg.DNSRecord{Name: "control.example", Value: addr})
	}
	return said
}

// PairNaming is Pair, where the first node's map has names: the platform's name for
// each of gateways, and a link of an organization's and a public name, each to the
// second node's address.
// name has the map name other gateways instead. It names none to begin with.
func PairNaming(t *testing.T, ctx context.Context, first, second netip.Addr) (one, other *tsnode.Node, name func(gateways ...string)) {
	t.Helper()
	linked := func(gateways []string) *tailcfg.DNSConfig {
		said := names(gateways)
		said.ExtraRecords = append(said.ExtraRecords,
			tailcfg.DNSRecord{Name: "printer.acme.mesh.example", Value: second.String()},
			tailcfg.DNSRecord{Name: "www.mesh.example", Value: second.String()})
		return said
	}
	one, other, _, rename := pair(t, ctx, first, second, linked(nil))
	return one, other, func(gateways ...string) { t.Helper(); rename(linked(gateways)) }
}

// Given is a node that was given another machine's address for 6net's gateway.
// Nothing may speak to it there while the network does not name it.
type Given struct {
	Node *tsnode.Node
	// Own is the node's addresses, as a join answers them.
	Own []netip.Addr
	// At is the address it was given. The machine that has it listens there, and
	// the network knows it by a link's name.
	At netip.AddrPort
	// Name has the network name 6net's gateway at each of the addresses given,
	// and no longer at any other. It names none to begin with.
	Name func(gateways ...string)
	// CA is roots that can be read, for what it was given with the address.
	CA string

	t      *testing.T
	spoken atomic.Int32
}

// GivenAnother brings the two up.
func GivenAnother(t *testing.T, ctx context.Context) *Given {
	t.Helper()
	g := &Given{t: t, At: netip.MustParseAddrPort("[fd06:6e7:0:1::b]:443")}
	node, other, name := PairNaming(t, ctx, netip.MustParseAddr("fd06:6e7:0:1::a"), g.At.Addr())
	g.Node, g.Name = node, name
	shown := httptest.NewTLSServer(nil)
	defer shown.Close()
	g.CA = string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: shown.Certificate().Raw}))
	own, err := node.AdoptAddresses(ctx)
	if err != nil {
		t.Fatal(err)
	}
	g.Own = own
	ln, err := other.Listen(g.At.Addr(), g.At.Port())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			g.spoken.Add(1)
			conn.Close()
		}
	}()
	return g
}

// Spoken is how many connections were made to the address given.
func (g *Given) Spoken() int { return int(g.spoken.Load()) }

// Silent fails the test if there was one.
func (g *Given) Silent() {
	g.t.Helper()
	if n := g.Spoken(); n != 0 {
		g.t.Errorf("the address given was spoken to %d times, and the network does not name it", n)
	}
}
