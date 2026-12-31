package egress

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

// A program has ten seconds from connecting to finish its request. One that has
// not is closed then, however it spent them, and is answered nothing. It has had
// nothing at the relay.
func TestAProgramHasTenSecondsToFinishItsRequest(t *testing.T) {
	for name, says := range map[string]string{
		"it says nothing":              "",
		"it stops short of the end":    strings.TrimSuffix(asks, "\r\n"),
		"it says a little each second": "CONNECT " + strings.Repeat("a", 100),
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				proxy := &Preflight{DialRelay: func(context.Context) (net.Conn, error) {
					t.Error("the relay was dialled for a request that is not whole")
					return nil, errors.New("no relay")
				}}
				program, here := net.Pipe()
				defer program.Close()
				began := time.Now()
				_ = program.SetReadDeadline(began.Add(time.Minute))
				go proxy.handle(here)
				written := make(chan struct{})
				go func() {
					defer close(written)
					for _, b := range []byte(says) {
						if _, err := program.Write([]byte{b}); err != nil {
							return
						}
						if strings.HasPrefix(says, "CONNECT a") {
							time.Sleep(time.Second)
						}
					}
				}()
				said, err := io.ReadAll(program)
				if len(said) > 0 || err != nil {
					t.Errorf("the program read %q, %v, want the end of the stream alone", said, err)
				}
				if took := time.Since(began); took != 10*time.Second {
					t.Errorf("the program was closed after %s, want 10s", took)
				}
				program.Close()
				<-written
				synctest.Wait()
				if len(proxy.open) > 0 || proxy.carried {
					t.Error("a program whose request is not whole was counted as having a connection to the relay")
				}
			})
		})
	}
}

// A program whose request cannot be read reads the end of the stream, and no
// answer. It is not reset.
func TestAProgramWithNoRequestReadsTheEndOfTheStream(t *testing.T) {
	_, dial := behind(t, func(context.Context) (net.Conn, error) { return nil, errors.New("no relay") })
	program := dial()
	say(t, program, "this is no request\r\n\r\n")
	if got, err := heard(t, program); got != "" || err != nil {
		t.Errorf("the program read %q, %v, want the end of the stream alone", got, err)
	}
}

// asksRelay has a program say something to a proxy, and answers the request the
// relay reads for it, with the program told that it has its tunnel.
func asksRelay(t *testing.T, says func(program net.Conn)) (req *http.Request, program net.Conn, relay io.ReadWriter) {
	t.Helper()
	there, dialled := net.Pipe()
	proxy := &Preflight{DialRelay: func(context.Context) (net.Conn, error) { return dialled, nil }}
	program, here := net.Pipe()
	t.Cleanup(func() { program.Close(); there.Close() })
	go proxy.handle(here)
	go says(program)

	_ = there.SetReadDeadline(time.Now().Add(time.Minute))
	br := bufio.NewReader(there)
	req, err := http.ReadRequest(br)
	if err != nil {
		t.Fatalf("the relay read no request: %v", err)
	}
	_ = there.SetReadDeadline(time.Time{})
	go writeStatus(there, http.StatusOK, "")
	if got := answer(program); !strings.Contains(got, " 200 ") {
		t.Fatalf("the program was answered %q, want 200", got)
	}
	return req, program, struct {
		io.Reader
		io.Writer
	}{br, there}
}

// The ten seconds are for the request alone. One that is whole just inside them
// has its tunnel, which may be quiet for as long as it likes.
func TestATunnelIsNotHeldToTheTimeOfItsRequest(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		_, program, relay := asksRelay(t, func(program net.Conn) {
			_, _ = io.WriteString(program, asks[:len("CONNECT ")])
			time.Sleep(10*time.Second - time.Millisecond)
			_, _ = io.WriteString(program, asks[len("CONNECT "):])
		})
		for range 2 {
			time.Sleep(time.Hour)
			for to, way := range map[string]struct {
				from io.Writer
				to   io.Reader
			}{"the relay": {program, relay}, "the program": {relay, program}} {
				go io.WriteString(way.from, "later")
				got := make([]byte, len("later"))
				if _, err := io.ReadFull(way.to, got); err != nil || string(got) != "later" {
					t.Errorf("after an hour %s read %q, %v, want what was said to it", to, got, err)
				}
			}
		}
	})
}

