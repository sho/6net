package carry

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// long is a limit that no test waits for, and patient is nothing but those.
const long = time.Minute

// noRoom is more than there is room for between two sides that do not read: a
// kernel gives each end of a connection a few megabytes, and there are four.
const noRoom = 48 << 20

var patient = limits{linger: long, silence: long}

// pair is two ends of one TCP connection over loopback.
func pair(t *testing.T) (far, here *net.TCPConn) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	other, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close(); other.Close() })
	return conn.(*net.TCPConn), other.(*net.TCPConn)
}

// carried is what Both copies between: the program's and the peer's own ends,
// and the ends it holds.
type carried struct {
	t             *testing.T
	program, peer *net.TCPConn
	here, there   *net.TCPConn
	stop          context.CancelFunc
	done          chan struct{}

	toProgram, toPeer int64
}

func carries(t *testing.T, most limits) *carried {
	t.Helper()
	ctx, stop := context.WithCancel(t.Context())
	c := &carried{t: t, stop: stop, done: make(chan struct{})}
	c.program, c.here = pair(t)
	c.peer, c.there = pair(t)
	go func() {
		defer close(c.done)
		c.toProgram, c.toPeer = both(ctx, c.here, c.there, nil, most)
	}()
	return c
}

// over fails the test unless the carrying is over soon.
func (c *carried) over() {
	c.t.Helper()
	select {
	case <-c.done:
	case <-time.After(10 * time.Second):
		c.t.Fatal("the two connections are still carried")
	}
}

func says(t *testing.T, conn net.Conn, what string) {
	t.Helper()
	if _, err := io.WriteString(conn, what); err != nil {
		t.Fatalf("saying %q: %v", what, err)
	}
}

func hears(t *testing.T, conn net.Conn, what string) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	got := make([]byte, len(what))
	if _, err := io.ReadFull(conn, got); err != nil || string(got) != what {
		t.Fatalf("heard %q, %v, want %q", got, err, what)
	}
}

func finishes(t *testing.T, conn *net.TCPConn) {
	t.Helper()
	if err := conn.CloseWrite(); err != nil {
		t.Fatal(err)
	}
}

// breaks closes conn with a reset, as a system does for a program that hangs up
// with something unread.
func breaks(t *testing.T, conn *net.TCPConn) {
	t.Helper()
	if err := conn.SetLinger(0); err != nil {
		t.Fatal(err)
	}
	_ = conn.Close()
}

// rest is all there still is to read on conn, and what the reading ended with:
// nil is the end of the stream.
func rest(t *testing.T, conn net.Conn) (string, error) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
	got, err := io.ReadAll(conn)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("nothing ended the stream after %d bytes", len(got))
	}
	return string(got), err
}

func isCut(t *testing.T, who string, conn net.Conn) {
	t.Helper()
	if got, err := rest(t, conn); err == nil || got != "" {
		t.Errorf("the %s read %q and then %v (nil is the end of the stream), want an error and no more", who, got, err)
	}
}

func isEnded(t *testing.T, who string, conn net.Conn, want string) {
	t.Helper()
	if got, err := rest(t, conn); err != nil || got != want {
		t.Errorf("the %s read %d bytes and then %v, want all %d and the end of the stream", who, len(got), err, len(want))
	}
}

// sides runs a test with the program as the first side and the peer as the
// other, and the other way about.
func sides(t *testing.T, test func(t *testing.T, c *carried, first, other *net.TCPConn, name string)) {
	t.Helper()
	t.Run("the program", func(t *testing.T) {
		c := carries(t, patient)
		test(t, c, c.program, c.peer, "peer")
	})
	t.Run("the peer", func(t *testing.T) {
		c := carries(t, patient)
		test(t, c, c.peer, c.program, "program")
	})
}

// Where one side breaks the other reads an error after what it had been given,
// and not the end of the stream, and nothing is carried any more.
func TestASideWhoseOtherSideBreaksIsReset(t *testing.T) {
	for name, before := range map[string]func(t *testing.T, first, other *net.TCPConn){
		"having said nothing": func(*testing.T, *net.TCPConn, *net.TCPConn) {},
		"partway": func(t *testing.T, first, other *net.TCPConn) {
			says(t, first, "part")
			hears(t, other, "part")
		},
		"partway through an answer": func(t *testing.T, first, other *net.TCPConn) {
			says(t, other, "a request")
			finishes(t, other)
			isEnded(t, "first", first, "a request")
			says(t, first, "part")
			hears(t, other, "part")
		},
	} {
		t.Run(name, func(t *testing.T) {
			sides(t, func(t *testing.T, c *carried, first, other *net.TCPConn, who string) {
				before(t, first, other)
				breaks(t, first)
				isCut(t, who, other)
				c.over()
			})
		})
	}
}

