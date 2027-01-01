package socks

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
)

const peer = "[fd06:6e7:0:a::9]:8080"

func TestParseTakesALoopbackPortOrASocket(t *testing.T) {
	for value, want := range map[string]Spec{
		"":                     {},
		"127.0.0.1:1080":       {Network: "tcp", Address: "127.0.0.1:1080"},
		"127.0.0.2:0":          {Network: "tcp", Address: "127.0.0.2:0"},
		"[::1]:1080":           {Network: "tcp", Address: "[::1]:1080"},
		"unix:/run/6net/socks": {Network: "unix", Address: "/run/6net/socks"},
	} {
		spec, err := Parse(value, "")
		if err != nil || spec != want {
			t.Errorf("Parse(%q) = %+v, %v, want %+v", value, spec, err, want)
		}
	}
}

func TestParseRefusesEverythingThatIsNotThisMachine(t *testing.T) {
	for _, value := range []string{
		"0.0.0.0:1080", "[::]:1080", ":1080", "192.168.1.5:1080", "[fd06:6e7:0:a::5]:1080",
		"localhost:1080", "example.com:1080", "127.0.0.1", "1080", "[fe80::1%lo0]:1080", "[::1%lo0]:1080",
		"tcp://127.0.0.1:1080", "unix:", "unix:socks", "unix:/run/../socks", "unix:/run/so\ncks", "/run/6net/socks",
	} {
		spec, err := Parse(value, "")
		if err == nil {
			t.Errorf("Parse(%q) = %+v, want a refusal", value, spec)
			continue
		}
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
			t.Errorf("Parse(%q) exits (%d, %v), want (%d, true)", value, code, fatal, exitcodes.Usage)
		}
	}
}

func secret(t *testing.T, content string, mode os.FileMode) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "hunter2-path")
	if err := os.WriteFile(path, []byte(content), mode); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestThePasswordIsReadFromAPrivateFile(t *testing.T) {
	for content, want := range map[string]string{
		"open sesame, open sesame\n":   "open sesame, open sesame",
		"open sesame, open sesame\r\n": "open sesame, open sesame",
		"open sesame, open sesame":     "open sesame, open sesame",
		" padded with spaces \n":       " padded with spaces ",
		"sixteen bytes it":             "sixteen bytes it",
	} {
		spec, err := Parse("127.0.0.1:1080", secret(t, content, 0o600))
		if err != nil || spec.Password != want {
			t.Errorf("a file holding %q gave %q, %v, want %q", content, spec.Password, err, want)
		}
		if strings.Contains(spec.String(), want) || strings.Contains(fmt.Sprintf("%v", spec.String()), want) {
			t.Errorf("the address %q carries the password", spec.String())
		}
	}
}

func TestAPasswordFileThatIsNotPrivateOrNotOneLineIsRefusedWithoutSayingWhatItHolds(t *testing.T) {
	link := filepath.Join(t.TempDir(), "hunter2-path")
	if err := os.Symlink(secret(t, "open sesame, open sesame\n", 0o600), link); err != nil {
		t.Fatal(err)
	}
	for name, path := range map[string]string{
		"readable by the group": secret(t, "open sesame, open sesame\n", 0o640),
		"readable by everyone":  secret(t, "open sesame, open sesame\n", 0o604),
		"a symlink":             link,
		"a directory":           t.TempDir(),
		"missing":               filepath.Join(t.TempDir(), "hunter2-path"),
		"empty":                 secret(t, "", 0o600),
		"only a line ending":    secret(t, "\n", 0o600),
		"two lines":             secret(t, "open sesame, open sesame\nopen sesame, open sesame\n", 0o600),
		"too long":              secret(t, strings.Repeat("open sesame", 30), 0o600),
		// Nothing slows a client that guesses, so a short one is not taken.
		"one a person chose":      secret(t, "open sesame\n", 0o600),
		"a byte short of sixteen": secret(t, "fifteen bytes..\n", 0o600),
		"sixteen with its ending": secret(t, "fifteen bytes..\r\n", 0o600),
	} {
		spec, err := Parse("127.0.0.1:1080", path)
		if err == nil {
			t.Errorf("a password file that is %s was taken: %q", name, spec.Password)
			continue
		}
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
			t.Errorf("%s: exits (%d, %v), want (%d, true)", name, code, fatal, exitcodes.Usage)
		}
		if strings.Contains(err.Error(), "sesame") || strings.Contains(err.Error(), "hunter2") {
			t.Errorf("%s: the refusal says what the file holds or where it is: %v", name, err)
		}
	}
}

