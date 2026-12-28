package socks

import (
	"errors"
	"net"
	"sync"
	"time"
)

// MaxConnections is how many clients the proxy has at once, counting the ones
// that have not yet said anything. One more is closed as it is accepted.
const MaxConnections = 256

// HandshakeTimeout is how long a client has, from connecting, to finish its
// first request: the greeting, the password where one is asked for, and where
// it wants to go. A connection that is carrying something has no deadline.
const HandshakeTimeout = 10 * time.Second

// The SOCKS5 commands (RFC 1928, section 4) the guard knows by number.
const (
	udpAssociate = 3
	// noCommand is no command of the protocol's. A request rewritten to it is
	// answered "command not supported" by any server.
	noCommand = 0xff
)

// guard is the proxy's listener as the SOCKS5 server is given it. The server
// is the engine's, and has no limits of its own: it waits for ever on a client
// that says nothing, holds as many of them as connect, and answers UDP
// ASSOCIATE by opening a UDP port that takes datagrams from anybody on the
// machine. None of that can be set on it. All of it can be done to the
// connections it is handed, which is what this does:
//
//   - at most limit connections at once;
//   - a deadline on reading the first request, cleared when it has been read;
//   - a UDP ASSOCIATE request reaches the server as a command it does not
//     know, so it answers "command not supported" and opens nothing.
type guard struct {
	net.Listener
	// password is whether the server asks for one, which decides what a
	// client sends between its greeting and its request.
	password  bool
	limit     int
	handshake time.Duration
	logf      func(format string, args ...any)

	mu   sync.Mutex
	open int
}

func (g *guard) Accept() (net.Conn, error) {
	for {
		conn, err := g.Listener.Accept()
		if err != nil {
			return nil, err
		}
		if !g.take() {
			_ = conn.Close()
			g.logf("closed a new connection: %d are open already, which is the most at once", g.limit)
			continue
		}
		_ = conn.SetReadDeadline(time.Now().Add(g.handshake))
		return &guarded{Conn: conn, guard: g, request: request{password: g.password}}, nil
	}
}

func (g *guard) take() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.open >= g.limit {
		return false
	}
	g.open++
	return true
}

func (g *guard) release() {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.open--
}

// guarded is one client's connection. The server reads the client's first
// request through it a few bytes at a time, and every byte passes request.
type guarded struct {
	net.Conn
	guard   *guard
	request request
	closed  sync.Once
}

func (c *guarded) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	if c.request.read {
		return n, err
	}
	for i := 0; i < n && !c.request.read; i++ {
		c.request.next(&p[i])
	}
	if c.request.read {
		// The request is in. From here the connection is the client's to
		// keep for as long as it carries something.
		_ = c.Conn.SetReadDeadline(time.Time{})
		if c.request.udp {
			c.guard.logf("refused UDP ASSOCIATE: only TCP is carried")
		}
	}
	return n, err
}

func (c *guarded) Close() error {
	c.closed.Do(c.guard.release)
	return c.Conn.Close()
}

// CloseWrite lets the server end one direction and keep the other, where the
// connection underneath can.
func (c *guarded) CloseWrite() error {
	if half, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return half.CloseWrite()
	}
	return errors.ErrUnsupported
}

// request follows a client's first request byte by byte, as RFC 1928 and RFC
// 1929 lay it out, to know two things: when it has all been read, and what
// command it carries.
//
//	greeting:  version, count, count methods
//	password:  version, length, name, length, password   (RFC 1929; only when asked for)
//	request:   version, command, reserved, address type, address, port (2)
//
// An address is 4 bytes (type 1), 16 (type 4), or a length and that many
// (type 3). Anything else is not a request: the server refuses it and closes,
// and the deadline that was never cleared ends a client that goes on anyway.
type request struct {
	password bool

	at   stage
	left int

	// read is that the whole request has passed. udp is that it asked for
	// UDP ASSOCIATE, and was changed on its way.
	read, udp bool
}

type stage int

const (
	greetingVersion stage = iota
	greetingCount
	greetingMethods
	passwordVersion
	nameLength
	name
	passwordLength
	password
	requestVersion
	command
	reserved
	addressType
	hostLength
	rest
	notARequest
)

// next takes the next byte the server is about to see. It may change it.
func (r *request) next(b *byte) {
	switch r.at {
	case greetingVersion:
		r.at = greetingCount
	case greetingCount:
		r.run(greetingMethods, int(*b), r.afterGreeting())
	case greetingMethods:
		r.count(r.afterGreeting())
	case passwordVersion:
		r.at = nameLength
	case nameLength:
		r.run(name, int(*b), passwordLength)
	case name:
		r.count(passwordLength)
	case passwordLength:
		r.run(password, int(*b), requestVersion)
	case password:
		r.count(requestVersion)
	case requestVersion:
		r.at = command
	case command:
		if *b == udpAssociate {
			*b = noCommand
			r.udp = true
		}
		r.at = reserved
	case reserved:
		r.at = addressType
	case addressType:
		switch *b {
		case 1:
			r.run(rest, 4+2, notARequest)
		case 4:
			r.run(rest, 16+2, notARequest)
		case 3:
			r.at = hostLength
		default:
			r.at = notARequest
		}
	case hostLength:
		r.run(rest, int(*b)+2, notARequest)
	case rest:
		r.left--
		if r.left == 0 {
			r.read = true
		}
	case notARequest:
	}
}

func (r *request) afterGreeting() stage {
	if r.password {
		return passwordVersion
	}
	return requestVersion
}

// run starts a run of n bytes at stage in, or goes straight to then when
// there are none.
func (r *request) run(in stage, n int, then stage) {
	if n == 0 {
		r.at = then
		return
	}
	r.at, r.left = in, n
}

// count takes one byte of the current run, and moves to then after the last.
func (r *request) count(then stage) {
	r.left--
	if r.left == 0 {
		r.at = then
	}
}
