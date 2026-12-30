package tsnode_test

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A connection a node's listener accepted can be closed with a reset, as one it
// dialled can, and its reads say the end of the stream only where the far end
// ended its side. Over a real engine, which is what hands the listener its
// connections; and with the node's record of open connections and without it.
func TestAConnectionANodeAcceptedIsResetAndSaysHowItEnded(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	node, _ := tsnodetest.RuledNode(t, ctx, []string{ownFirst, ownSecond})
	defer node.Close()
	first, second := netip.MustParseAddr(ownFirst), netip.MustParseAddr(ownSecond)
	node.SetGrants([]tsnode.Grant{{Org: "first", Address: first}, {Org: "second", Address: second}})

	type ends interface {
		net.Conn
		CloseWrite() error
		Reset() error
	}
	port := uint16(9310)
	connected := func(t *testing.T) (dialled, accepted ends) {
		t.Helper()
		port++
		ln, err := node.Listen(first, port)
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()
		got := make(chan net.Conn, 1)
		go func() {
			if conn, err := ln.Accept(); err == nil {
				got <- conn
			}
		}()
		near, err := node.DialBound(ctx, second, netip.AddrPortFrom(first, port))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { near.Close() })
		select {
		case conn := <-got:
			t.Cleanup(func() { conn.Close() })
			far, ok := conn.(ends)
			if !ok {
				t.Fatalf("the accepted connection, a %T, cannot be reset or cannot end one side", conn)
			}
			return near.(ends), far
		case <-time.After(10 * time.Second):
			t.Fatal("the listener accepted nothing")
		}
		return nil, nil
	}
	reads := func(conn net.Conn) error {
		_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
		_, err := conn.Read(make([]byte, 1))
		return err
	}

	all := func(t *testing.T) {
		t.Run("it is reset", func(t *testing.T) {
			dialled, accepted := connected(t)
			if err := accepted.Reset(); err != nil {
				t.Fatal(err)
			}
			if err := reads(dialled); err == nil || errors.Is(err, io.EOF) || isTimeout(err) {
				t.Errorf("the far end of an accepted connection that was reset read %v, want a reset", err)
			}
		})
		t.Run("its far end resets it, and a write is told first", func(t *testing.T) {
			dialled, accepted := connected(t)
			if err := dialled.Reset(); err != nil {
				t.Fatal(err)
			}
			for until := time.Now().Add(10 * time.Second); ; time.Sleep(time.Millisecond) {
				if _, err := accepted.Write([]byte(".")); err != nil {
					break
				}
				if time.Now().After(until) {
					t.Fatal("a write on a connection that was reset does not fail")
				}
			}
			for range 2 {
				if err := reads(accepted); !errors.Is(err, syscall.ECONNRESET) {
					t.Errorf("an accepted connection that its far end reset read %v, want %v", err, syscall.ECONNRESET)
				}
			}
		})
		t.Run("its far end ends its side", func(t *testing.T) {
			dialled, accepted := connected(t)
			if err := dialled.CloseWrite(); err != nil {
				t.Fatal(err)
			}
			if err := reads(accepted); !errors.Is(err, io.EOF) {
				t.Errorf("an accepted connection whose far end ended its side read %v, want the end of the stream", err)
			}
		})
	}
	t.Run("without the record", all)
	node.HoldToRules(tsnode.Options{Logf: t.Logf})
	t.Run("with the record", all)
}

func isTimeout(err error) bool {
	var timeout net.Error
	return errors.As(err, &timeout) && timeout.Timeout()
}
