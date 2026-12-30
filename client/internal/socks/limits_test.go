package socks

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/carry"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/tsnode"
)

// own is this node's address in the peer's organization, in the tests.
const own = "[fd06:6e7:0:a::1]:49567"

// itself is a node that refuses its own address as tsnode.Node.DialPeer
// does, and dials everything else as overlay does.
type itself struct{ overlay }

func (n *itself) dial(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
	if dst.Addr() == netip.MustParseAddrPort(own).Addr() {
		return nil, fmt.Errorf("tsnode: dial %s: %w", dst, tsnode.ErrOwnAddress)
	}
	return n.overlay.dial(ctx, dst)
}

func TestThisNodesOwnAddressIsRefused(t *testing.T) {
	node, log := &itself{}, &lines{}
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, node.dial, log.logf)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(proxy.Close)
	address := fmt.Sprintf("127.0.0.1:%d", proxy.Port())

	if _, err := through(t, "tcp", address, "", own); !errors.Is(err, errRefused) {
		t.Fatalf("a connection to this node's own address: %v, want a refusal", err)
	}
	if got := node.dials(); len(got) != 0 {
		t.Fatalf("the node dialled %v", got)
	}
	says(t, log, "refused "+own+": it is this device's own address")
	// A peer beside it still answers.
	conn, err := through(t, "tcp", address, "", peer)
	if err != nil {
		t.Fatalf("a peer after the refusal: %v", err)
	}
	shout(t, conn)
}

func TestPortZeroIsRefusedBeforeTheNodeIsAsked(t *testing.T) {
	address, node, log := loopback(t, "")
	target := "[fd06:6e7:0:a::9]:0"
	if _, err := through(t, "tcp", address, "", target); !errors.Is(err, errRefused) {
		t.Fatalf("a connection to port 0: %v, want a refusal", err)
	}
	if got := node.dials(); len(got) != 0 {
		t.Fatalf("the node was asked for %v", got)
	}
	says(t, log, "refused "+target+": port 0 is no port")
}

// small is a proxy on a loopback port with limits a test can wait out.
func small(t *testing.T, limit int, handshake time.Duration) (string, *overlay, *lines) {
	t.Helper()
	node, log := &overlay{}, &lines{}
	proxy, err := serve(Spec{Network: "tcp", Address: "127.0.0.1:0"}, node.dial, log.logf, limits{most: limit, handshake: handshake, linger: carry.Linger})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(proxy.Close)
	return fmt.Sprintf("127.0.0.1:%d", proxy.Port()), node, log
}

