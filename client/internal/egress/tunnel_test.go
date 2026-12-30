package egress

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"testing"
	"time"
)

// tunnel is one tunnel through a relay: the client's connection, positioned
// after the relay's answer, and the host's.
func tunnel(t *testing.T, linger time.Duration, early string) (relay *Relay, rec *closeRecorder, client, host *net.TCPConn) {
	t.Helper()
	hosts, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { hosts.Close() })
	relay, rec, ln := newTestRelay(t, `{"decision":"admit","fact_id":"t-1"}`)
	relay.Hygiene = func([]netip.Addr) error { return nil }
	relay.Linger = linger
	go relay.Serve(ln)

	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	_, port, _ := net.SplitHostPort(hosts.Addr().String())
	target := "localhost:" + port
	if _, err := io.WriteString(conn, "CONNECT "+target+" HTTP/1.1\r\nHost: "+target+"\r\n\r\n"+early); err != nil {
		t.Fatal(err)
	}
	accepted, err := hosts.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { accepted.Close() })

	// A byte at a time: what comes after the answer is the tunnel's.
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	answer := ""
	for one := make([]byte, 1); !strings.HasSuffix(answer, "\r\n\r\n"); answer += string(one) {
		if _, err := io.ReadFull(conn, one); err != nil {
			t.Fatalf("the relay's answer: %q, %v", answer, err)
		}
	}
	if !strings.Contains(answer, " 200 ") {
		t.Fatalf("the relay answered %q", answer)
	}
	return relay, rec, conn.(*net.TCPConn), accepted.(*net.TCPConn)
}

func say(t *testing.T, conn net.Conn, what string) {
	t.Helper()
	if _, err := io.WriteString(conn, what); err != nil {
		t.Fatal(err)
	}
}

// heard is all there is to read on conn, and what the reading ended with: nil
// is the end of the stream.
func heard(t *testing.T, conn net.Conn) (string, error) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	got, err := io.ReadAll(conn)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("nothing ended the stream after %q", got)
	}
	return string(got), err
}

// Either end of a tunnel can finish sending and still be answered, what the
// client said before it was answered comes first, and the report counts it all.
func TestAnEndOfATunnelCanFinishSendingAndStillBeAnswered(t *testing.T) {
	for name, clientFirst := range map[string]bool{"the client finishes first": true, "the host finishes first": false} {
		t.Run(name, func(t *testing.T) {
			relay, rec, client, host := tunnel(t, time.Minute, "early, ")
			fromClient := func() {
				say(t, client, "and late")
				if err := client.CloseWrite(); err != nil {
					t.Fatal(err)
				}
				if got, err := heard(t, host); err != nil || got != "early, and late" {
					t.Fatalf("the host heard %q, %v", got, err)
				}
			}
			fromHost := func() {
				say(t, host, "the answer")
				if err := host.CloseWrite(); err != nil {
					t.Fatal(err)
				}
				if got, err := heard(t, client); err != nil || got != "the answer" {
					t.Fatalf("the client heard %q, %v", got, err)
				}
			}
			if clientFirst {
				fromClient()
				fromHost()
			} else {
				fromHost()
				fromClient()
			}
			relay.WaitIdle()
			if body := rec.seen(); !strings.Contains(body, `"bytes_to_host":15`) || !strings.Contains(body, `"bytes_from_host":10`) {
				t.Errorf("the report says %s, want 15 bytes to the host and 10 from it", body)
			}
		})
	}
}

// Where one end of a tunnel breaks the other is reset.
func TestAnEndOfATunnelWhoseOtherEndBreaksIsReset(t *testing.T) {
	for name, hostBreaks := range map[string]bool{"the host breaks": true, "the client breaks": false} {
		t.Run(name, func(t *testing.T) {
			relay, _, client, host := tunnel(t, time.Minute, "")
			breaks, other := client, host
			if hostBreaks {
				breaks, other = host, client
			}
			say(t, breaks, "part")
			_ = other.SetReadDeadline(time.Now().Add(5 * time.Second))
			if _, err := io.ReadFull(other, make([]byte, 4)); err != nil {
				t.Fatal(err)
			}
			_ = breaks.SetLinger(0)
			_ = breaks.Close()
			if got, err := heard(t, other); err == nil || got != "" {
				t.Errorf("the other end heard %q and then %v (nil is the end of the stream), want a reset", got, err)
			}
			relay.WaitIdle()
		})
	}
}

// A client that says nothing and never closes has its tunnel only so long after
// the host has finished.
func TestAClientHasOnlySoLongOnceTheHostHasFinished(t *testing.T) {
	relay, _, client, host := tunnel(t, 300*time.Millisecond, "")
	began := time.Now()
	_ = host.CloseWrite()
	if got, err := heard(t, client); err != nil || got != "" {
		t.Fatalf("the client heard %q, %v, want the end of what the host sent", got, err)
	}
	relay.WaitIdle()
	if took := time.Since(began); took < 300*time.Millisecond || took > 5*time.Second {
		t.Errorf("the tunnel was closed %s after the host finished, want the linger of 300ms", took)
	}
}

// A relay that is shut ends a tunnel that is full both ways at once, resets both
// its ends, and reports it.
func TestARelayThatIsShutResetsItsTunnelsAndReportsThem(t *testing.T) {
	relay, rec, client, host := tunnel(t, time.Minute, "early")
	for _, conn := range []*net.TCPConn{client, host} {
		block := make([]byte, 64<<10)
		for full := false; !full; {
			_ = conn.SetWriteDeadline(time.Now().Add(200 * time.Millisecond))
			n, err := conn.Write(block)
			if err != nil && !errors.Is(err, os.ErrDeadlineExceeded) {
				t.Fatal(err)
			}
			full = err != nil && n == 0
		}
	}

	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := relay.Shutdown(ctx); err != nil {
		t.Fatalf("shutting the relay: %v", err)
	}
	if body := rec.seen(); !strings.Contains(body, `"bytes_to_host":`) {
		t.Errorf("the tunnel was not reported: %q", body)
	}
	for who, conn := range map[string]net.Conn{"client": client, "host": host} {
		if got, err := heard(t, conn); err == nil {
			t.Errorf("the %s heard %d bytes and the end of a stream that nobody ended", who, len(got))
		}
	}
}

// A tunnel is not among the connections a relay closes when it is shut: closed
// so, its client would read an end that the host never said.
func TestATunnelIsNotClosedByTheRelay(t *testing.T) {
	relay, _, client, host := tunnel(t, time.Minute, "")
	say(t, client, "through it")
	_ = host.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(host, make([]byte, len("through it"))); err != nil {
		t.Fatal(err)
	}
	relay.mu.Lock()
	defer relay.mu.Unlock()
	if n := len(relay.accepted); n != 0 {
		t.Errorf("the relay would close %d connections, and the tunnel is one", n)
	}
}
