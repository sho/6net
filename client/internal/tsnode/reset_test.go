package tsnode

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http/httptest"
	"net/netip"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/loopback"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv6"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/wgengine/netstack"

	"github.com/sho/6net/client/internal/undelivered"
	"github.com/sho/6net/client/internal/version"
)

// The pinned library keeps its gVisor stack where gvisorStack looks. This is
// what fails when the pin moves to one that does not.
func TestThePinnedNetstackKeepsItsStackWhereTheNodeLooks(t *testing.T) {
	if _, err := stackFieldIn(reflect.TypeFor[netstack.Impl]()); err != nil {
		t.Error(err)
	}
}

// A library that keeps it elsewhere, or keeps something else there, is
// refused by the field's name and the pinned version, and so is a netstack
// with nothing in the field.
func TestANetstackWithoutItsStackIsRefused(t *testing.T) {
	type moved struct{ stack *stack.Stack }
	type changed struct{ ipstack stack.Stack }
	type another struct{ ipstack *tcpip.Route }

	for name, of := range map[string]reflect.Type{
		"the field has another name": reflect.TypeFor[moved](),
		"it is not a pointer":        reflect.TypeFor[changed](),
		"it points to another type":  reflect.TypeFor[another](),
	} {
		t.Run(name, func(t *testing.T) {
			_, err := stackFieldIn(of)
			if err == nil {
				t.Fatal("it was accepted")
			}
			for _, want := range []string{stackField, version.Genscale} {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal does not name %q: %v", want, err)
				}
			}
		})
	}

	if _, err := gvisorStack(&netstack.Impl{}); err == nil || !strings.Contains(err.Error(), stackField) {
		t.Errorf("a netstack with no stack in it was answered with %v, want a refusal that names the field", err)
	}
}

// A node on a library without a field it reads is refused as it starts, and not when
// a connection has to be reset. The engine is a real one: the same server is
// taken once each field is where the node looks.
func TestANodeDoesNotStartOnALibraryWithoutTheField(t *testing.T) {
	quietLibrary()
	control := &testcontrol.Server{Logf: t.Logf}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)
	srv := &tsnet.Server{Dir: t.TempDir(), Hostname: "no-field", ControlURL: control.HTTPTestServer.URL, AuthKey: "test", Logf: t.Logf}
	t.Cleanup(func() { srv.Close() })
	if err := srv.Start(); err != nil {
		t.Fatal(err)
	}

	for name, field := range map[string]*string{
		"the stack":         &stackField,
		"the queue":         &queueCount[0],
		"the queue's count": &queueCount[1],
	} {
		pinned := *field
		*field = "notThere"
		node, err := New(srv)
		*field = pinned
		if err == nil || node != nil {
			t.Fatalf("New answered %v and %v on a library without the field of %s, want a refusal", node, err, name)
		}
		for _, want := range []string{"notThere", version.Genscale} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("the refusal for %s does not name %q: %v", name, want, err)
			}
		}
	}

	if _, err := New(srv); err != nil {
		t.Errorf("the same server, with the fields where the node looks: %v", err)
	}
}

// inMemory is a gVisor stack with one address, that reaches itself.
type inMemory struct {
	t        *testing.T
	stack    *stack.Stack
	address  tcpip.Address
	listener *gonet.TCPListener
	link     *losing
}

// losing is the stack's link to itself, which loses what the dialling end
// sends once it is told to: all of it, or steadily some.
type losing struct {
	stack.LinkEndpoint
	lost atomic.Bool

	// every has one in so many of the dialling end's segments lost, the first
	// two times each is sent. small has them small.
	every atomic.Int32
	small bool
	mu    sync.Mutex
	sent  map[uint32]int // times each segment was sent, by its sequence number
}

func (l *losing) MTU() uint32 {
	if l.small {
		return 1280
	}
	return l.LinkEndpoint.MTU()
}

