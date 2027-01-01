// Package socks is `serve --userspace --socks5`: the way a program on this
// machine reaches the overlay through a node that has no interface.
//
// A node in userspace holds its addresses inside its own process, so nothing
// else on the machine can dial from them. The proxy lends them out: a program
// that speaks SOCKS5 to it gets a TCP connection that leaves from this node,
// under this node's rules, to an address in 6net's range and nowhere else. It
// is not an exit. A destination outside the range is refused, a name is not
// looked up, and nothing but TCP is carried.
//
// Whoever can connect to the proxy is this node, to every peer it may reach.
// So it listens only where this machine can reach it: a loopback address, or
// a unix socket only its owner can open. A loopback port is open to every
// user and process on the machine; a password file narrows that to the ones
// that can read the file.
//
// The proxy speaks as much of SOCKS5 as that takes (handshake.go), and then
// carries between the program and its peer as a share does (internal/carry):
// each is told how the other ended.
package socks

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/carry"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/listening"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/undelivered"
)

// Username is the name a client gives with the password. RFC 1929 wants one,
// and there is one node behind the proxy, so it is fixed.
const Username = "6net"

// maxPassword is the longest password RFC 1929 can carry.
const maxPassword = 255

// MinPassword is the shortest password taken. Nothing counts the wrong ones a
// client tries, slows it down or logs them. What stands between a program on
// this machine and the proxy is how long the password is, so it is one made by
// a generator (`openssl rand -hex 32`), not one a person chose.
const MinPassword = 16

// Spec is where the proxy listens and what a client must present. The zero
// Spec is no proxy.
type Spec struct {
	// Network is "tcp" or "unix".
	Network string
	// Address is a loopback address and port, or an absolute socket path.
	Address string
	// Password is what a client must present with Username. Empty asks for
	// nothing. It is never logged.
	Password string
}

// String is the address as `--socks5` takes it. Never the password.
func (s Spec) String() string {
	if s.Network == "unix" {
		return "unix:" + s.Address
	}
	return s.Address
}

// Parse reads `--socks5` and `--socks5-password-file`. Every refusal is a
// usage error, made before the node joins anything.
//
// The address is a loopback IP and a port, or `unix:` and an absolute path. A
// name is refused, `localhost` too: what it means is a hosts file's to say.
func Parse(address, passwordFile string) (Spec, error) {
	if address == "" {
		if passwordFile != "" {
			return Spec{}, usage("--socks5-password-file needs --socks5")
		}
		return Spec{}, nil
	}

	var spec Spec
	if path, ok := strings.CutPrefix(address, "unix:"); ok {
		if !filepath.IsAbs(path) || filepath.Clean(path) != path || strings.ContainsAny(path, "\x00\r\n") {
			return Spec{}, usage("--socks5 unix: wants an absolute socket path, not %q", path)
		}
		if err := fits(path); err != nil {
			return Spec{}, usage("--socks5 %v", err)
		}
		spec = Spec{Network: "unix", Address: path}
	} else {
		listen, err := netip.ParseAddrPort(address)
		if err != nil || !listen.Addr().IsLoopback() || listen.Addr().Zone() != "" {
			return Spec{}, usage(
				"--socks5 listens only on this machine: 127.0.0.1:PORT, [::1]:PORT or unix:/absolute/socket, not %q",
				address)
		}
		spec = Spec{Network: "tcp", Address: listen.String()}
	}

	if passwordFile != "" {
		password, err := readPassword(passwordFile)
		if err != nil {
			return Spec{}, err
		}
		spec.Password = password
	}
	return spec, nil
}

