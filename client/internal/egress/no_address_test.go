package egress

import (
	"context"
	"net"
	"net/netip"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/tsnode"
)

// nowhere is a connection with no far address to give.
type nowhere struct{ *net.TCPConn }

func (nowhere) RemoteAddr() net.Addr { return nil }

// firstFromNowhere is a listener whose first connection has no far address.
type firstFromNowhere struct {
	net.Listener
	had bool
}

func (l *firstFromNowhere) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	if err != nil || l.had {
		return conn, err
	}
	l.had = true
	return nowhere{conn.(*net.TCPConn)}, nil
}

// A connection with no far address is nobody's: its request is refused, and the
// relay serves the next.
func TestAConnectionWithNoFarAddressIsRefusedAndTheRelayServesTheNext(t *testing.T) {
	relay, _, ln := newTestRelay(t, `{"decision":"refuse","reason":"asked"}`)
	relay.Peers = peersFor(netip.MustParseAddr("fd06:6e7:0:1::1"),
		func(_ context.Context, remote netip.AddrPort, _ netip.Addr) (tsnode.Peer, error) {
			return tsnode.Peer{Addresses: []netip.Addr{remote.Addr()}}, nil
		})
	go relay.Serve(&firstFromNowhere{Listener: ln})

	for _, want := range []string{"unattributable peer", "refused: asked"} {
		reader, conn, status := connect(t, ln, "example.test:443")
		reason, _ := reader.ReadString('\n')
		conn.Close()
		if !strings.Contains(status, " 403 ") || !strings.Contains(reason, want) {
			t.Errorf("a request was answered %q %q, want a 403 for %q", status, reason, want)
		}
	}
}