// loses says whether a segment of the dialling end is lost.
func (l *losing) loses(segment header.TCP) bool {
	every := int(l.every.Load())
	if every == 0 {
		return l.lost.Load()
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.sent == nil {
		l.sent = map[uint32]int{}
	}
	at := segment.SequenceNumber()
	if _, before := l.sent[at]; !before {
		l.sent[at] = 0
		if len(l.sent)%every != 0 {
			l.sent[at] = 2
		}
	}
	l.sent[at]++
	return l.sent[at] <= 2
}

func (l *losing) WritePackets(pkts stack.PacketBufferList) (int, tcpip.Error) {
	for _, pkt := range pkts.AsSlice() {
		if segment := header.TCP(pkt.TransportHeader().Slice()); segment.SourcePort() == callersPort && l.loses(segment) {
			continue
		}
		var one stack.PacketBufferList
		one.PushBack(pkt)
		if _, err := l.LinkEndpoint.WritePackets(one); err != nil {
			return 0, err
		}
	}
	return pkts.Len(), nil
}

const servicePort, callersPort = 4444, 40123

func newInMemory(t *testing.T) *inMemory {
	t.Helper()
	return newInMemoryOver(t, &losing{LinkEndpoint: loopback.New()})
}

func newInMemoryOver(t *testing.T, link *losing) *inMemory {
	t.Helper()
	m := &inMemory{t: t, address: tcpip.AddrFromSlice(net.ParseIP("fd06:6e7:0:1::1")), link: link}
	m.stack = stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv6.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol},
	})
	t.Cleanup(m.stack.Destroy)
	if err := m.stack.CreateNIC(1, m.link); err != nil {
		t.Fatal(err)
	}
	at := tcpip.ProtocolAddress{Protocol: ipv6.ProtocolNumber, AddressWithPrefix: m.address.WithPrefix()}
	if err := m.stack.AddProtocolAddress(1, at, stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	m.stack.SetRouteTable([]tcpip.Route{{Destination: at.AddressWithPrefix.Subnet(), NIC: 1}})

	m.listener = m.listen(servicePort)
	return m
}

func (m *inMemory) at(port uint16) tcpip.FullAddress {
	return tcpip.FullAddress{NIC: 1, Addr: m.address, Port: port}
}

func (m *inMemory) listen(port uint16) *gonet.TCPListener {
	m.t.Helper()
	listener, err := gonet.ListenTCP(m.stack, m.at(port), ipv6.ProtocolNumber)
	if err != nil {
		m.t.Fatal(err)
	}
	m.t.Cleanup(func() { listener.Close() })
	return listener
}

// dial is a connection from callersPort, both its ends: always the same two
// addresses and ports.
func (m *inMemory) dial() (near *resettable, far net.Conn) {
	m.t.Helper()
	ctx, cancel := context.WithTimeout(m.t.Context(), 10*time.Second)
	defer cancel()
	conn, err := gonet.DialTCPWithBind(ctx, m.stack, m.at(callersPort), m.at(servicePort), ipv6.ProtocolNumber)
	if err != nil {
		m.t.Fatal(err)
	}
	far, err = m.listener.Accept()
	if err != nil {
		m.t.Fatal(err)
	}
	return newResettable(conn, m.stack, conn.LocalAddr(), conn.RemoteAddr()), far
}

// open fails the test unless a byte goes each way.
func open(t *testing.T, near, far net.Conn) {
	t.Helper()
	for _, way := range [][2]net.Conn{{near, far}, {far, near}} {
		_ = way[1].SetDeadline(time.Now().Add(5 * time.Second))
		if _, err := way[0].Write([]byte{'.'}); err != nil {
			t.Fatalf("writing on a connection that should be open: %v", err)
		}
		if _, err := io.ReadFull(way[1], make([]byte, 1)); err != nil {
			t.Fatalf("reading from a connection that should be open: %v", err)
		}
	}
}

