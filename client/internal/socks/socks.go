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
	"strings"
	"sync"
	"time"
	"unicode"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/undelivered"
)

// Username is the name a client gives with the password. RFC 1929 wants one,
// and there is one node behind the proxy, so it is fixed.
const Username = "6net"

// maxPassword is the longest password RFC 1929 can carry.
const maxPassword = 255

// MinPassword is the shortest password taken. Nothing counts the wrong ones a
// client tries or slows it down, and nothing can log them: the server answers
// a wrong password and a right one from the same place, and says nothing of
// either. What stands between a program on this machine and the proxy is how
// long the password is, so it is one made by a generator
// (`openssl rand -hex 32`), not one a person chose.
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

// Proxy is a proxy that is listening.
type Proxy struct {
	ln   net.Listener
	done chan struct{}
}

// Start binds where spec says and serves until Close. It says where it
// listens, and on a loopback port with no password that every user and
// process on the machine can use it. It says so to logf and nowhere else:
// with a nil logf nothing says it.
func Start(spec Spec, dial Dial, logf func(format string, args ...any)) (*Proxy, error) {
	return serve(spec, dial, logf, MaxConnections, HandshakeTimeout)
}

// serve is Start with its two limits named, which a test makes small.
func serve(spec Spec, dial Dial, logf func(format string, args ...any), limit int, handshake time.Duration) (*Proxy, error) {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	kept, err := tsnode.ReservedSubnets()
	if err != nil {
		return nil, fmt.Errorf("socks5: %w", err)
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

	server := tsnode.Socks5{
		Dial:     only(dial, kept),
		Password: spec.Password,
		Logf:     limited,
	}
	if spec.Password != "" {
		server.Username = Username
	}
	guarded := &guard{
		Listener:  ln,
		password:  spec.Password != "",
		limit:     limit,
		handshake: handshake,
		logf:      limited,
	}
	p := &Proxy{ln: guarded, done: make(chan struct{})}
	go func() {
		defer close(p.done)
		_ = server.Serve(guarded)
	}()
	return p, nil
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

// Close stops accepting, and removes a unix socket. Connections already open
// end when the node they run through does.
func (p *Proxy) Close() {
	_ = p.ln.Close()
	<-p.done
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