// A side that ends its stream is not one that broke: the other side reads all
// of it and the end, and can still answer, and is answered no error after.
func TestASideThatHasFinishedIsStillAnswered(t *testing.T) {
	sides(t, func(t *testing.T, c *carried, first, other *net.TCPConn, who string) {
		says(t, first, "all of it")
		finishes(t, first)
		isEnded(t, who, other, "all of it")
		says(t, other, "the answer")
		finishes(t, other)
		isEnded(t, "first side", first, "the answer")
		c.over()
	})
}

// A side that breaks after its stream had ended leaves the other side what it
// has: all of it, and the end. The other side has not read it yet, and is still
// sending.
func TestASideThatBreaksAfterItsEndCutsNothing(t *testing.T) {
	sides(t, func(t *testing.T, c *carried, first, other *net.TCPConn, who string) {
		says(t, first, "all of it")
		finishes(t, first)
		arrives(t, other)
		breaks(t, first)
		if who == "program" {
			// The peer's break is met by what is written to it.
			for range 20 {
				if _, err := other.Write([]byte(".")); err != nil {
					break
				}
				time.Sleep(5 * time.Millisecond)
			}
			c.over()
			// What closes the program's connection is the ordinary close, and
			// its system can still answer what came after it with a reset. So
			// what is asked is that nothing it was given is missing.
			if got, _ := rest(t, other); got != "all of it" {
				t.Errorf("the program read %q, want all of it", got)
			}
			return
		}
		for range 20 {
			says(t, other, ".")
			time.Sleep(5 * time.Millisecond)
		}
		isEnded(t, who, other, "all of it")
		_ = other.Close()
		c.over()
	})
}

// arrives waits until something, and what is likely all of a few bytes, has
// come to conn, and leaves it there.
func arrives(t *testing.T, conn *net.TCPConn) {
	t.Helper()
	raw, err := conn.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	for until := time.Now().Add(10 * time.Second); time.Now().Before(until); time.Sleep(time.Millisecond) {
		got := 0
		if err := raw.Read(func(fd uintptr) bool {
			got, _, _ = syscall.Recvfrom(int(fd), make([]byte, 64), syscall.MSG_PEEK)
			return true
		}); err != nil {
			t.Fatal(err)
		}
		if got > 0 {
			time.Sleep(50 * time.Millisecond)
			return
		}
	}
	t.Fatal("nothing arrived")
}

// A program can refuse a request without reading all of it, answer, and hang
// up. The peer reads all of the answer and its end though it is still sending.
func TestAnAnswerIsWholeThoughItsProgramStoppedReading(t *testing.T) {
	c := carries(t, patient)
	stop := make(chan struct{})
	var sending sync.WaitGroup
	sending.Add(1)
	go func() {
		defer sending.Done()
		block := make([]byte, 8<<10)
		for {
			select {
			case <-stop:
				return
			default:
			}
			if _, err := c.peer.Write(block); err != nil {
				t.Errorf("the peer could not go on sending: %v", err)
				return
			}
			time.Sleep(time.Millisecond)
		}
	}()

	answer := strings.Repeat("too large. ", 1<<10)
	says(t, c.program, answer)
	finishes(t, c.program)
	// A program that hangs up with something unread loses what its system had
	// not delivered yet, so it waits a little first.
	time.Sleep(100 * time.Millisecond)
	_ = c.program.Close()

	isEnded(t, "peer", c.peer, answer)
	time.Sleep(50 * time.Millisecond)
	close(stop)
	sending.Wait()
	_ = c.peer.Close()
	c.over()
}