func TestAPasswordFileNeedsAProxy(t *testing.T) {
	if _, err := Parse("", secret(t, "open sesame, open sesame\n", 0o600)); err == nil {
		t.Fatal("a password file with no --socks5 was taken")
	}
}

// overlay stands in for the node: it records what it was asked to dial and
// answers with a connection that says each line back in upper case.
type overlay struct {
	mu     sync.Mutex
	dialed []netip.AddrPort
}

func (o *overlay) dial(_ context.Context, dst netip.AddrPort) (net.Conn, error) {
	o.mu.Lock()
	o.dialed = append(o.dialed, dst)
	o.mu.Unlock()
	near, far := net.Pipe()
	go func() {
		defer far.Close()
		lines := bufio.NewScanner(far)
		for lines.Scan() {
			fmt.Fprintln(far, strings.ToUpper(lines.Text()))
		}
	}()
	return addressed{near}, nil
}

// addressed is a pipe with an address the server can put in its answer.
type addressed struct{ net.Conn }

func (addressed) LocalAddr() net.Addr {
	return net.TCPAddrFromAddrPort(netip.MustParseAddrPort("[fd06:6e7:0:a::5]:40000"))
}

func (o *overlay) dials() []netip.AddrPort {
	o.mu.Lock()
	defer o.mu.Unlock()
	return append([]netip.AddrPort(nil), o.dialed...)
}

type lines struct {
	mu   sync.Mutex
	said []string
}

func (l *lines) logf(format string, args ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.said = append(l.said, fmt.Sprintf(format, args...))
}

func (l *lines) all() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.Join(l.said, "\n")
}

func start(t *testing.T, spec Spec) (*Proxy, *overlay, *lines) {
	t.Helper()
	node, log := &overlay{}, &lines{}
	proxy, err := Start(spec, node.dial, log.logf)
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	t.Cleanup(proxy.Close)
	return proxy, node, log
}

// The client's half of RFC 1928 and RFC 1929, as far as a CONNECT.

var errRefused = errors.New("the proxy refused")

func greet(conn net.Conn, password string) error {
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	method := byte(0)
	if password != "" {
		method = 2
	}
	if _, err := conn.Write([]byte{5, 1, method}); err != nil {
		return err
	}
	answer := make([]byte, 2)
	if _, err := io.ReadFull(conn, answer); err != nil {
		return err
	}
	if answer[1] != method {
		return fmt.Errorf("%w the way in: method %#x", errRefused, answer[1])
	}
	if password == "" {
		return nil
	}
	hello := append([]byte{1, byte(len(Username))}, Username...)
	hello = append(append(hello, byte(len(password))), password...)
	if _, err := conn.Write(hello); err != nil {
		return err
	}
	if _, err := io.ReadFull(conn, answer); err != nil {
		return err
	}
	if answer[1] != 0 {
		return fmt.Errorf("%w the password", errRefused)
	}
	return nil
}

// asking is the request for target, which is an address and port or a name
// and port.
func asking(target string) ([]byte, error) {
	host, port, err := net.SplitHostPort(target)
	if err != nil {
		return nil, err
	}
	var number uint16
	if _, err := fmt.Sscanf(port, "%d", &number); err != nil {
		return nil, err
	}
	request := []byte{5, 1, 0}
	if ip, err := netip.ParseAddr(host); err != nil {
		request = append(append(request, 3, byte(len(host))), host...)
	} else if ip.Is4() {
		request = append(append(request, 1), ip.AsSlice()...)
	} else {
		request = append(append(request, 4), ip.AsSlice()...)
	}
	return binary.BigEndian.AppendUint16(request, number), nil
}

// connect asks for target.
func connect(conn net.Conn, target string) error {
	request, err := asking(target)
	if err != nil {
		return err
	}
	if _, err := conn.Write(request); err != nil {
		return err
	}
	head := make([]byte, 4)
	if _, err := io.ReadFull(conn, head); err != nil {
		return err
	}
	if head[1] != 0 {
		return fmt.Errorf("%w the destination: reply %#x", errRefused, head[1])
	}
	rest := map[byte]int{1: 4 + 2, 4: 16 + 2}[head[3]]
	_, err = io.ReadFull(conn, make([]byte, rest))
	return err
}

