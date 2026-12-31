package forward

import (
	"context"
	"io"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A node in two organizations shares a port in the second, and its peer there
// lets nothing in. The node is closed as soon as the shares are stopped, and
// every connection the peer has open, and only reads, ends with an error.
func TestAPeerInASecondOrganizationHearsThatANodeStops(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	first, second := netip.MustParseAddr("fd06:6e7:0:1::1"), netip.MustParseAddr("fd06:6e7:0:2::1")
	peer := netip.MustParseAddr("fd06:6e7:0:2::2")
	nodes, stop := tsnodetest.Among(t, ctx,
		tsnodetest.Member{At: []netip.Addr{first, second}, Lets: []tsnodetest.Rule{{From: peer, To: second, Port: 8080}}},
		tsnodetest.Member{At: []netip.Addr{peer}},
	)

	asked := make(chan bool, 100)
	shares := &Shares{
		// Whose a connection is, is not what this is about, and to ask the engine
		// on a Mac takes a fifth of a second for each.
		Attribute: func(_ context.Context, remote netip.AddrPort, _ netip.Addr) (netip.Addr, error) {
			return remote.Addr(), nil
		},
		Listen: nodes[0].Listen, Self: nodes[0].Holds, Log: t.Logf,
		Ask: func(ctx context.Context, local, far netip.Addr) bool {
			answered := nodes[0].Ask(ctx, local, far)
			asked <- answered
			return answered
		},
		Dial: func(context.Context, uint16) (net.Conn, error) {
			near, far := net.Pipe()
			go func() { _, _ = io.WriteString(far, "hello"); _, _ = io.Copy(io.Discard, far) }()
			return near, nil
		},
	}
	t.Cleanup(shares.Stop)
	daemon, told := context.WithCancel(ctx)
	defer told()
	shares.Apply(daemon, &config.Document{
		Grants:   []tsnode.ConfigGrant{{Org: "one", Address: first.String()}, {Org: "two", Address: second.String()}},
		Services: []config.Service{{ID: "s", Kind: "api", Org: "two", Port: 8080, State: "approved", Address: second.String()}},
	})

	const open = 40
	ended, opened := make(chan error, open), make(chan net.Conn, open)
	for range open {
		go func() {
			conn, err := nodes[1].DialInOrg(ctx, netip.AddrPortFrom(second, 8080))
			if err != nil {
				t.Error(err)
				opened <- nil
				return
			}
			t.Cleanup(func() { conn.Close() })
			if _, err := io.ReadFull(conn, make([]byte, len("hello"))); err != nil {
				t.Error(err)
			}
			opened <- conn
			_, err = conn.Read(make([]byte, 1))
			ended <- err
		}()
	}
	var conns []net.Conn
	for range open {
		conns = append(conns, <-opened)
	}
	if t.Failed() {
		return
	}
	if len(ended) > 0 {
		t.Fatalf("a peer's connection was over before the stop: %v", <-ended)
	}
	told()
	shares.Stop()
	stop(0)
	for _, conn := range conns {
		_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	}
	close(asked)
	questions := 0
	for answered := range asked {
		questions++
		if !answered {
			t.Error("a question had no answer")
		}
	}
	if questions != 4 {
		t.Errorf("the peer's node was asked %d times, want 4: before the first few and after each", questions)
	}
	for range open {
		err := <-ended
		if timeout, ok := err.(net.Error); err == nil || err == io.EOF || ok && timeout.Timeout() {
			t.Errorf("a peer that only reads was told %v, want a reset", err)
		}
	}
}