// The far end of a connection that is reset reads what had reached it and
// then an error. Closed, it reads the end of the stream.
func TestAConnectionTheNodeDialledIsReset(t *testing.T) {
	for name, c := range map[string]struct {
		ends  func(*resettable) error
		reset bool
	}{
		"reset":  {ends: (*resettable).Reset, reset: true},
		"closed": {ends: func(c *resettable) error { return c.Close() }},
	} {
		t.Run(name, func(t *testing.T) {
			near, far := newInMemory(t).dial()
			if _, err := near.Write([]byte("part")); err != nil {
				t.Fatal(err)
			}
			if err := c.ends(near); err != nil {
				t.Errorf("ending the connection: %v", err)
			}

			_ = far.SetReadDeadline(time.Now().Add(5 * time.Second))
			got, err := io.ReadAll(far)
			if string(got) != "part" {
				t.Errorf("the far end read %q, want what had reached it", got)
			}
			if c.reset && (err == nil || !strings.Contains(err.Error(), "reset")) {
				t.Errorf("the far end's reading ended with %v, want a reset", err)
			}
			if !c.reset && err != nil {
				t.Errorf("the far end's reading ended with %v, want the end of the stream", err)
			}
		})
	}
}

// A connection that is over resets nothing: not a second time, and not the
// connection that has its addresses and ports by then.
func TestAConnectionThatIsOverResetsNothing(t *testing.T) {
	m := newInMemory(t)

	over, _ := m.dial()
	if err := over.Reset(); err != nil {
		t.Fatal(err)
	}
	if err := over.Reset(); err != nil {
		t.Errorf("resetting a connection that is over: %v", err)
	}

	near, far := m.dial()
	if err := over.Reset(); err != nil {
		t.Errorf("resetting a connection that is over: %v", err)
	}
	open(t, near, far)
}

// What a lookup finds is taken for the connection's own only if the
// connection is still open after it.
func TestOnlyTheConnectionsOwnEndpointIsReset(t *testing.T) {
	t.Run("its own", func(t *testing.T) {
		m := newInMemory(t)
		near, _ := m.dial()
		if near.endpoint(m.stack.FindTransportEndpoint) == nil {
			t.Error("an open connection's endpoint was not found")
		}
	})

	t.Run("nothing is found", func(t *testing.T) {
		m := newInMemory(t)
		near, far := m.dial()
		nothing := func(tcpip.NetworkProtocolNumber, tcpip.TransportProtocolNumber, stack.TransportEndpointID, tcpip.NICID) stack.TransportEndpoint {
			return nil
		}
		if got := near.endpoint(nothing); got != nil {
			t.Errorf("a lookup that found nothing answered %v", got)
		}
		open(t, near, far)
	})

	// The connection ends, and its port may be used again, between its
	// addresses being read and their being looked up.
	for name, c := range map[string]struct {
		then  func(*inMemory)
		finds bool
	}{
		"another connection has its port": {then: func(m *inMemory) { m.dial() }, finds: true},
		"a listener has its port":         {then: func(m *inMemory) { m.listen(callersPort) }, finds: true},
		"nobody has its port":             {then: func(*inMemory) {}},
	} {
		t.Run(name, func(t *testing.T) {
			m := newInMemory(t)
			near, _ := m.dial()
			var found stack.TransportEndpoint
			late := func(n tcpip.NetworkProtocolNumber, p tcpip.TransportProtocolNumber, id stack.TransportEndpointID, nic tcpip.NICID) stack.TransportEndpoint {
				if err := near.Reset(); err != nil {
					t.Error(err)
				}
				c.then(m)
				found = m.stack.FindTransportEndpoint(n, p, id, nic)
				return found
			}
			if got := near.endpoint(late); got != nil {
				t.Errorf("the endpoint of a connection that had ended was answered: %v", got)
			}
			if c.finds != (found != nil) {
				t.Errorf("the lookup found %v, so this did not show what it is for", found)
			}
		})
	}
}

// ending is a connection that keeps how it was ended.
type ending struct {
	net.Conn
	how []string
}

func (e *ending) Close() error { e.how = append(e.how, "closed"); return nil }

type resets struct{ *ending }

func (r resets) Reset() error { r.how = append(r.how, "reset"); return nil }

type lingers struct{ *ending }

func (l lingers) SetLinger(sec int) error {
	if sec == 0 {
		l.how = append(l.how, "no linger")
	}
	return nil
}