func through(t *testing.T, network, address, password, target string) (net.Conn, error) {
	t.Helper()
	conn, err := net.Dial(network, address)
	if err != nil {
		t.Fatalf("dial the proxy: %v", err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	if err := greet(conn, password); err != nil {
		return nil, err
	}
	if err := connect(conn, target); err != nil {
		return conn, err
	}
	// The time greet gave was for asking. What is carried has none of the
	// test's, unless the test sets one.
	_ = conn.SetDeadline(time.Time{})
	return conn, nil
}

func shout(t *testing.T, conn net.Conn) {
	t.Helper()
	// Its own time, so that a connection that carries nothing fails the test
	// and does not hold it.
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	defer conn.SetDeadline(time.Time{})
	if _, err := fmt.Fprintln(conn, "hello"); err != nil {
		t.Fatalf("to the proxy: %v", err)
	}
	line, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil || line != "HELLO\n" {
		t.Fatalf("through the proxy: %q, %v", line, err)
	}
}

func loopback(t *testing.T, password string) (string, *overlay, *lines) {
	t.Helper()
	proxy, node, log := start(t, Spec{Network: "tcp", Address: "127.0.0.1:0", Password: password})
	if proxy.Port() == 0 {
		t.Fatal("a proxy on a TCP port names no port")
	}
	return fmt.Sprintf("127.0.0.1:%d", proxy.Port()), node, log
}

func TestAConnectionToAnOverlayAddressLeavesThroughTheNode(t *testing.T) {
	address, node, _ := loopback(t, "")
	conn, err := through(t, "tcp", address, "", peer)
	if err != nil {
		t.Fatalf("connect: %v", err)
	}
	shout(t, conn)
	if got := node.dials(); len(got) != 1 || got[0] != netip.MustParseAddrPort(peer) {
		t.Fatalf("the node was asked for %v, want %s", got, peer)
	}
}

func TestADestinationOutsideTheRangeIsRefusedBeforeTheNodeIsAsked(t *testing.T) {
	address, node, log := loopback(t, "")
	said := func(line, missing string) {
		t.Helper()
		for deadline := time.Now().Add(5 * time.Second); !strings.Contains(log.all(), line); time.Sleep(10 * time.Millisecond) {
			if time.Now().After(deadline) {
				t.Fatalf("%s:\n%s", missing, log.all())
			}
		}
	}
	for i, target := range []string{
		"93.184.216.34:443",            // the internet
		"127.0.0.1:22",                 // this machine
		"[::1]:22",                     //
		"100.64.0.7:22",                // an address the engine's own range would have held
		"[2606:4700::1111]:443",        //
		"[::ffff:127.0.0.1]:22",        // this machine, written as IPv6
		"[fd06:6e8::1]:80",             // beside the range
		"[fd7a:115c:a1e0::1]:80",       // the engine's range before 6net's
		"example.com:443",              // a name is not looked up
		"peer.acme.6net.example:443",   //
		"fd06-6e7-0-a--9.sslip.io:443", //
	} {
		if _, err := through(t, "tcp", address, "", target); !errors.Is(err, errRefused) {
			t.Errorf("a connection to %s: %v, want a refusal", target, err)
		}
		// A refusal is written down after the client has its answer, so the
		// first is waited for: the ones after it are not to be written first.
		if i == 0 {
			said("refused 93.184.216.34:443: outside fd06:6e7::/48", "the first refusal was not said")
		}
	}
	if got := node.dials(); len(got) != 0 {
		t.Fatalf("the node was asked for %v", got)
	}
	// Said, but not once a connection: a client decides how many there are.
	said("[RATELIMIT]", "eleven refusals were all written down")
}

func TestARefusalSaysWhy(t *testing.T) {
	node := &overlay{}
	for target, says := range map[string]string{
		"93.184.216.34:443": "refused 93.184.216.34:443: outside fd06:6e7::/48",
		"example.com:443":   `refused "example.com:443": not an address and port, and names are not looked up`,
		"exa\nmple.com:443": `refused "exa\nmple.com:443"`,
	} {
		if _, err := only(node.dial, nil)(t.Context(), "tcp", target); err == nil || !strings.Contains(err.Error(), says) {
			t.Errorf("a connection to %q: %v, want %q", target, err, says)
		}
	}
	if got := node.dials(); len(got) != 0 {
		t.Fatalf("the node was asked for %v", got)
	}
}

func TestOnlyTCPIsCarried(t *testing.T) {
	node := &overlay{}
	if _, err := only(node.dial, nil)(t.Context(), "udp", peer); err == nil || !strings.Contains(err.Error(), "only TCP") {
		t.Fatalf("a datagram to an overlay address: %v, want a refusal", err)
	}
	if got := node.dials(); len(got) != 0 {
		t.Fatalf("the node was asked for %v", got)
	}
}

// A UDP ASSOCIATE asks for a UDP port on this machine, which would take
// datagrams from any process, password or not. The proxy carries no UDP, so the
// request is refused and no port is opened.
func TestUDPAssociateIsRefusedAndOpensNoPort(t *testing.T) {
	for name, password := range map[string]string{"with no password": "", "with a password": "open sesame, open sesame"} {
		address, node, log := loopback(t, password)
		// Each way an address can be written, and the request sent whole and
		// a byte at a time: the proxy sees it however it arrives.
		for _, associate := range [][]byte{
			{5, 3, 0, 1, 0, 0, 0, 0, 0, 0},
			append(append([]byte{5, 3, 0, 4}, netip.MustParseAddr("::").AsSlice()...), 0, 0),
			append(append([]byte{5, 3, 0, 3, 9}, "localhost"...), 0, 0),
		} {
			for _, whole := range []bool{true, false} {
				conn, err := net.Dial("tcp", address)
				if err != nil {
					t.Fatal(err)
				}
				if err := greet(conn, password); err != nil {
					t.Fatalf("%s: %v", name, err)
				}
				step := 1
				if whole {
					step = len(associate)
				}
				for at := 0; at < len(associate); at += step {
					if _, err := conn.Write(associate[at : at+step]); err != nil {
						t.Fatal(err)
					}
				}
				answer := make([]byte, 10)
				if _, err := io.ReadFull(conn, answer); err != nil {
					t.Fatalf("%s: the answer to %v: %v", name, associate, err)
				}
				// 7 is "command not supported". A port would come with 0.
				if answer[1] != 7 || binary.BigEndian.Uint16(answer[8:]) != 0 {
					t.Fatalf("%s: UDP ASSOCIATE %v was answered %v, want reply 7 and no port", name, associate, answer)
				}
				if _, err := conn.Read(make([]byte, 1)); err != io.EOF {
					t.Fatalf("%s: after the refusal the connection was not closed: %v", name, err)
				}
				_ = conn.Close()
			}
		}
		if said := log.all(); !strings.Contains(said, "refused UDP ASSOCIATE: only TCP is carried") {
			t.Fatalf("%s: the refusal was not said:\n%s", name, said)
		}
		// A CONNECT is still a CONNECT.
		conn, err := through(t, "tcp", address, password, peer)
		if err != nil {
			t.Fatalf("%s: connect after the refusals: %v", name, err)
		}
		shout(t, conn)
		if got := node.dials(); len(got) != 1 {
			t.Fatalf("%s: the node was asked for %v", name, got)
		}
	}
}

func TestWithAPasswordAClientMustGiveIt(t *testing.T) {
	address, node, _ := loopback(t, "open sesame")
	if _, err := through(t, "tcp", address, "", peer); !errors.Is(err, errRefused) {
		t.Fatalf("no password: %v, want a refusal", err)
	}
	for _, wrong := range []string{"open sesam", "open sesame ", "Open sesame", "x"} {
		if _, err := through(t, "tcp", address, wrong, peer); !errors.Is(err, errRefused) {
			t.Fatalf("the password %q: %v, want a refusal", wrong, err)
		}
	}
	if got := node.dials(); len(got) != 0 {
		t.Fatalf("the node was asked for %v before any password was right", got)
	}
	conn, err := through(t, "tcp", address, "open sesame", peer)
	if err != nil {
		t.Fatalf("the right password: %v", err)
	}
	shout(t, conn)
}

func TestWhatItSaysWhenItStarts(t *testing.T) {
	_, _, open := loopback(t, "")
	if said := open.all(); !strings.Contains(said, "any user or process on this machine can act as this device") ||
		!strings.Contains(said, "unix socket") || !strings.Contains(said, "--socks5-password-file") {
		t.Errorf("an open loopback port did not say who can use it:\n%s", said)
	}
	_, _, locked := loopback(t, "open sesame")
	if said := locked.all(); strings.Contains(said, "any user or process") || strings.Contains(said, "sesame") ||
		!strings.Contains(said, "listening on 127.0.0.1:") {
		t.Errorf("a port with a password said:\n%s", said)
	}
	path := filepath.Join(short(t), "socks")
	_, _, socket := start(t, Spec{Network: "unix", Address: path})
	if said := socket.all(); said != "socks5: listening on unix:"+path {
		t.Errorf("a unix socket said:\n%s", said)
	}
}

// short is a directory whose path leaves room for a socket's name: a socket
// path is at most 104 bytes on macOS, and t.TempDir is most of that.
func short(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "6s")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

func TestAUnixSocketIsOnlyItsOwners(t *testing.T) {
	dir := short(t)
	path := filepath.Join(dir, "socks")
	proxy, node, _ := start(t, Spec{Network: "unix", Address: path})

	info, err := os.Lstat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode()&os.ModeSocket == 0 || info.Mode().Perm() != 0o600 {
		t.Fatalf("the socket is %v, want a socket of mode 0600", info.Mode())
	}
	if proxy.Port() != 0 {
		t.Fatalf("a unix socket names port %d", proxy.Port())
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 {
		t.Fatalf("beside the socket: %v, %v", entries, err)
	}

	conn, err := through(t, "unix", path, "", peer)
	if err != nil {
		t.Fatalf("connect: %v", err)
	}
	shout(t, conn)
	if got := node.dials(); len(got) != 1 {
		t.Fatalf("the node was asked for %v", got)
	}

	proxy.Close()
	if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("after Close the socket is still there: %v", err)
	}
}

func TestASocketLeftBehindIsReplacedAndOneInUseIsNot(t *testing.T) {
	path := filepath.Join(short(t), "socks")

	// Left behind: bound, and its listener gone without removing it.
	stale, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	stale.SetUnlinkOnClose(false)
	_ = stale.Close()

	first, _, _ := start(t, Spec{Network: "unix", Address: path})
	if _, err := Start(Spec{Network: "unix", Address: path}, (&overlay{}).dial, nil); err == nil || !strings.Contains(err.Error(), "in use") {
		t.Fatalf("a second proxy on a socket in use: %v", err)
	}
	if conn, err := through(t, "unix", path, "", peer); err != nil {
		t.Fatalf("the first proxy after the second was refused: %v", err)
	} else {
		shout(t, conn)
	}
	first.Close()

	if err := os.WriteFile(path, []byte("not a socket"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := Start(Spec{Network: "unix", Address: path}, (&overlay{}).dial, nil); err == nil || !strings.Contains(err.Error(), "not a socket") {
		t.Fatalf("a proxy over a file that is not a socket: %v", err)
	}
	if content, err := os.ReadFile(path); err != nil || string(content) != "not a socket" {
		t.Fatalf("the file was touched: %q, %v", content, err)
	}
}

// Parse refuses these. Start does too, for a Spec that was not parsed.
func TestItNeverListensOffThisMachine(t *testing.T) {
	for _, address := range []string{"0.0.0.0:0", "[::]:0", ":0", "localhost:0", "192.0.2.1:0"} {
		proxy, err := Start(Spec{Network: "tcp", Address: address}, (&overlay{}).dial, nil)
		if err == nil {
			proxy.Close()
			t.Errorf("a proxy started on %q", address)
		}
	}
	if proxy, err := Start(Spec{Network: "udp", Address: "127.0.0.1:0"}, (&overlay{}).dial, nil); err == nil {
		proxy.Close()
		t.Error("a proxy started on a network that is neither tcp nor unix")
	}
}

func TestAPortInUseIsAnErrorAndNotAUsageError(t *testing.T) {
	address, _, _ := loopback(t, "")
	_, err := Start(Spec{Network: "tcp", Address: address}, (&overlay{}).dial, nil)
	if err == nil {
		t.Fatal("a second proxy on the same port started")
	}
	// A supervisor does not start an exit 2 again, and a port may only be
	// held by the instance that is still stopping.
	if code, fatal := exitcodes.Of(err); fatal {
		t.Fatalf("a port in use exits %d and is not tried again", code)
	}
}
