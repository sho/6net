package tsnode

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http/httptest"
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/tailscale/wireguard-go/tun/tuntest"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv6"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"tailscale.com/net/netns"
	"tailscale.com/net/packet"
	"tailscale.com/net/tsaddr"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/ipproto"
	"tailscale.com/types/logger"
)

// Only DNS is let through to the service address, whatever tags the build has
// and whatever attributes the node's map gives it.
//
// The node is given a TUN that is a pair of channels, and a second network
// stack on the other side of it is the machine: what that sends takes the path
// a machine's packets take. It needs no root. Interface mode's own TUN is
// asked the same in TestInterfaceModeLetsOnlyDNSThroughToTheServiceAddress.
func TestOnlyDNSIsLetThroughToTheServiceAddress(t *testing.T) {
	quietLibrary()
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	for name, attributes := range map[string]tailcfg.NodeCapMap{
		"a plain map":             nil,
		"a map with an attribute": {tailcfg.NodeAttrDisableWebClient: nil},
	} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
			t.Cleanup(cancel) // the last of all: the TUN is served until the node has closed
			control := serviceAddressControl(t)
			dev := tuntest.NewChannelTUN()
			srv := &tsnet.Server{Dir: t.TempDir(), Hostname: "names", ControlURL: control.HTTPTestServer.URL,
				AuthKey: "test", Logf: logger.Discard, Tun: dev.TUN()}
			t.Cleanup(func() { srv.Close() })
			status, err := srv.Up(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if attributes != nil {
				control.SetNodeCapMap(status.Self.PublicKey, attributes)
				waitForAttribute(t, ctx, srv, tailcfg.NodeAttrDisableWebClient)
			}
			m := machineBehind(t, ctx, dev, status.TailscaleIPs)
			onlyDNSAnswers(t, ctx, m.dial, serviceAddresses()...)
			for _, service := range serviceAddresses() {
				m.ping(t, ctx, service)
			}
		})
	}
}

// The node's own dials open nothing at the service address in userspace mode,
// where a program reaches the overlay through them and through no interface.
// DialPeer is the dial of the SOCKS5 proxy and of client/sixnet/embedded,
// DialInOrg the preflight proxy's, DialGateway the node's own channel. Each
// needs an address of the node's own in the destination's organization, and the
// service address is in none. The dial under them, which is the one a gateway's
// leases use, does not ask that, and what it sends goes to the network and not
// to the engine.
func TestTheNodesOwnDialsOpenNothingAtTheServiceAddress(t *testing.T) {
	quietLibrary()
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	control := serviceAddressControl(t)
	srv := &tsnet.Server{Dir: t.TempDir(), Hostname: "names", ControlURL: control.HTTPTestServer.URL,
		AuthKey: "test", Logf: logger.Discard}
	t.Cleanup(func() { srv.Close() })
	status, err := srv.Up(ctx)
	if err != nil {
		t.Fatal(err)
	}
	node, err := New(srv)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(node.Close)
	// It dials: a listener of its own answers on both families.
	listener, err := srv.Listen("tcp", ":7777")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })

	var closed sync.WaitGroup
	defer closed.Wait()
	for _, own := range status.TailscaleIPs {
		service := tsaddr.TailscaleServiceIP()
		if own.Is6() {
			service = tsaddr.TailscaleServiceIPv6()
			node.SetGrants([]Grant{{Org: "one", Address: own}})
		}
		conn, err := node.dial(ctx, own, netip.AddrPortFrom(own, 7777))
		if err != nil {
			t.Fatalf("the node cannot dial its own listener at %v: %v", own, err)
		}
		conn.Close()
		for _, port := range []uint16{80, 8080, 54321} {
			closed.Go(func() {
				to := netip.AddrPortFrom(service, port)
				short, stop := context.WithTimeout(ctx, 2*time.Second)
				defer stop()
				if conn, err := node.dial(short, own, to); err == nil {
					conn.Close()
					t.Errorf("the dial under them opened %v", to)
				} else if !errors.Is(err, context.DeadlineExceeded) {
					t.Errorf("the dial under them, to %v: %v, want no answer", to, err)
				}
			})
		}
	}
	for _, service := range serviceAddresses() {
		to := netip.AddrPortFrom(service, 80)
		for name, dial := range map[string]func(context.Context, netip.AddrPort) (net.Conn, error){
			"DialInOrg": node.DialInOrg, "DialPeer": node.DialPeer, "DialGateway": node.DialGateway,
		} {
			conn, err := dial(ctx, to)
			if err == nil {
				conn.Close()
			}
			if err == nil || (service.Is6() && !errors.Is(err, ErrNoGrant)) || ctx.Err() != nil {
				t.Errorf("%s to %v: %v, want a refusal", name, to, err)
			}
		}
	}
}

