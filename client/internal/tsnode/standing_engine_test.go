package tsnode_test

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"testing"
	"time"

	"tailscale.com/tailcfg"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// The record over a real engine, which is what holds its parts together: the
// node reads its rules from the engine it has, sees that they changed by the
// engine's own filter being another one, and closes on a tick of its own.

const (
	ownFirst  = "fd06:6e7:0:1::a"
	ownSecond = "fd06:6e7:0:2::b"
	somebody  = "fd06:6e7:0:1::c"
)

func tcpRule(src, dst string, port uint16) tailcfg.FilterRule {
	return tailcfg.FilterRule{
		SrcIPs:   []string{src + "/128"},
		DstPorts: []tailcfg.NetPortRange{{IP: dst + "/128", Ports: tailcfg.PortRange{First: port, Last: port}}},
		IPProto:  []int{6},
	}
}

// shut is a connection that only knows whether it was closed.
type shut struct {
	net.Conn
	mu     sync.Mutex
	closed bool
}

func (c *shut) Close() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.closed = true
	return nil
}

func (c *shut) isClosed() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.closed
}

func within(t *testing.T, d time.Duration, what string, so func() bool) {
	t.Helper()
	for deadline := time.Now().Add(d); time.Now().Before(deadline); time.Sleep(20 * time.Millisecond) {
		if so() {
			return
		}
	}
	t.Fatalf("not within %s: %s", d, what)
}

// A rule the head gives reaches the record, and a rule it takes away closes
// the connection the rule admitted, a grace later and not before, with no
// further map to prompt it.
func TestARealEnginesRulesReachTheRecordAndAWithdrawalCloses(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	node, rule := tsnodetest.RuledNode(t, ctx, []string{ownFirst})
	defer node.Close()
	node.HoldToRules(tsnode.Options{Logf: t.Logf})
	src, dst := netip.MustParseAddr(somebody), netip.MustParseAddr(ownFirst)

	// The engine has been up a while and the record has read its first map
	// by the time the head gives the rule: the rule is seen only if the
	// record notices that the engine's rules changed.
	within(t, 20*time.Second, "the record reads a first map", func() bool {
		rule([]tailcfg.FilterRule{tcpRule(somebody, ownFirst, 9399)})
		return node.Admits(src, dst, 9399)
	})
	rule([]tailcfg.FilterRule{tcpRule(somebody, ownFirst, 9301)})
	within(t, 20*time.Second, "a rule the head gave is one the record admits by", func() bool { return node.Admits(src, dst, 9301) })

	conn := &shut{}
	node.HoldAccepted(conn, src, dst, 9301)
	time.Sleep(tsnode.Grace + time.Second)
	if conn.isClosed() {
		t.Fatal("closed under a rule that admits it")
	}

	rule([]tailcfg.FilterRule{tcpRule(somebody, ownFirst, 9302)}) // the rule goes
	gone := time.Now()
	within(t, 20*time.Second, "the record learns that the rule went", func() bool { return !node.Admits(src, dst, 9301) })
	within(t, tsnode.Grace+10*time.Second, "the connection is closed after the rule went", conn.isClosed)
	if took := time.Since(gone); took < tsnode.Grace {
		t.Fatalf("closed %s after the rule went, inside the grace of %s", took.Round(time.Millisecond), tsnode.Grace)
	}
}