// A connection in the node's record is reset in the way the connection under
// it can be, and leaves the record.
func TestAHeldConnectionIsResetInTheWayItCanBe(t *testing.T) {
	for want, under := range map[string]func(*ending) net.Conn{
		"reset":            func(e *ending) net.Conn { return resets{e} },
		"no linger closed": func(e *ending) net.Conn { return lingers{e} },
		"closed":           func(e *ending) net.Conn { return e },
	} {
		t.Run(want, func(t *testing.T) {
			s, e := newStanding(), &ending{}
			conn := s.holdDialled(under(e), fl(device, peer, 9301), false)
			if err := conn.(interface{ Reset() error }).Reset(); err != nil {
				t.Error(err)
			}
			if got := strings.Join(e.how, " "); got != want {
				t.Errorf("the connection was ended by %q, want %q", got, want)
			}
			if len(s.open) != 0 || len(s.unadmitted) != 0 {
				t.Errorf("a connection that was reset is still in the record")
			}
		})
	}
}

// A connection that is over as its dial returns is the one that was asked for,
// from and to the addresses that were dialled.
func TestAConnectionThatIsOverAsItsDialReturnsHasTheAddressesDialled(t *testing.T) {
	m := newInMemory(t)
	near, far := m.dial()
	defer far.Close()
	from, to := near.LocalAddr().String(), near.RemoteAddr().String()
	_ = near.Reset()
	if at := near.TCPConn.RemoteAddr(); at != nil {
		t.Fatalf("the netstack still gives a connection that is over the far address %v", at)
	}

	dst := netip.MustParseAddrPort(to)
	conn := newDialled(near.TCPConn, m.stack, netip.MustParseAddrPort(from).Addr(), dst)
	if local, remote := conn.LocalAddr(), conn.RemoteAddr(); local.String() != from || remote.String() != to {
		t.Errorf("it says it is from %v to %v, want %s and %s", local, remote, from, to)
	}
}

// A connection of the netstack is asked whether its far end is there as it is
// told to, and one that is over is not told anything.
func TestAConnectionOfTheNetstackIsToldHowToAskWhetherItsFarEndIsThere(t *testing.T) {
	m := newInMemory(t)
	conn, far := m.dial()
	defer far.Close()
	set := func(config net.KeepAliveConfig) {
		t.Helper()
		if err := (&held{Conn: conn}).SetKeepAliveConfig(config); err != nil {
			t.Fatal(err)
		}
	}
	has := func(on bool, idle, interval time.Duration, count int) {
		t.Helper()
		var i tcpip.KeepaliveIdleOption
		var v tcpip.KeepaliveIntervalOption
		if err := conn.own.GetSockOpt(&i); err != nil {
			t.Fatal(err)
		}
		if err := conn.own.GetSockOpt(&v); err != nil {
			t.Fatal(err)
		}
		n, err := conn.own.GetSockOptInt(tcpip.KeepaliveCountOption)
		if err != nil {
			t.Fatal(err)
		}
		if got := conn.own.SocketOptions().GetKeepAlive(); got != on || time.Duration(i) != idle || time.Duration(v) != interval || n != count {
			t.Errorf("it asks (%v) after %s, every %s, %d times, want (%v) %s, %s, %d", got, time.Duration(i), time.Duration(v), n, on, idle, interval, count)
		}
	}
	set(net.KeepAliveConfig{Enable: true, Idle: 50 * time.Second, Interval: 20 * time.Second, Count: 12})
	has(true, 50*time.Second, 20*time.Second, 12)
	// What is not positive is left as it is.
	set(net.KeepAliveConfig{Enable: true, Idle: -1, Count: 3})
	has(true, 50*time.Second, 20*time.Second, 3)
	set(net.KeepAliveConfig{})
	has(false, 50*time.Second, 20*time.Second, 3)

	_ = conn.Reset()
	if err := conn.SetKeepAliveConfig(net.KeepAliveConfig{Enable: true}); !errors.Is(err, net.ErrClosed) {
		t.Errorf("a connection that is closed answered %v, want that it is", err)
	}
}