// A request is whole at the end of its header, whatever that says of a body, and
// the relay is told of none.
func TestTheRelayIsToldOfNoBody(t *testing.T) {
	for name, header := range bodies {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				req, _, _ := asksRelay(t, func(program net.Conn) {
					_, _ = io.WriteString(program, strings.TrimSuffix(asks, "\r\n")+header+"\r\n")
				})
				if req.ContentLength != 0 || len(req.TransferEncoding) > 0 || len(req.Trailer) > 0 {
					t.Errorf("the relay was told of a body: %d bytes, %q, %v", req.ContentLength, req.TransferEncoding, req.Trailer)
				}
			})
		})
	}
}

// bodies are headers that say a body follows.
var bodies = map[string]string{
	"a length":  "Content-Length: 1000\r\n",
	"in chunks": "Transfer-Encoding: chunked\r\nTrailer: X-Sum\r\n",
}

// What follows the header of a request is the tunnel's, whatever the header says
// of a body: the host reads it as it was said, once.
func TestWhatFollowsTheHeaderReachesTheHostAsItWasSaid(t *testing.T) {
	const said = "5\r\nhello\r\n0\r\n\r\n"
	for name, header := range bodies {
		for when, early := range map[string]bool{"with the header": true, "later": false} {
			t.Run(name+", "+when, func(t *testing.T) {
				e := newExit(t, 1, 1)
				_, dial := behind(t, func(context.Context) (net.Conn, error) { return e.dial(clientAt(0)), nil })
				program := dial()
				request := strings.TrimSuffix(asks, "\r\n") + header + "\r\n"
				if early {
					request += said
				}
				say(t, program, request)
				if got := answer(program); !strings.Contains(got, " 200 ") {
					t.Fatalf("the program was answered %q, want 200", got)
				}
				if !early {
					say(t, program, said)
				}
				_ = program.CloseWrite()
				if got, err := heard(t, <-e.hosts); got != said || err != nil {
					t.Errorf("the host read %q, %v, want %q and the end of the stream", got, err, said)
				}
			})
		}
	}
}

// A program that is still sending its request holds up no drain. The relay is
// asked by the drain alone. A program that finishes its request afterwards is
// told that it gets no tunnel, and one that does not is closed at its ten
// seconds.
func TestADrainDoesNotWaitForARequest(t *testing.T) {
	for name, finishes := range map[string]bool{"it finishes": true, "it does not": false} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				dials := 0
				proxy := &Preflight{DialRelay: func(context.Context) (net.Conn, error) {
					dials++
					conn, relay := net.Pipe()
					return conn, relay.Close()
				}}
				// It has carried something, so the drain asks the relay.
				proxy.end(proxy.begin())
				program, here := net.Pipe()
				defer program.Close()
				began := time.Now()
				_ = program.SetReadDeadline(began.Add(time.Minute))
				go proxy.handle(here)
				say(t, program, asks[:len("CONNECT ")])

				proxy.Drain(5 * time.Second)
				if took := time.Since(began); took != 0 {
					t.Errorf("the drain took %s, want no wait", took)
				}
				want, after := "", 10*time.Second
				if finishes {
					say(t, program, asks[len("CONNECT "):])
					want, after = "HTTP/1.1 502 Bad Gateway\r\nX-Egress-Reason: this node is stopping\r\n\r\n", 0
				}
				got, err := io.ReadAll(program)
				if string(got) != want || err != nil {
					t.Errorf("the program read %q, %v, want %q", got, err, want)
				}
				if took := time.Since(began); took != after {
					t.Errorf("the program was closed after %s, want %s", took, after)
				}
				if dials != 1 {
					t.Errorf("the relay was dialled %d times, want once, by the drain", dials)
				}
			})
		})
	}
}