// Over a real engine, a rule that the head takes away resets a connection a
// listener accepted under it: its far end reads what had reached it and then
// an error. One whose program had ended its side gives its far end the whole
// answer and its end.
func TestARealNodeResetsWhatItsRulesStopAdmitting(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	node, rule := tsnodetest.RuledNode(t, ctx, []string{ownFirst, ownSecond})
	defer node.Close()
	first, second := netip.MustParseAddr(ownFirst), netip.MustParseAddr(ownSecond)
	node.SetGrants([]tsnode.Grant{{Org: "first", Address: first}, {Org: "second", Address: second}})

	// Both ends are this node's, which no rule is asked about, so the accepted
	// ends are put in the record as connections from somebody else.
	cutFar, cutNear := connectedOver(t, ctx, node, first, second)
	wholeFar, wholeNear := connectedOver(t, ctx, node, first, second)
	node.HoldToRules(tsnode.Options{Logf: t.Logf})
	src := netip.MustParseAddr(somebody)
	within(t, 20*time.Second, "the record has the rule", func() bool {
		rule([]tailcfg.FilterRule{tcpRule(somebody, ownFirst, 9399)})
		return node.Admits(src, first, 9399)
	})
	cut := node.HoldAccepted(cutNear, src, first, 9399)
	whole := node.HoldAccepted(wholeNear, src, first, 9399)

	for _, conn := range []net.Conn{cut, whole} {
		if _, err := io.WriteString(conn, "an answer"); err != nil {
			t.Fatal(err)
		}
	}
	if err := whole.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	// It is one segment, and all of it is there once some of it is.
	_ = cutFar.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.ReadFull(cutFar, make([]byte, 1)); err != nil {
		t.Fatal(err)
	}

	rule([]tailcfg.FilterRule{tcpRule(somebody, ownFirst, 9302)}) // the rule goes
	_ = cut.SetReadDeadline(time.Now().Add(20 * time.Second))
	if _, err := cut.Read(make([]byte, 1)); !errors.Is(err, tsnode.ErrWithdrawn) {
		t.Fatalf("the program that held the connection read %v, want %v", err, tsnode.ErrWithdrawn)
	}
	_ = cutFar.SetReadDeadline(time.Now().Add(10 * time.Second))
	if got, err := io.ReadAll(cutFar); string(got) != "n answer" || err == nil || isTimeout(err) {
		t.Errorf("the far end read %q and then %v (nil is the end of the stream), want the rest and a reset", got, err)
	}
	_ = wholeFar.SetReadDeadline(time.Now().Add(10 * time.Second))
	if got, err := io.ReadAll(wholeFar); string(got) != "an answer" || err != nil {
		t.Errorf("the far end of an answer that ended read %q and then %v, want all of it and the end of the stream", got, err)
	}
}

// What the engine does with a connection from one of the node's own addresses
// to another, and what the record does with it, are the same thing: the
// engine carries it with no rule for it, and the record leaves it open.
func TestARealEngineCarriesAConnectionBetweenItsOwnAddressesAndTheRecordLeavesIt(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	node, rule := tsnodetest.RuledNode(t, ctx, []string{ownFirst, ownSecond})
	defer node.Close()
	node.HoldToRules(tsnode.Options{Logf: t.Logf})
	first, second := netip.MustParseAddr(ownFirst), netip.MustParseAddr(ownSecond)
	node.SetGrants([]tsnode.Grant{{Org: "first", Address: first}, {Org: "second", Address: second}})
	// Rules, and none of them for this: the record has a map to hold it to.
	rule([]tailcfg.FilterRule{tcpRule(somebody, ownFirst, 9399)})
	within(t, 20*time.Second, "the record has the head's rules", func() bool {
		return node.Admits(netip.MustParseAddr(somebody), first, 9399)
	})

	ln, err := node.Listen(first, 9301)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	accepted := make(chan net.Conn, 1)
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		accepted <- conn
		io.Copy(conn, conn) // says back what it is told
	}()

	conn, err := node.DialBound(ctx, second, netip.AddrPortFrom(first, 9301))
	if err != nil {
		t.Fatalf("the engine did not carry a connection from one of the node's own addresses to another: %v", err)
	}
	defer conn.Close()
	if !tsnode.Held(conn) {
		t.Fatal("the dialled end is not in the record: this says nothing about it")
	}
	said := func(word string) error {
		if _, err := conn.Write([]byte(word)); err != nil {
			return err
		}
		conn.SetReadDeadline(time.Now().Add(10 * time.Second))
		got := make([]byte, len(word))
		if _, err := io.ReadFull(conn, got); err != nil {
			return err
		}
		if string(got) != word {
			return errors.New("said back " + string(got))
		}
		return nil
	}
	if err := said("one"); err != nil {
		t.Fatalf("the connection does not carry: %v", err)
	}
	far := <-accepted
	defer far.Close()
	if !tsnode.Held(far) {
		t.Fatal("the accepted end is not in the record")
	}

	// Well past the grace, with rules in place that do not admit it.
	time.Sleep(tsnode.Grace + 2*time.Second)
	if err := said("two"); err != nil {
		t.Fatalf("a connection between the node's own addresses was closed for want of a rule: %v", err)
	}
}

// Up, the way a node comes up in userspace mode, starts the record, and gives the
// engine it built a limit to close in.
func TestUpStartsTheRecord(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	node := head.Up(t, ctx, t.TempDir(), t.Logf)
	if !node.HoldsToRules() {
		t.Fatal("a node Up brought up does not hold its connections to its rules")
	}
	if !node.Says() {
		t.Error("a node Up brought up has nowhere to say that it did not wait for its engine")
	}
	if within := node.CloseWithin(); within != 5*time.Second {
		t.Errorf("a node Up brought up waits %s for its engine to close, want 5s", within)
	}
}