// readPassword takes the password from a file only its owner can read. One
// line ending is dropped, so a file written by `echo` works. Neither the path
// nor the content is put in an error: either might be the secret.
func readPassword(path string) (string, error) {
	file, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return "", usage("cannot open the SOCKS5 password file")
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 {
		return "", usage("the SOCKS5 password file must be a private regular file (chmod 600)")
	}
	content, err := io.ReadAll(io.LimitReader(file, maxPassword+3))
	if err != nil {
		return "", usage("cannot read the SOCKS5 password file")
	}
	password := strings.TrimSuffix(strings.TrimSuffix(string(content), "\n"), "\r")
	if len(password) < MinPassword || len(password) > maxPassword || strings.ContainsAny(password, "\r\n") {
		return "", usage("the SOCKS5 password file must hold one line of %d to %d bytes; make one with `openssl rand -hex 32`",
			MinPassword, maxPassword)
	}
	return password, nil
}

// Dial opens one connection from this node to an overlay address.
// tsnode.Node.DialPeer, outside the tests: it picks this node's address in
// the destination's organization and dials from that, and refuses this node's
// own addresses, which a connection would reach without leaving the process
// or meeting the head's rules.
type Dial func(ctx context.Context, dst netip.AddrPort) (net.Conn, error)

// MaxConnections is how many clients the proxy has at once, counting the ones
// that have not yet said anything. One more takes the place of a connection
// whose program has finished sending, or is closed as it is accepted (admit).
const MaxConnections = 256

// HandshakeTimeout is how long a client has, from connecting, to finish its
// first request: the greeting, the password where one is asked for, and where
// it wants to go. A connection that is carrying something has no deadline.
const HandshakeTimeout = 10 * time.Second

// dialTimeout is how long the node has to reach where a client wants to go.
const dialTimeout = 5 * time.Second

// limits is what a proxy has: how many clients, how long each has for its first
// request, and how long a program may go on sending once its peer has finished.
type limits struct {
	most              int
	handshake, linger time.Duration
	// alive is how peers are asked whether they are there, and zero is
	// carry.Alive.
	alive carry.Asking
}

// Proxy is a proxy that is listening.
type Proxy struct {
	ln   net.Listener
	dial func(ctx context.Context, network, addr string) (net.Conn, error)
	// wants is what a client has to sign in with, or nil.
	wants *login
	limits
	logf func(format string, args ...any)

	// open is the clients there are, the oldest first. mu guards it, and what
	// is said of each in it.
	mu   sync.Mutex
	open []*connection

	// life ends when the proxy is closed, and done is closed when it accepts
	// no more. each counts the clients.
	life context.Context
	end  context.CancelFunc
	done chan struct{}
	// accepting ends as Close begins, so that it does not wait for a pause of
	// the loop that accepts.
	accepting context.Context
	accepted  context.CancelFunc
	each      sync.WaitGroup
}

// connection is one client of the proxy. life ends when it is given up.
type connection struct {
	net.Conn
	life context.Context
	end  context.CancelFunc
	// over is closed once it is served no more: whatever its peer is told is on
	// the node by then.
	over chan struct{}
	// peer is where it has been connected to, and empty until it has.
	peer string
	// finished is when the program ended its stream, and zero until it has.
	finished time.Time
}

// Start binds where spec says and serves until Close. It says where it
// listens, and on a loopback port with no password that every user and
// process on the machine can use it. It says so to logf and nowhere else:
// with a nil logf nothing says it.
func Start(spec Spec, dial Dial, logf func(format string, args ...any)) (*Proxy, error) {
	return serve(spec, dial, logf, limits{most: MaxConnections, handshake: HandshakeTimeout, linger: carry.Linger})
}

