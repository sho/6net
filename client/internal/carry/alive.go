package carry

import (
	"math/rand/v2"
	"net"
	"time"
)

// Asking is how one end of a connection over the overlay asks the other
// whether it is there while nothing passes: first after Idle and up to Spread
// more, then every Interval, and one that has not answered Count times is gone.
type Asking struct {
	Idle, Spread, Interval time.Duration
	Count                  int
}

// Alive is how it is asked: by an exit relay on what it accepts, and on what
// this node dials for a program by the loopback proxy of an exit and by the
// SOCKS5 proxy. Each finds the other gone in 280 to 300 seconds from when it
// was last heard, and its connection is then one that broke. At a relay the
// tunnel gives its place back. At a proxy the program is reset: the far end's
// own word that it has given a connection up may not arrive, and a program that
// only waits to be told something would not find out.
//
// It is minutes, so that a quiet connection outlives a change of network or a
// short sleep: the questions that have to be missed are 220 seconds from first
// to last. A machine that has started again is found sooner. It knows nothing of
// the connection, and answers the first question with a reset.
//
// The spread is each connection's own. Connections that fell quiet together
// would otherwise be asked together, each time, and a DERP server that is handed
// more packets for one client than it holds drops some of them.
//
// It asks only where nothing is waiting to be acknowledged. What was sent to an
// end that is gone is sent again by the system, or its closed window is asked
// after, and the system gives up by its own count: in a quarter to half an
// hour. There is a limit that would be sooner, TCP_USER_TIMEOUT, and it is not
// set, because it ends an end that is there and reads nothing for as long.
//
// A connection to a program on this machine or to a host on the internet has
// what Go gives every connection it makes: a question every 15 seconds, and
// nine of them.
var Alive = Asking{Idle: 40 * time.Second, Spread: 20 * time.Second, Interval: 20 * time.Second, Count: 12}

// Ask has the system ask the far end of conn. The zero Asking asks as Alive
// says.
func (a Asking) Ask(conn net.Conn) {
	if a == (Asking{}) {
		a = Alive
	}
	if conn, ok := conn.(interface {
		SetKeepAliveConfig(net.KeepAliveConfig) error
	}); ok {
		_ = conn.SetKeepAliveConfig(net.KeepAliveConfig{
			Enable: true, Idle: a.Idle + rand.N(a.Spread+1), Interval: a.Interval, Count: a.Count,
		})
	}
}