// A connection that was over before its endpoint was found has nobody to ask.
func TestAConnectionThatWasOverBeforeItWasFoundHasNobodyToAsk(t *testing.T) {
	m := newInMemory(t)
	conn, far := m.dial()
	defer far.Close()
	_ = conn.Reset()
	over := newResettable(conn.TCPConn, m.stack, conn.LocalAddr(), conn.RemoteAddr())
	if over.own != nil {
		t.Fatal("the endpoint of a connection that is over was found")
	}
	if err := over.SetKeepAliveConfig(net.KeepAliveConfig{Enable: true, Idle: 1, Interval: 1, Count: 1}); !errors.Is(err, net.ErrClosed) {
		t.Errorf("it answered %v, want that it is closed", err)
	}
}

// A connection says that it is over once its far end has broken it, though the
// far end had ended its side before, and not where it has only done that. One
// that is held to the node's rules says what the connection under it does, the
// netstack's or a kernel's.
func TestAConnectionSaysWhetherItsFarEndIsGone(t *testing.T) {
	netstacks := func(t *testing.T) (near, far net.Conn) {
		m := newInMemory(t)
		far, near = m.dial()
		return newResettable(near.(*gonet.TCPConn), m.stack, near.LocalAddr(), near.RemoteAddr()), far
	}
	kernel := func(t *testing.T) (near, far net.Conn) {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()
		if far, err = net.Dial("tcp", ln.Addr().String()); err != nil {
			t.Fatal(err)
		}
		if near, err = ln.Accept(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { near.Close(); far.Close() })
		return near, far
	}
	for name, c := range map[string]struct {
		open     func(t *testing.T) (near, far net.Conn)
		finishes bool
	}{
		"the netstack's, that had finished": {netstacks, true},
		"the netstack's, that had not":      {netstacks, false},
		"a kernel's, that had finished":     {kernel, true},
	} {
		t.Run(name, func(t *testing.T) {
			under, far := c.open(t)
			near := &held{Conn: under}
			if c.finishes {
				if err := far.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
					t.Fatal(err)
				}
				_ = near.SetReadDeadline(time.Now().Add(10 * time.Second))
				if _, err := near.Read(make([]byte, 1)); err != io.EOF {
					t.Fatalf("it read %v, want the end", err)
				}
			}
			if near.Gone() {
				t.Error("a far end that is there is said to be gone")
			}
			_ = (&held{Conn: far}).reset()
			for deadline := time.Now().Add(10 * time.Second); !near.Gone(); time.Sleep(time.Millisecond) {
				if time.Now().After(deadline) {
					t.Fatal("a far end that is gone is not said to be")
				}
			}
		})
	}
	if !(&resettable{}).Gone() {
		t.Error("a connection that was over before it was handed on is said to be there")
	}
}

// The end of the stream is something to come until the far end's system has it,
// for whoever is to reset the connection after it, and for nobody else.
func TestTheEndOfTheStreamIsWaitedForWhereAskedFor(t *testing.T) {
	m := newInMemory(t)
	under, far := m.dial()
	near := &held{Conn: under}
	open(t, near, far)
	eventually := func(what string, is func() bool) {
		t.Helper()
		for deadline := time.Now().Add(20 * time.Second); !is(); time.Sleep(time.Millisecond) {
			if time.Now().After(deadline) {
				t.Fatalf("waited 20 seconds for %s", what)
			}
		}
	}
	eventually("everything to arrive", func() bool { n, _ := near.Queued(); return n == 0 })
	if near.EndQueued() {
		t.Error("an end is on its way that nobody said")
	}

	m.link.lost.Store(true)
	if err := under.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	short := func(wait func(net.Conn, time.Duration, time.Time, <-chan struct{}) bool) bool {
		return wait(near, 200*time.Millisecond, time.Time{}, nil)
	}
	if !near.EndQueued() || short(undelivered.WaitEnd) {
		t.Error("the end is said to have arrived, and it was lost")
	}
	if !short(undelivered.Wait) {
		t.Error("the end is waited for by who only asks for what was written")
	}
	m.link.lost.Store(false)
	if !undelivered.WaitEnd(near, 20*time.Second, time.Time{}, nil) || near.EndQueued() {
		t.Error("the end is said not to have arrived, and it was sent again")
	}
	_ = under.Reset()
	if near.EndQueued() {
		t.Error("a connection that is over has an end on its way")
	}
}
