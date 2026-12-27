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

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/tsnode"
)

// Username is the name a client gives with the password. RFC 1929 wants one,
// and there is one node behind the proxy, so it is fixed.
const Username = "6net"

// maxPassword is the longest password RFC 1929 can carry.
const maxPassword = 255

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
	if password == "" || len(password) > maxPassword || strings.ContainsAny(password, "\r\n") {
		return "", usage("the SOCKS5 password file must hold one line of 1 to %d bytes", maxPassword)
	}
	return password, nil
}

// Dial opens one connection from this node to an overlay address.
// tsnode.Node.DialInOrg, outside the tests: it picks this node's address in
// the destination's organization and dials from that.
type Dial func(ctx context.Context, dst netip.AddrPort) (net.Conn, error)

// Proxy is a proxy that is listening.
type Proxy struct {
	ln   net.Listener
	done chan struct{}
}

// Start binds where spec says and serves until Close. It says where it
// listens, and on a loopback port with no password that every user and
// process on the machine can use it.
func Start(spec Spec, dial Dial, logf func(format string, args ...any)) (*Proxy, error) {
	if logf == nil {
		logf = func(string, ...any) {}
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

	server := tsnode.Socks5{
		Dial:     only(dial),
		Password: spec.Password,
		// A client decides what is refused and how often, so what it can make
		// this node write is limited: five lines, then one every ten seconds.
		Logf: tsnode.RateLimit(func(format string, args ...any) { logf("socks5: "+format, args...) }, 10*time.Second, 5, 10),
	}
	if spec.Password != "" {
		server.Username = Username
	}
	p := &Proxy{ln: ln, done: make(chan struct{})}
	go func() {
		defer close(p.done)
		_ = server.Serve(ln)
	}()
	return p, nil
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
// as an address, inside 6net's range. Everything else is refused here, before
// the node is asked for anything.
func only(dial Dial) func(ctx context.Context, network, addr string) (net.Conn, error) {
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
		return dial(ctx, dst)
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
		return net.Listen("tcp", spec.Address)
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
// A socket left at the path by a process that is gone is replaced. One that
// still answers is somebody's, and is left alone.
func listenUnix(path string) (net.Listener, error) {
	if info, err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return nil, fmt.Errorf("%s exists and is not a socket", path)
		}
		if conn, err := net.DialTimeout("unix", path, time.Second); err == nil {
			_ = conn.Close()
			return nil, fmt.Errorf("%s is in use", path)
		}
		if err := os.Remove(path); err != nil {
			return nil, err
		}
	}

	// Not os.MkdirTemp: a socket path is short (104 bytes on macOS), and its
	// names are long.
	var suffix [4]byte
	if _, err := rand.Read(suffix[:]); err != nil {
		return nil, err
	}
	private := filepath.Join(filepath.Dir(path), ".6net-"+hex.EncodeToString(suffix[:]))
	if err := os.Mkdir(private, 0o700); err != nil {
		return nil, err
	}
	defer os.Remove(private)
	bound := filepath.Join(private, "s")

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