// serve is Start with its limits named, which a test makes small.
func serve(spec Spec, dial Dial, logf func(format string, args ...any), has limits) (*Proxy, error) {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	kept, err := tsnode.ReservedSubnets()
	if err != nil {
		return nil, fmt.Errorf("socks5: %w", err)
	}
	if len(spec.Password) > maxPassword {
		return nil, fmt.Errorf("socks5: the password is longer than the %d bytes a client can send", maxPassword)
	}
	ln, err := listen(spec)
	if err != nil {
		return nil, fmt.Errorf("socks5: %w", err)
	}

	at := spec.String()
	if spec.Network == "tcp" {
		at = ln.Addr().String()
	}
	switch {
	case spec.Password != "":
		logf("socks5: listening on %s; a client signs in as %q with the password", at, Username)
	case spec.Network == "tcp":
		logf("socks5: listening on %s with no password: any user or process on this machine can act as this device through it. "+
			"A unix socket (--socks5 unix:/path) or --socks5-password-file narrows that", at)
	default:
		logf("socks5: listening on %s", at)
	}

	// A client decides what is refused and how often, so what it can make
	// this node write is limited: five lines of a kind, then one every ten
	// seconds. It also decides part of what a line says (a name it asked for
	// is quoted back), so a line is made first and written as one line.
	limited := tsnode.RateLimit(func(format string, args ...any) {
		logf("socks5: %s", oneLine(fmt.Sprintf(format, args...)))
	}, 10*time.Second, 5, 10)

	p := &Proxy{
		ln:     ln,
		dial:   only(dial, kept),
		limits: has,
		logf:   limited,
		done:   make(chan struct{}),
	}
	if spec.Password != "" {
		p.wants = &login{name: fieldOf(Username), password: fieldOf(spec.Password)}
	}
	p.life, p.end = context.WithCancel(context.Background())
	p.accepting, p.accepted = context.WithCancel(p.life)
	go p.accept()
	return p, nil
}

// accept has each client served until the listener is closed.
func (p *Proxy) accept() {
	defer close(p.done)
	defer p.ln.Close()
	arrivals := listening.Loop{Listener: p.ln, Done: p.accepting.Done(), Log: p.logf}
	for {
		conn, err := arrivals.Accept()
		if err != nil {
			return
		}
		c := p.admit(conn)
		if c == nil {
			_ = conn.Close()
			p.logf("closed a new connection: %d are open already, which is the most at once", p.most)
			continue
		}
		p.each.Go(func() {
			defer close(c.over)
			defer p.over(c)
			p.serve(c)
		})
	}
}

// admit has conn be a client, or answers nil where there is no room for it.
//
// Where all there may be are there, the one whose program finished sending the
// longest ago gives way. Its program may have hung up, which cannot be told at
// once, and a peer that never answers would keep the place for all of
// carry.Silence. So a program that waits for a slow answer has its place for as
// long as there is room.
func (p *Proxy) admit(conn net.Conn) *connection {
	p.mu.Lock()
	var out *connection
	if len(p.open) >= p.most {
		for _, c := range p.open {
			if !c.finished.IsZero() && (out == nil || c.finished.Before(out.finished)) {
				out = c
			}
		}
		if out == nil {
			p.mu.Unlock()
			return nil
		}
		p.overLocked(out)
	}
	c := &connection{Conn: conn, over: make(chan struct{})}
	c.life, c.end = context.WithCancel(p.life)
	p.open = append(p.open, c)
	p.mu.Unlock()
	if out != nil {
		p.logf("gave up a connection to %s, whose program finished sending %s ago, for a new one: %d are open already, which is the most at once",
			out.peer, time.Since(out.finished).Round(time.Second), p.most)
		out.end()
	}
	return c
}

// over says that c is a client no more. It can be said again.
func (p *Proxy) over(c *connection) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.overLocked(c)
}

func (p *Proxy) overLocked(c *connection) {
	if at := slices.Index(p.open, c); at >= 0 {
		p.open = slices.Delete(p.open, at, at+1)
	}
}

// connected says where c has been connected to. It answers false where c has
// been given up: Close asks which clients have a peer under the same lock.
func (p *Proxy) connected(c *connection, peer string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	c.peer = peer
	return c.life.Err() == nil
}

