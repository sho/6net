package egress

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/sho/6net/client/internal/listening/listeningtest"
)

// A relay that could accept nobody, because it could open no file, carries
// again when it can, and so does the loopback proxy.
func TestAnEndThatCouldNotAcceptCarriesLater(t *testing.T) {
	const cannot = "could not accept a connection, and is trying again: "
	t.Run("the relay", func(t *testing.T) {
		var said atomic.Bool
		e := newExit(t, 1, 1, func(r *Relay) {
			r.Log = func(format string, args ...any) {
				if strings.HasPrefix(fmt.Sprintf(format, args...), cannot) {
					said.Store(true)
				}
			}
		})
		client := listeningtest.Later(t, e.ln.Addr().String(), said.Load)
		e.peers.Store(netip.MustParseAddrPort(client.LocalAddr().String()).Port(), clientAt(0))
		say(t, client, asks)
		if got := answer(client); !strings.Contains(got, " 200 ") {
			t.Fatalf("the client was answered %q, want 200", got)
		}
	})
	t.Run("the loopback proxy", func(t *testing.T) {
		e := newExit(t, 1, 1)
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()
		var said atomic.Bool
		proxy := &Preflight{
			DialRelay: func(context.Context) (net.Conn, error) { return e.dial(clientAt(0)), nil },
			Log: func(format string, args ...any) {
				if strings.HasPrefix(fmt.Sprintf(format, args...), "proxy: "+cannot) {
					said.Store(true)
				}
			},
		}
		go proxy.Serve(ln)
		program := listeningtest.Later(t, ln.Addr().String(), said.Load)
		say(t, program, asks)
		if got := answer(program); !strings.Contains(got, " 200 ") {
			t.Fatalf("the program was answered %q, want 200", got)
		}
	})
}
