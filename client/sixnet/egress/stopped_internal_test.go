package egress

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/listening/listeningtest"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/internal/undelivered/undeliveredtest"
)

// A proxy that is stopped resets each connection it carried, at both ends.
// Before that it says where it can accept nobody. It does not wait for a program
// that is still sending its request, and that one gets no tunnel.
func TestAProxyThatIsStoppedHasResetWhatItCarried(t *testing.T) {
	const own, gateway, tunnels = "fd06:6e7:0:1::a", "fd06:6e7:0:1::1", 20
	ctx, stop := context.WithTimeout(t.Context(), 60*time.Second)
	defer stop()
	node := tsnodetest.GatewayNode(t, ctx, []string{own}, []string{gateway})

	// The relay is on the node's own address: it lets every request through
	// and says nothing after.
	relay, err := node.Listen(netip.MustParseAddr(own), 3128)
	if err != nil {
		t.Fatal(err)
	}
	carried := make(chan net.Conn, tunnels)
	go func() {
		for {
			conn, err := relay.Accept()
			if err != nil {
				return
			}
			if _, err := http.ReadRequest(bufio.NewReader(conn)); err == nil {
				_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\n\r\n")
			}
			carried <- conn
		}
	}()

	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path != config.Path:
			w.WriteHeader(http.StatusNoContent)
		case r.URL.Query().Get("since") == "1":
			<-r.Context().Done()
		default:
			_ = json.NewEncoder(w).Encode(&config.Document{
				RendererVersion: config.RendererVersion, Revision: 1,
				Gateway: config.Gateway{Address: gateway, Port: 443},
				Grants:  []tsnode.ConfigGrant{{Org: "acme", Address: own}},
				Egress:  &config.Egress{Org: "acme", Via: own, Port: 3128},
			})
		}
	}))
	defer control.Close()
	defer control.CloseClientConnections()

	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{
		NodeID: "node", NodeCredential: "credential", LastRevision: state.NoRevision,
		GatewayAddr: gateway, GatewayPort: 443,
	}); err != nil {
		t.Fatal(err)
	}
	join, way := joinOverlay, reach
	t.Cleanup(func() { joinOverlay, reach = join, way })
	joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		return node, []netip.Addr{netip.MustParseAddr(own)}, nil
	}
	reach = func(context.Context, enroll.Env, *state.Store, *tsnode.Node, []netip.Addr) (state.Node, string, *enroll.Hop, error) {
		stored, err := store.LoadNode()
		if err != nil {
			return state.Node{}, "", nil, err
		}
		dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, control.Listener.Addr().String())
		}
		base, hop, err := enroll.NewHop(netip.MustParseAddrPort("["+gateway+"]:443"), "", true, dial, netip.Addr{})
		return stored, base, hop, err
	}

	var said atomic.Bool // that a program could not be accepted
	listening, ended := make(chan string, 1), make(chan error, 1)
	go func() {
		ended <- RunProxy(ctx, ProxyOptions{
			Env:        Env{StateDir: store.Dir, Hostname: "box", GatewayAddr: netip.MustParseAddrPort("[" + gateway + "]:443")},
			ListenAddr: "127.0.0.1:0",
			OnListen:   func(address string) { listening <- address },
			Log: func(format string, args ...any) {
				if strings.HasPrefix(fmt.Sprintf(format, args...), "proxy: could not accept a connection, and is trying again: ") {
					said.Store(true)
				}
			},
		})
	}()
	var address string
	select {
	case address = <-listening:
	case err := <-ended:
		t.Fatalf("the proxy ended with %v before it listened", err)
	}
	undeliveredtest.OnePath(t, address)
	listeningtest.Later(t, address, said.Load).Close()

	const request = "CONNECT h.test:443 HTTP/1.1\r\nHost: h.test:443\r\n\r\n"
	var unfinished net.Conn
	ends := map[net.Conn]string{}
	for n := range tunnels {
		if n == tunnels-1 {
			// The tunnel after it says that it has been accepted.
			var err error
			if unfinished, err = net.Dial("tcp", address); err != nil {
				t.Fatal(err)
			}
			defer unfinished.Close()
			_, _ = io.WriteString(unfinished, request[:len("CONNECT ")])
		}
		program, err := net.Dial("tcp", address)
		if err != nil {
			t.Fatal(err)
		}
		defer program.Close()
		_ = program.SetDeadline(time.Now().Add(20 * time.Second))
		_, _ = io.WriteString(program, request)
		// Read to the end of the head and no further.
		answer := make([]byte, len("HTTP/1.1 200 OK\r\n\r\n"))
		if _, err := io.ReadFull(program, answer); err != nil {
			t.Fatalf("a program was answered %q, %v", answer, err)
		}
		ends[program], ends[<-carried] = "program", "relay"
	}

	stop()
	if err := <-ended; err != nil && !errors.Is(err, context.Canceled) {
		t.Fatalf("the proxy ended with %v", err)
	}
	// The relay's node was asked once more, which says that it has heard.
	select {
	case last := <-carried:
		_ = last.Close()
	case <-time.After(5 * time.Second):
		t.Error("the proxy ended, and had not asked the relay's node once more")
	}
	for conn, who := range ends {
		_ = conn.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
		_, err := conn.Read(make([]byte, 1))
		if err == nil || errors.Is(err, io.EOF) || errors.Is(err, os.ErrDeadlineExceeded) {
			t.Errorf("once the proxy had ended, a %s's connection read %v, want a reset", who, err)
		}
	}
	// The proxy did not wait for it: it is open still, and finishes its request.
	_ = unfinished.SetDeadline(time.Now().Add(20 * time.Second))
	_, _ = io.WriteString(unfinished, request[len("CONNECT "):])
	if got, err := io.ReadAll(unfinished); err != nil || !strings.Contains(string(got), " 502 ") || !strings.Contains(string(got), "this node is stopping") {
		t.Errorf("a program that finished its request once the proxy had ended was answered %q, %v, want 502 and that the node is stopping", got, err)
	}
}