func serviceAddresses() []netip.Addr {
	return []netip.Addr{tsaddr.TailscaleServiceIP(), tsaddr.TailscaleServiceIPv6()}
}

// onlyDNSAnswers asks each of the service addresses given for a name over
// UDP and over TCP, which are answered, and for a connection to other ports,
// none of which opens. The names are asked last, so that they also say that
// the machine could reach the address all the while.
func onlyDNSAnswers(t *testing.T, ctx context.Context, dial func(ctx context.Context, network string, to netip.AddrPort) (net.Conn, error), services ...netip.Addr) {
	t.Helper()
	var closed sync.WaitGroup
	for _, service := range services {
		for _, port := range []uint16{80, 8080, 5252, 443, 54321} {
			closed.Go(func() {
				to := netip.AddrPortFrom(service, port)
				short, stop := context.WithTimeout(ctx, 2*time.Second)
				defer stop()
				if conn, err := dial(short, "tcp", to); err == nil {
					conn.Close()
					t.Errorf("a connection to %v opened", to)
				}
			})
		}
	}
	closed.Wait()
	for _, service := range services {
		for _, network := range []string{"udp", "tcp"} {
			if err := askAName(ctx, dial, network, netip.AddrPortFrom(service, 53)); err != nil {
				t.Errorf("DNS over %s at %v: %v", network, service, err)
			}
		}
	}
}

// askAName asks for the address of a name nobody has. Any answer to the
// question will do: which one is the resolver's own business.
func askAName(ctx context.Context, dial func(context.Context, string, netip.AddrPort) (net.Conn, error), network string, to netip.AddrPort) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	conn, err := dial(ctx, network, to)
	if err != nil {
		return err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	question := []byte("\x36\x37\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x06nobody\x07invalid\x00\x00\x1c\x00\x01")
	if network == "tcp" {
		question = append(binary.BigEndian.AppendUint16(nil, uint16(len(question))), question...)
	}
	if _, err := conn.Write(question); err != nil {
		return err
	}
	answer := make([]byte, 1500)
	if network == "tcp" {
		if _, err := io.ReadFull(conn, answer[:2]); err != nil {
			return err
		}
		answer = answer[:min(len(answer), int(binary.BigEndian.Uint16(answer)))]
		if _, err := io.ReadFull(conn, answer); err != nil {
			return err
		}
	} else {
		n, err := conn.Read(answer)
		if err != nil {
			return err
		}
		answer = answer[:n]
	}
	if len(answer) < 12 || !bytes.Equal(answer[:2], []byte("\x36\x37")) || answer[2]&0x80 == 0 {
		return fmt.Errorf("%x is no answer to the question", answer)
	}
	return nil
}

func serviceAddressControl(t *testing.T) *testcontrol.Server {
	t.Helper()
	control := &testcontrol.Server{DERPMap: multiOrgDERP(t), Logf: logger.Discard}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)
	return control
}