// finished says that c's program has ended its stream, and gives c up once the
// program is found to be gone: at once on a unix socket, and on a loopback port
// once this machine's system has forgotten its end of the connection, which is a
// minute after it was closed (undelivered.Gone).
func (p *Proxy) finished(c *connection) {
	p.mu.Lock()
	c.finished = time.Now()
	p.mu.Unlock()
	undelivered.Ask(c.Conn)
	p.each.Go(func() {
		if undelivered.UntilGone(c.Conn, c.life.Done()) {
			c.end()
		}
	})
}

// serve has a client say where it wants to go, and carries what it and its
// peer say to each other until both are done, or it is given up (carry.Both).
// The peer is given Silence and the program Linger, as the loopback proxy of an
// exit gives them.
//
// A client the proxy refuses has been told so, and is closed the ordinary way.
// One it has when it is closed itself is reset.
func (p *Proxy) serve(c *connection) {
	client := c.Conn
	defer client.Close()
	defer c.end()
	unwatched := context.AfterFunc(c.life, func() { carry.Reset(client) })
	defer unwatched()

	_ = client.SetDeadline(time.Now().Add(p.handshake))
	target, err := handshake(client, p.wants)
	if err != nil {
		if c.life.Err() == nil && !errors.Is(err, errWrongLogin) {
			p.logf("client connection failed: %v", err)
		}
		return
	}
	// The request is in. From here the connection is the client's to keep for
	// as long as it carries something.
	_ = client.SetDeadline(time.Time{})

	ctx, cancel := context.WithTimeout(c.life, dialTimeout)
	peer, err := p.dial(ctx, "tcp", target)
	cancel()
	if c.life.Err() != nil {
		// Whether the dial was given up or not. A peer that was reached has
		// been told nothing.
		if err == nil {
			carry.Reset(peer)
		}
		carry.Reset(client)
		return
	}
	if err != nil {
		reply(client, generalFailure, netip.AddrPort{})
		p.logf("client connection failed: %v", err)
		return
	}
	p.alive.Ask(peer)
	from, _ := tsnode.AddrPort(peer.LocalAddr())
	// Before the client is told, so that Close has it among those with a peer
	// from when it can say something.
	there := p.connected(c, target)
	if there {
		reply(client, succeeded, from)
	}
	if !there || !unwatched() {
		// Closed since.
		carry.Reset(peer)
		carry.Reset(client)
		return
	}
	carry.Noting(c.life, peer, client, nil, p.linger, func() { p.finished(c) })
}

// oneLine is s with every control character written as a space, so that what
// a client sent cannot start a line of its own in this node's log.
func oneLine(s string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || r == '\u2028' || r == '\u2029' {
			return ' '
		}
		return r
	}, s)
}

// Port is the TCP port the proxy listens on, and 0 on a unix socket.
func (p *Proxy) Port() uint16 {
	if tcp, ok := p.ln.Addr().(*net.TCPAddr); ok {
		return uint16(tcp.Port)
	}
	return 0
}

// batch is how many connections Close ends together, and pause how long it lets
// what their peers are told leave before the next. A reset is one packet and is
// sent once, and a queue on a relayed path that is full drops what is in it
// (egress.Preflight.Drain has the sizes).
const (
	batch = 16
	pause = 50 * time.Millisecond
)

// closing is how long Close waits for what it has ended to be over, for all of it
// together: what does not end when it is told to is left.
const closing = 2 * time.Second

// CloseLimit is the longest that Close takes: closing, and a pause for each batch
// of MaxConnections.
const CloseLimit = closing + (MaxConnections+batch-1)/batch*pause

