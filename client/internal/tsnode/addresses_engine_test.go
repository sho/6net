package tsnode_test

import (
	"context"
	"net"
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A listener of a node hands on no connection that is over already, and each
// that it does hand on has the addresses it had then for as long as anybody
// asks. Over a real engine, and for each way there is to listen.
func TestANodesListenerHandsOnOnlyConnectionsWithTheirAddresses(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	node, _ := tsnodetest.RuledNode(t, ctx, []string{ownFirst, ownSecond})
	defer node.Close()
	first, second := netip.MustParseAddr(ownFirst), netip.MustParseAddr(ownSecond)
	node.SetGrants([]tsnode.Grant{{Org: "first", Address: first}, {Org: "second", Address: second}})

	for name, listen := range map[string]func(port uint16) (net.Listener, error){
		"one address": func(port uint16) (net.Listener, error) { return node.Listen(first, port) },
		"each address": func(port uint16) (net.Listener, error) {
			opened, err := node.ListenAll([]netip.Addr{first}, port)
			return opened[first], err
		},
	} {
		t.Run(name, func(t *testing.T) {
			port := uint16(enginePort.Add(1))
			ln, err := listen(port)
			if err != nil {
				t.Fatal(err)
			}
			defer ln.Close()
			dial := func() ends {
				t.Helper()
				conn, err := node.DialBound(ctx, second, netip.AddrPortFrom(first, port))
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { conn.Close() })
				return conn.(ends)
			}

			// Each is reset before anybody accepts, and is still handed to the
			// listener by the engine.
			for range 20 {
				if err := dial().Reset(); err != nil {
					t.Fatal(err)
				}
			}
			time.Sleep(50 * time.Millisecond)

			type accepted struct {
				net.Conn
				far net.Addr
			}
			var mu sync.Mutex
			var all []accepted
			spoke := make(chan net.Conn, 1)
			go func() {
				for {
					conn, err := ln.Accept()
					if err != nil {
						return
					}
					mu.Lock()
					all = append(all, accepted{conn, conn.RemoteAddr()})
					mu.Unlock()
					go func() {
						_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
						if n, _ := conn.Read(make([]byte, 1)); n == 1 {
							spoke <- conn
						}
					}()
				}
			}()
			time.Sleep(50 * time.Millisecond)

			near := dial()
			if _, err := near.Write([]byte(".")); err != nil {
				t.Fatal(err)
			}
			var far net.Conn
			select {
			case far = <-spoke:
			case <-time.After(10 * time.Second):
				t.Fatal("the connection that is open was not handed on")
			}
			defer far.Close()

			mu.Lock()
			for _, conn := range all {
				if conn.far == nil {
					t.Errorf("of %d connections handed on, one had no far address", len(all))
					break
				}
			}
			mu.Unlock()

			here, there := netip.AddrPortFrom(first, port).String(), near.LocalAddr().String()
			says := func(when string) {
				t.Helper()
				for _, c := range []struct {
					who      string
					conn     net.Conn
					from, to string
				}{{"accepted", far, here, there}, {"dialled", near, there, here}} {
					local, remote := c.conn.LocalAddr(), c.conn.RemoteAddr()
					if local == nil || remote == nil || local.String() != c.from || remote.String() != c.to {
						t.Errorf("%s, the %s connection says it is from %v to %v, want %s and %s", when, c.who, local, remote, c.from, c.to)
					}
				}
			}
			says("while it is open")
			if err := near.Reset(); err != nil {
				t.Fatal(err)
			}
			_ = far.SetReadDeadline(time.Now().Add(10 * time.Second))
			if _, err := far.Read(make([]byte, 1)); err == nil || isTimeout(err) {
				t.Fatalf("a connection that was reset read %v", err)
			}
			says("once it is reset")
			_ = far.Close()
			says("once it is closed")
		})
	}
}