func waitForAttribute(t *testing.T, ctx context.Context, srv *tsnet.Server, attribute tailcfg.NodeCapability) {
	t.Helper()
	client, err := srv.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	for {
		status, err := client.StatusWithoutPeers(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if status.Self.HasCap(attribute) {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// machine is a network stack that stands for the machine a node is on.
type machine struct {
	stack     *stack.Stack
	addresses []netip.Addr
	send      func(context.Context, []byte)
	pong      chan netip.Addr // who answered a ping
}

// machineBehind is a machine that holds the node's addresses and sends
// everything to its TUN, until ctx is over.
func machineBehind(t *testing.T, ctx context.Context, dev *tuntest.ChannelTUN, addresses []netip.Addr) *machine {
	t.Helper()
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, ipv6.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	t.Cleanup(s.Destroy)
	link := channel.New(256, 1280, "")
	if err := s.CreateNIC(1, link); err != nil {
		t.Fatal(err)
	}
	for _, address := range addresses {
		if err := s.AddProtocolAddress(1, tcpip.ProtocolAddress{
			Protocol:          protocolOf(address),
			AddressWithPrefix: tcpip.AddrFromSlice(address.AsSlice()).WithPrefix(),
		}, stack.AddressProperties{}); err != nil {
			t.Fatal(err)
		}
	}
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}, {Destination: header.IPv6EmptySubnet, NIC: 1}})
	m := &machine{stack: s, addresses: addresses, pong: make(chan netip.Addr, 16), send: func(ctx context.Context, raw []byte) {
		select {
		case dev.Outbound <- raw:
		case <-ctx.Done():
		}
	}}
	go func() {
		for {
			out := link.ReadContext(ctx)
			if out == nil {
				return
			}
			view := out.ToView()
			raw := bytes.Clone(view.AsSlice())
			view.Release()
			out.DecRef()
			m.send(ctx, raw)
		}
	}()
	go func() {
		for {
			select {
			case raw := <-dev.Inbound:
				var p packet.Parsed
				p.Decode(raw)
				if p.IsEchoResponse() {
					select {
					case m.pong <- p.Src.Addr():
					default:
					}
				}
				in := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(raw)})
				link.InjectInbound(protocolOf(p.Src.Addr()), in)
				in.DecRef()
			case <-ctx.Done():
				return
			}
		}
	}()
	return m
}

func protocolOf(address netip.Addr) tcpip.NetworkProtocolNumber {
	if address.Is4() {
		return ipv4.ProtocolNumber
	}
	return ipv6.ProtocolNumber
}

func (m *machine) dial(ctx context.Context, network string, to netip.AddrPort) (net.Conn, error) {
	remote := tcpip.FullAddress{Addr: tcpip.AddrFromSlice(to.Addr().AsSlice()), Port: to.Port()}
	if network == "udp" {
		return gonet.DialUDP(m.stack, nil, &remote, protocolOf(to.Addr()))
	}
	return gonet.DialContextTCP(ctx, m.stack, remote, protocolOf(to.Addr()))
}

// ping sends one echo request to the address, and wants the answer.
func (m *machine) ping(t *testing.T, ctx context.Context, to netip.Addr) {
	t.Helper()
	for _, from := range m.addresses {
		if from.Is4() != to.Is4() {
			continue
		}
		var request []byte
		if to.Is4() {
			request = packet.Generate(&packet.ICMP4Header{
				IP4Header: packet.IP4Header{IPProto: ipproto.ICMPv4, Src: from, Dst: to}, Type: packet.ICMP4EchoRequest,
			}, make([]byte, 8))
		} else {
			request = packet.Generate(&packet.ICMP6Header{
				IP6Header: packet.IP6Header{IPProto: ipproto.ICMPv6, Src: from, Dst: to}, Type: packet.ICMP6EchoRequest,
			}, make([]byte, 8))
		}
		m.send(ctx, request)
		select {
		case answered := <-m.pong:
			if answered != to {
				t.Errorf("a ping of %v was answered by %v", to, answered)
			}
		case <-time.After(5 * time.Second):
			t.Errorf("a ping of %v was not answered", to)
		}
		return
	}
	t.Errorf("the machine holds no address to ping %v from", to)
}