// Close stops accepting, removes a unix socket, and ends every connection there
// is: both sides are reset, except one whose stream had ended, which is closed
// the ordinary way. A client that has no peer is ended at once, and the others a
// batch at a time, the oldest first. Each batch is over before its pause begins,
// until closing is spent. After that a batch's pause begins when it was told to
// end.
//
// It returns when the last batch has had its pause too, so the node is to be
// closed after it: a node that is closed drops what it has not sent. On a
// relayed path a peer may still not hear. It takes at most pause for each batch
// of MaxConnections, and closing: under three seconds.
func (p *Proxy) Close() {
	_ = p.ln.Close()
	p.accepted()
	<-p.done

	var carried []*connection
	p.mu.Lock()
	for _, c := range p.open {
		if c.peer == "" {
			c.end()
		} else {
			carried = append(carried, c)
		}
	}
	p.mu.Unlock()
	left := closing
	for some := range slices.Chunk(carried, batch) {
		for _, c := range some {
			c.end()
		}
		// The pause is for resets that have been made, and each connection makes
		// its own.
		for _, c := range some {
			left = wait(c.over, left)
		}
		time.Sleep(pause)
	}

	p.end()
	over := make(chan struct{})
	go func() {
		p.each.Wait()
		close(over)
	}()
	wait(over, left)
}

// wait waits until over is closed, for within at the most, and answers what is
// left of that.
func wait(over <-chan struct{}, within time.Duration) time.Duration {
	began := time.Now()
	select {
	case <-over:
	case <-time.After(within):
	}
	return max(0, within-time.Since(began))
}

// only is the whole of what the proxy will dial: TCP, to an address written
// as an address, inside 6net's range and outside the parts of it the engine
// keeps for itself, on a port. Everything else is refused here, before the
// node is asked for anything. The node then refuses its own addresses (Dial).
//
// kept is tsnode.ReservedSubnets: the engine's own service address and the
// ranges it maps other networks into. No organization is given an address
// there, so no device is, and what answers there is the engine: its resolver,
// or whatever on another network a mapped address stands for.
func only(dial Dial, kept []tsnode.ReservedSubnet) func(ctx context.Context, network, addr string) (net.Conn, error) {
	return func(ctx context.Context, network, addr string) (net.Conn, error) {
		if network != "tcp" {
			return nil, fmt.Errorf("refused %s to %q: only TCP is carried", network, addr)
		}
		dst, err := netip.ParseAddrPort(addr)
		if err != nil {
			return nil, fmt.Errorf("refused %q: not an address and port, and names are not looked up", addr)
		}
		if _, err := tsnode.OrgPrefix(dst.Addr()); err != nil {
			return nil, fmt.Errorf("refused %s: outside %s", dst, tsnode.OverlayRange())
		}
		for _, subnet := range kept {
			if subnet.Prefix.Contains(dst.Addr()) {
				return nil, fmt.Errorf("refused %s: %s is the engine's own, and no device has an address in it", dst, subnet.Prefix)
			}
		}
		if dst.Port() == 0 {
			return nil, fmt.Errorf("refused %s: port 0 is no port", dst)
		}
		conn, err := dial(ctx, dst)
		if errors.Is(err, tsnode.ErrOwnAddress) {
			return nil, fmt.Errorf("refused %s: it is this device's own address, and the proxy reaches other devices", dst)
		}
		return conn, err
	}
}

func listen(spec Spec) (net.Listener, error) {
	switch spec.Network {
	case "tcp":
		// Parse has said so already. Again here, because a Spec can be made
		// without it, and this is the line that would open the node to a
		// network.
		if at, err := netip.ParseAddrPort(spec.Address); err != nil || !at.Addr().IsLoopback() {
			return nil, fmt.Errorf("%q is not a loopback address and port", spec.Address)
		}
		return undelivered.Listen("tcp", spec.Address)
	case "unix":
		return listenUnix(spec.Address)
	}
	return nil, errors.New("nowhere to listen")
}