// A peer that is gone, after it had ended its side, does not leave its program
// saying the rest of its answer to nobody for ever.
func TestAProgramThatAnswersNobodyIsClosed(t *testing.T) {
	c := carries(t, patient)
	says(t, c.peer, "a request")
	finishes(t, c.peer)
	isEnded(t, "program", c.program, "a request")
	breaks(t, c.peer)

	block := make([]byte, 8<<10)
	for until := time.Now().Add(10 * time.Second); ; {
		_ = c.program.SetWriteDeadline(time.Now().Add(time.Second))
		if _, err := c.program.Write(block); err != nil && !errors.Is(err, os.ErrDeadlineExceeded) {
			break
		}
		if time.Now().After(until) {
			t.Fatal("the program goes on answering a peer that is gone")
		}
	}
	c.over()
}

// Nor is a program that reads nothing kept past the linger once its peer takes
// nothing: what it was given is a part, and it reads an error after it.
func TestAProgramThatReadsNothingIsClosedAfterItsPeerIsGone(t *testing.T) {
	program, here := pair(t)
	// The peer reads for ever and sends for ever, and takes nothing.
	there := &deaf{flood: true, gone: make(chan struct{})}
	done := make(chan struct{})
	go func() {
		defer close(done)
		both(t.Context(), here, there, nil, limits{linger: 300 * time.Millisecond, silence: long})
	}()
	says(t, program, "to nobody")
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("a program that reads nothing is still carried, and its peer takes nothing")
	}
	if _, err := rest(t, program); err == nil {
		t.Error("the program read the end of a stream that nobody ended")
	}
}

// deaf is a connection that takes nothing: every write fails with refuses. What
// reads of it say is a flood, or, once a write has failed, what it had still to
// say, a little at a time, and the end of the stream.
type deaf struct {
	net.Conn
	flood   bool
	still   string
	refuses error
	once    sync.Once
	wrote   sync.Once
	written chan struct{}
	gone    chan struct{}
}

func (d *deaf) Read(b []byte) (int, error) {
	select {
	case <-d.gone:
		return 0, net.ErrClosed
	default:
	}
	if d.flood {
		return len(b), nil
	}
	select {
	case <-d.written:
		if d.still == "" {
			return 0, io.EOF
		}
		time.Sleep(time.Millisecond)
		n := copy(b, d.still[:1])
		d.still = d.still[n:]
		return n, nil
	case <-d.gone:
		return 0, net.ErrClosed
	}
}

func (d *deaf) Write([]byte) (int, error) {
	if d.refuses == nil {
		return 0, errors.New("the peer is gone")
	}
	d.wrote.Do(func() { close(d.written) })
	return 0, &net.OpError{Op: "write", Net: "tcp", Err: os.NewSyscallError("write", d.refuses)}
}
func (d *deaf) Close() error                     { d.once.Do(func() { close(d.gone) }); return nil }
func (d *deaf) CloseWrite() error                { return nil }
func (d *deaf) SetWriteDeadline(time.Time) error { return nil }
func (d *deaf) SetReadDeadline(time.Time) error  { return nil }

// A system gives the error of a connection that broke to one call. Where that
// is a write, the read that then says the end of the stream is not believed,
// except where the write says that the end had come first. What it had said is
// delivered either way.
func TestAnEndReadAfterAWriteMetTheBreakIsNotPassedOn(t *testing.T) {
	for _, c := range []struct {
		refuses error
		ended   bool
	}{{syscall.ECONNRESET, false}, {syscall.ETIMEDOUT, false}, {syscall.EPIPE, true}} {
		t.Run(c.refuses.Error(), func(t *testing.T) {
			for range 50 {
				peer, there := pair(t)
				here := &deaf{refuses: c.refuses, still: "answer", written: make(chan struct{}), gone: make(chan struct{})}
				done := make(chan struct{})
				go func() { defer close(done); both(t.Context(), here, there, nil, patient) }()
				says(t, peer, "a request")
				hears(t, peer, "answer"[:5])
				if c.ended {
					isEnded(t, "peer", peer, "r")
				} else if got, err := rest(t, peer); err == nil {
					t.Errorf("the peer read %q and then the end of the stream, want an error", got)
				}
				_ = peer.Close()
				<-done
			}
		})
	}
}