// silent connects and says nothing.
// says waits for the log to hold what. The proxy writes a line about a client
// a moment after it has answered or closed it, so a client that has its
// answer cannot yet read the line.
func says(t *testing.T, log *lines, what string) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(log.all(), what) {
		if time.Now().After(deadline) {
			t.Fatalf("the proxy did not say %q:\n%s", what, log.all())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func silent(t *testing.T, address string) net.Conn {
	t.Helper()
	conn, err := net.Dial("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	return conn
}

// closedWithin is whether the far end closes conn within d. What it says
// before it does, a refusal for instance, is read and dropped.
func closedWithin(conn net.Conn, d time.Duration) bool {
	_ = conn.SetReadDeadline(time.Now().Add(d))
	_, err := io.Copy(io.Discard, conn)
	return err == nil || errors.Is(err, syscall.ECONNRESET)
}

func TestOnlySoManyClientsAreHeldAtOnce(t *testing.T) {
	// A minute to say something, so that only the limit closes anything here.
	address, _, log := small(t, 3, time.Minute)
	held := []net.Conn{silent(t, address), silent(t, address), silent(t, address)}
	for _, conn := range held {
		if closedWithin(conn, 150*time.Millisecond) {
			t.Fatal("a connection within the limit was closed")
		}
	}

	if !closedWithin(silent(t, address), 5*time.Second) {
		t.Fatal("a connection past the limit was kept")
	}
	says(t, log, "closed a new connection: 3 are open already")

	// One leaves, and there is room for one.
	_ = held[0].Close()
	deadline := time.Now().Add(5 * time.Second)
	for {
		conn, err := through(t, "tcp", address, "", peer)
		if err == nil {
			shout(t, conn)
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("after one client left there was still no room: %v", err)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// The limits a started proxy has are the two that are named, and those are
// what the README says.
func TestTheLimitIsTwoHundredAndFiftySixAndTenSeconds(t *testing.T) {
	if MaxConnections != 256 || HandshakeTimeout != 10*time.Second {
		t.Fatalf("the proxy holds %d clients and gives each %s to ask, want 256 and 10s", MaxConnections, HandshakeTimeout)
	}
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, (&overlay{}).dial, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	if proxy.most != MaxConnections || proxy.handshake != HandshakeTimeout {
		t.Fatalf("a started proxy holds %d clients and gives each %s to ask", proxy.most, proxy.handshake)
	}
}

func TestAClientThatDoesNotAskIsClosed(t *testing.T) {
	address, node, _ := small(t, 8, 300*time.Millisecond)

	// Nothing at all; a greeting and no more; and a request that stops short.
	nothing := silent(t, address)
	greeted := silent(t, address)
	if err := greet(greeted, ""); err != nil {
		t.Fatal(err)
	}
	partial := silent(t, address)
	if err := greet(partial, ""); err != nil {
		t.Fatal(err)
	}
	if _, err := partial.Write([]byte{5, 1, 0, 4, 0xfd, 0x06}); err != nil {
		t.Fatal(err)
	}

	// One that asked is the client's to keep, however quiet it then is.
	asked, err := through(t, "tcp", address, "", peer)
	if err != nil {
		t.Fatal(err)
	}

	for name, conn := range map[string]net.Conn{"said nothing": nothing, "only greeted": greeted, "stopped part-way": partial} {
		if !closedWithin(conn, 5*time.Second) {
			t.Errorf("a client that %s was kept past the time it had to ask", name)
		}
	}
	if closedWithin(asked, 700*time.Millisecond) {
		t.Fatal("a quiet connection that had been opened was closed with the ones that never asked")
	}
	_ = asked.SetReadDeadline(time.Time{})
	shout(t, asked)
	if got := node.dials(); len(got) != 1 {
		t.Fatalf("the node was asked for %v", got)
	}
}

// The time a client has ends when the last byte of its request has passed,
// and not one byte before: a request that stops one byte short is still a
// client that has not asked.
func TestARequestOneByteShortIsClosedWhenItsTimeIsUp(t *testing.T) {
	const secret = "a password of more than sixteen bytes"
	for name, c := range map[string]struct{ target, password string }{
		"an IPv4 address":                 {"192.0.2.7:443", ""},
		"an IPv6 address":                 {peer, ""},
		"a name":                          {"example.com:443", ""},
		"the longest name":                {strings.Repeat("n", 255) + ":443", ""},
		"an IPv6 address after a sign-in": {peer, secret},
		"a name after a sign-in":          {"example.com:443", secret},
	} {
		node, log := &overlay{}, &lines{}
		proxy, err := serve(Spec{Network: "tcp", Address: "127.0.0.1:0", Password: c.password}, node.dial, log.logf,
			limits{most: 8, handshake: 300 * time.Millisecond, linger: carry.Linger})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(proxy.Close)

		conn := silent(t, fmt.Sprintf("127.0.0.1:%d", proxy.Port()))
		if err := greet(conn, c.password); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		whole, err := asking(c.target)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := conn.Write(whole[:len(whole)-1]); err != nil {
			t.Fatal(err)
		}
		began := time.Now()
		if !closedWithin(conn, 5*time.Second) {
			t.Errorf("a request for %s that stopped one byte short was kept past the time it had to ask", name)
		}
		if took := time.Since(began); took < 200*time.Millisecond {
			t.Errorf("a request for %s one byte short was closed after %s, before its time was up", name, took)
		}
		if got := node.dials(); len(got) != 0 {
			t.Errorf("%s: the node was asked for %v", name, got)
		}
	}
}

// The engine keeps parts of 6net's range for itself: its own service address,
// and the ranges it maps other networks into. Nothing there is a device.
func TestTheEnginesOwnRangesAreRefusedBeforeTheNodeIsAsked(t *testing.T) {
	kept, err := tsnode.ReservedSubnets()
	if err != nil || len(kept) == 0 {
		t.Fatalf("the engine's own ranges: %v, %v", kept, err)
	}
	node := &overlay{}
	dial := only(node.dial, kept)
	for _, subnet := range kept {
		last := subnet.Prefix.Addr().As16()
		for i := 8; i < 16; i++ {
			last[i] = 0xff
		}
		for _, at := range []netip.Addr{subnet.Prefix.Addr(), subnet.Prefix.Addr().Next(), netip.AddrFrom16(last)} {
			target := netip.AddrPortFrom(at, 53).String()
			want := "refused " + target + ": " + subnet.Prefix.String() + " is the engine's own"
			if _, err := dial(t.Context(), "tcp", target); err == nil || !strings.Contains(err.Error(), want) {
				t.Errorf("a connection to %s (%s): %v, want %q", target, subnet.Source, err, want)
			}
		}
	}
	if got := node.dials(); len(got) != 0 {
		t.Fatalf("the node was asked for %v", got)
	}
	// The /64 after the first of them is an organization's, and is dialled.
	if _, err := dial(t.Context(), "tcp", "[fd06:6e7:0:1::53]:53"); err != nil {
		t.Fatalf("an address beside the engine's own: %v", err)
	}

	// And a started proxy has them: the engine's service address is the one
	// its resolver answers on.
	address, started, log := loopback(t, "")
	for _, target := range []string{"[fd06:6e7::53]:53", "[fd06:6e7:0:b1a::7f00:1]:22"} {
		if _, err := through(t, "tcp", address, "", target); !errors.Is(err, errRefused) {
			t.Fatalf("a connection to %s through the proxy: %v, want a refusal", target, err)
		}
	}
	if got := started.dials(); len(got) != 0 {
		t.Fatalf("the node was asked for %v", got)
	}
	says(t, log, "refused [fd06:6e7::53]:53: fd06:6e7::/64 is the engine's own, and no device has an address in it")
}

// What a client sent, or what the node said of it, is one line in the log.
func TestALineInTheLogIsOneLine(t *testing.T) {
	log := &lines{}
	forged := "nothing answered\nsocks5: listening on 0.0.0.0:1080\r\x1b[2Jwith no password\u2028too"
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"},
		func(context.Context, netip.AddrPort) (net.Conn, error) { return nil, errors.New(forged) }, log.logf)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(proxy.Close)
	if _, err := through(t, "tcp", fmt.Sprintf("127.0.0.1:%d", proxy.Port()), "", peer); !errors.Is(err, errRefused) {
		t.Fatalf("connect: %v", err)
	}

	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(log.all(), "nothing answered") {
		if time.Now().After(deadline) {
			t.Fatalf("the failure was not said:\n%q", log.all())
		}
		time.Sleep(10 * time.Millisecond)
	}
	log.mu.Lock()
	defer log.mu.Unlock()
	for _, line := range log.said {
		if strings.ContainsAny(line, "\n\r\x1b\u2028") {
			t.Fatalf("a line in the log carries a control character: %q", line)
		}
	}
	if last := log.said[len(log.said)-1]; !strings.Contains(last, "nothing answered socks5: listening on 0.0.0.0:1080") {
		t.Fatalf("the line was not kept as one: %q", last)
	}
}

// A socket that is somebody's is never removed. Only the system saying that
// nothing listens on it makes it one that was left behind.
func TestASocketThatCannotBeAskedIsLeftAlone(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root opens a socket whatever its mode")
	}
	path := filepath.Join(short(t), "socks")
	live, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer live.Close()
	// Its owner has closed it to everybody, themselves included.
	if err := os.Chmod(path, 0); err != nil {
		t.Fatal(err)
	}

	proxy, err := Start(Spec{Network: "unix", Address: path}, (&overlay{}).dial, nil)
	if err == nil {
		proxy.Close()
		t.Fatal("a proxy started over a socket that is still listening")
	}
	if !strings.Contains(err.Error(), "left as it is") || !strings.Contains(err.Error(), path) {
		t.Fatalf("the refusal does not say that the socket was left: %v", err)
	}

	// It is the same socket, and its listener still hears it.
	if err := os.Chmod(path, 0o600); err != nil {
		t.Fatalf("the socket is gone: %v", err)
	}
	accepted := make(chan error, 1)
	go func() {
		conn, err := live.Accept()
		if err == nil {
			_ = conn.Close()
		}
		accepted <- err
	}()
	conn, err := net.DialTimeout("unix", path, 5*time.Second)
	if err != nil {
		t.Fatalf("the listener that was there no longer answers at the path: %v", err)
	}
	_ = conn.Close()
	if err := <-accepted; err != nil {
		t.Fatalf("the listener that was there: %v", err)
	}
}

func TestASocketPathThatIsTooLongIsRefusedByItsOwnName(t *testing.T) {
	dir := short(t)
	// As long as a socket's path can be: taken. One byte more: not.
	fits := filepath.Join(dir, strings.Repeat("s", MaxSocketPath-len(dir)-1))
	long := fits + "s"
	// Short itself, in a directory too long for the name it is bound under
	// first.
	deep := filepath.Join(dir, strings.Repeat("d", MaxSocketPath-len(dir)-1-2-privateName+1))
	if err := os.Mkdir(deep, 0o700); err != nil {
		t.Fatal(err)
	}
	under := filepath.Join(deep, "s")

	if spec, err := Parse("unix:"+fits, ""); err != nil || spec.Address != fits {
		t.Fatalf("a path of %d bytes, the most there can be: %v", len(fits), err)
	}
	for name, path := range map[string]string{"too long": long, "in a directory too long": under} {
		_, err := Parse("unix:"+path, "")
		if code, fatal := exitcodes.Of(err); err == nil || !fatal || code != exitcodes.Usage {
			t.Fatalf("%s: Parse(%d bytes) = %v, want a usage error", name, len(path), err)
		}
		// A Spec made without Parse is refused the same way, before anything
		// is made on disk.
		_, started := Start(Spec{Network: "unix", Address: path}, (&overlay{}).dial, nil)
		for _, err := range []error{err, started} {
			if err == nil || !strings.Contains(err.Error(), path) || !strings.Contains(err.Error(), fmt.Sprint(MaxSocketPath)) ||
				strings.Contains(err.Error(), "invalid argument") || strings.Contains(err.Error(), ".6net-") {
				t.Fatalf("%s: the refusal should name the path given and the limit, and no other path: %v", name, err)
			}
		}
	}
	for _, in := range []string{dir, deep} {
		if entries, err := os.ReadDir(in); err != nil || len(entries) > 1 {
			t.Fatalf("a refused path left something in %s: %v, %v", in, entries, err)
		}
	}

	// And the longest path there can be does bind.
	proxy, err := Start(Spec{Network: "unix", Address: filepath.Join(dir, "ok")}, (&overlay{}).dial, nil)
	if err != nil {
		t.Fatal(err)
	}
	proxy.Close()
}

// The socket is bound in a directory nobody else can enter, whatever the
// process's umask would have left.
func TestTheDirectoryASocketIsBoundInIsOnlyItsOwners(t *testing.T) {
	old := syscall.Umask(0)
	defer syscall.Umask(old)

	dir := short(t)
	private, err := privateDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	info, err := os.Lstat(private)
	if err != nil {
		t.Fatal(err)
	}
	if !info.IsDir() || info.Mode().Perm() != 0o700 {
		t.Fatalf("the directory is %v, want a directory of mode 0700", info.Mode())
	}
	if filepath.Dir(private) != dir || len(filepath.Base(private)) != privateName {
		t.Fatalf("the directory is %s, want a name of %d bytes in %s", private, privateName, dir)
	}
}