// listenUnix binds a socket only its owner can open.
//
// A socket is created with whatever the process's umask leaves, and a
// connection made before a chmod waits in the queue and is served after it.
// So the socket is bound inside a new directory nobody else can enter, closed
// to group and others there, and only then moved to its path.
//
// A socket left at the path by a process that is gone is replaced, and gone
// means one thing: the system says nothing is listening on it (ECONNREFUSED).
// One that answers is somebody's. So is one that cannot be asked, for
// instance a socket its owner has closed to everybody: it is left alone, and
// the proxy does not start.
//
// Between looking at the path and moving the new socket onto it, somebody who
// can write the directory can put something else there, which the move then
// replaces. Only they can, and they could remove the socket afterwards as
// well: a directory others can write is not a place for it.
func listenUnix(path string) (net.Listener, error) {
	if err := fits(path); err != nil {
		return nil, err
	}
	if info, err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return nil, fmt.Errorf("%s exists and is not a socket", path)
		}
		conn, err := net.DialTimeout("unix", path, time.Second)
		switch {
		case err == nil:
			_ = conn.Close()
			return nil, fmt.Errorf("%s is in use", path)
		case !errors.Is(err, unix.ECONNREFUSED):
			return nil, fmt.Errorf("%s is a socket that could not be asked whether it is in use, so it is left as it is: %w", path, err)
		}
		if err := os.Remove(path); err != nil {
			return nil, err
		}
	}

	private, err := privateDir(filepath.Dir(path))
	if err != nil {
		return nil, err
	}
	defer os.Remove(private)
	bound := filepath.Join(private, boundName)

	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: bound, Net: "unix"})
	if err != nil {
		return nil, err
	}
	// It is about to be moved, so the name it was bound under is not the one
	// to remove when it closes.
	ln.SetUnlinkOnClose(false)
	err = os.Chmod(bound, 0o600)
	if err == nil {
		err = os.Rename(bound, path)
	}
	if err != nil {
		_ = ln.Close()
		_ = os.Remove(bound)
		return nil, err
	}
	return &socket{UnixListener: ln, path: path}, nil
}

// boundName is the socket's name inside its private directory.
const boundName = "s"

// privateName is as long as a private directory's name is: ".6net-" and
// eight hexadecimal digits.
const privateName = len(".6net-") + 8

// privateDir makes a directory in dir that only this user can enter, and
// names it. Not os.MkdirTemp: a socket's path is short, and its names are
// long.
func privateDir(dir string) (string, error) {
	var suffix [4]byte
	if _, err := rand.Read(suffix[:]); err != nil {
		return "", err
	}
	private := filepath.Join(dir, ".6net-"+hex.EncodeToString(suffix[:]))
	if err := os.Mkdir(private, 0o700); err != nil {
		return "", err
	}
	return private, nil
}

// MaxSocketPath is the longest path a unix socket can have on this system:
// the size of the address the kernel takes, less the byte that ends it.
var MaxSocketPath = len(unix.RawSockaddrUnix{}.Path) - 1

// fits is whether a socket can be bound at path. The system's own refusal is
// "bind: invalid argument", and it names the private path the socket is
// bound under first, so this refuses before, naming the path that was given.
// That first path is in the same directory and can be the longer of the two.
func fits(path string) error {
	dir := filepath.Dir(path)
	under := len(filepath.Join(dir, strings.Repeat("x", privateName), boundName))
	if len(path) <= MaxSocketPath && under <= MaxSocketPath {
		return nil
	}
	return fmt.Errorf(
		"unix:%s is too long for a socket: a socket's path can be %d bytes here and this one is %d, "+
			"and its directory can be %d bytes and is %d",
		path, MaxSocketPath, len(path), MaxSocketPath-(under-len(dir)), len(dir))
}

// socket is a unix listener that removes its path when it closes, once.
type socket struct {
	*net.UnixListener
	path   string
	closed sync.Once
}

func (s *socket) Close() error {
	err := s.UnixListener.Close()
	s.closed.Do(func() { _ = os.Remove(s.path) })
	return err
}

func usage(format string, args ...any) error {
	return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(format, args...))
}