// The end of one side's stream is passed on though a write to that side is
// waiting for room, and that write loses nothing by being asked.
func TestAnEndIsPassedOnWhileTheOtherDirectionWaitsForRoom(t *testing.T) {
	c := carries(t, patient)
	sent := bytes.Repeat([]byte("0123456789abcdef"), noRoom/16)
	wrote := make(chan error, 1)
	go func() {
		_, err := c.peer.Write(sent)
		_ = c.peer.CloseWrite()
		wrote <- err
	}()
	select {
	case err := <-wrote:
		t.Fatalf("the peer's %d bytes found room with nobody reading: %v", len(sent), err)
	case <-time.After(300 * time.Millisecond):
	}

	says(t, c.program, "no questions")
	finishes(t, c.program)
	isEnded(t, "peer", c.peer, "no questions")

	_ = c.program.SetReadDeadline(time.Now().Add(20 * time.Second))
	got, err := io.ReadAll(c.program)
	if err != nil || !bytes.Equal(got, sent) {
		t.Fatalf("the program read %d bytes and then %v, want the %d the peer sent, unchanged", len(got), err, len(sent))
	}
	if err := <-wrote; err != nil {
		t.Fatal(err)
	}
	c.over()
	if c.toProgram != int64(len(sent)) || c.toPeer != int64(len("no questions")) {
		t.Errorf("counted %d to the program and %d to the peer, want %d and %d", c.toProgram, c.toPeer, len(sent), len("no questions"))
	}
}

// A peer that goes on past the linger is cut off, and its program is not told
// that the peer had finished.
func TestThePeerThatGoesOnPastTheLingerDidNotEndItsStream(t *testing.T) {
	c := carries(t, limits{linger: 300 * time.Millisecond, silence: long})
	says(t, c.peer, "part")
	hears(t, c.program, "part")
	says(t, c.program, "all of it")
	finishes(t, c.program)
	isEnded(t, "peer", c.peer, "all of it")
	isCut(t, "program", c.program)
	c.over()
}

// Carrying that is stopped resets both sides, whatever they are doing: neither
// has ended its stream.
func TestStoppingResetsBoth(t *testing.T) {
	for name, before := range map[string]func(c *carried){
		"idle": func(*carried) {},
		"both ways full": func(c *carried) {
			pours(c.peer)
			pours(c.program)
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := carries(t, patient)
			says(t, c.peer, "one")
			hears(t, c.program, "one")
			before(c)
			c.stop()
			c.over()
			for who, conn := range map[string]net.Conn{"program": c.program, "peer": c.peer} {
				if got, err := rest(t, conn); err == nil {
					t.Errorf("the %s read %d bytes and the end of the stream, which nobody ended", who, len(got))
				}
			}
		})
	}
}

// A side whose stream had ended before the carrying was stopped has all of it,
// and the end.
func TestStoppingCutsNothingThatHadEnded(t *testing.T) {
	sides(t, func(t *testing.T, c *carried, first, other *net.TCPConn, who string) {
		says(t, first, "all of it")
		finishes(t, first)
		arrives(t, other)
		c.stop()
		c.over()
		isEnded(t, who, other, "all of it")
		isCut(t, "first side", first)
	})
}

// What the peer said before the carrying began comes first, and is counted.
func TestWhatWasSaidEarlyComesFirst(t *testing.T) {
	program, here := pair(t)
	peer, there := pair(t)
	done := make(chan int64, 1)
	go func() {
		n, _ := Both(t.Context(), here, there, []byte("early, "), long)
		done <- n
	}()
	says(t, peer, "and late")
	finishes(t, peer)
	isEnded(t, "program", program, "early, and late")
	_ = program.Close()
	if n := <-done; n != int64(len("early, and late")) {
		t.Errorf("counted %d bytes to the program, want %d", n, len("early, and late"))
	}
}

// A program behind a Unix socket: its own break and its own end are told apart
// as far as its system does, and a peer that breaks ends its connection, which
// a Unix socket can only say as an end.
func TestAProgramBehindAUnixSocketIsClosedWhenItsPeerBreaks(t *testing.T) {
	dir, err := os.MkdirTemp("", "carry")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	ln, err := net.Listen("unix", filepath.Join(dir, "s"))
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	here, err := net.Dial("unix", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	program, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer program.Close()

	peer, there := pair(t)
	done := make(chan struct{})
	go func() { defer close(done); both(t.Context(), here, there, nil, patient) }()
	says(t, peer, "part")
	hears(t, program, "part")
	breaks(t, peer)
	if got, _ := rest(t, program); got != "" {
		t.Errorf("the program read %q after its peer broke", got)
	}
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("the two connections are still carried")
	}
}
