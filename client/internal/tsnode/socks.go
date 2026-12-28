package tsnode

import (
	"context"
	"net"

	"tailscale.com/net/socks5"
)

// Socks5 is the library's SOCKS5 server, named here because tsnode is the one
// place that names the library. It decides nothing: which destinations are
// dialled, and how, is Dial's, and internal/socks is where that is written.
//
// What the library's server does that a caller should know, as of the engine
// client/go.mod pins (genscale v1.101.0-pre.6net.8). The last two are changed
// in the engine carried to Tailscale v1.106: it compares in constant time, and
// lets one side finish sending while the other goes on.
//
//   - CONNECT hands "tcp" and the destination, as the client wrote it, to
//     Dial, with five seconds to answer. A name is handed over as a name; the
//     server looks nothing up.
//   - UDP ASSOCIATE is answered, on a TCP listener, with a UDP port beside it,
//     and every datagram's destination is handed to Dial as "udp". A Dial that
//     refuses "udp" sends none, but the port is open all the same, to anybody
//     on the machine. internal/socks lets no such request reach the server.
//   - It waits for ever on a client that says nothing, and has as many clients
//     as connect. internal/socks limits both on the listener it hands over.
//   - With a Password set a client must give Username and Password (RFC 1929).
//     The comparison is not constant-time.
//   - A connection ends when either side ends. A client that closes its
//     sending half first loses whatever had not yet come back.
type Socks5 struct {
	// Dial opens every outbound connection. It is never left nil: the
	// library's default is the machine's own dialer, which is an exit.
	Dial func(ctx context.Context, network, addr string) (net.Conn, error)

	Username, Password string

	Logf func(format string, args ...any)
}

// Serve answers SOCKS5 on ln until ln is closed, and closes it.
func (s Socks5) Serve(ln net.Listener) error {
	dial := s.Dial
	if dial == nil {
		dial = func(context.Context, string, string) (net.Conn, error) {
			return nil, net.ErrClosed
		}
	}
	logf := s.Logf
	if logf == nil {
		logf = func(string, ...any) {}
	}
	server := &socks5.Server{Logf: logf, Dialer: dial, Username: s.Username, Password: s.Password}
	return server.Serve(ln)
}
