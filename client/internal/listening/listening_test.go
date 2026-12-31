package listening

import (
	"errors"
	"fmt"
	"net"
	"os"
	"slices"
	"syscall"
	"testing"
	"testing/synctest"
	"time"
)

// scripted answers each accept with what is next, and keeps when it was asked.
type scripted struct {
	net.Listener
	answers []error
	asked   []time.Time
}

func (l *scripted) Accept() (net.Conn, error) {
	l.asked = append(l.asked, time.Now())
	if len(l.answers) == 0 {
		return nil, net.ErrClosed
	}
	err := l.answers[0]
	l.answers = l.answers[1:]
	if err != nil {
		return nil, err
	}
	return &net.TCPConn{}, nil
}

// pauses is how long passed between one accept and the next.
func (l *scripted) pauses() (all []time.Duration) {
	for i := 1; i < len(l.asked); i++ {
		all = append(all, l.asked[i].Sub(l.asked[i-1]))
	}
	return all
}

// full is what an accept answers where no more files can be opened.
var full = &net.OpError{Op: "accept", Net: "tcp", Err: os.NewSyscallError("accept", syscall.EMFILE)}

func TestAnAcceptThatFailedIsMadeAgainAfterAPauseThatGrows(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		const ms = time.Millisecond
		ln := &scripted{answers: slices.Repeat([]error{full}, 10)}
		// A connection between two failures has the pause begin again.
		ln.answers = append(ln.answers, nil, full, full, nil)
		loop := Loop{Listener: ln}
		for range 2 {
			if conn, err := loop.Accept(); conn == nil || err != nil {
				t.Fatalf("it answered %v, %v, want a connection", conn, err)
			}
		}
		want := []time.Duration{5 * ms, 10 * ms, 20 * ms, 40 * ms, 80 * ms, 160 * ms, 320 * ms, 640 * ms, time.Second, time.Second,
			0, 5 * ms, 10 * ms}
		if got := ln.pauses(); !slices.Equal(got, want) {
			t.Errorf("it paused %v, want %v", got, want)
		}
	})
}

func TestALoopEndsWithItsListener(t *testing.T) {
	for name, end := range map[string]error{
		"closed":         &net.OpError{Op: "accept", Err: net.ErrClosed},
		"its time is up": &net.OpError{Op: "accept", Err: os.ErrDeadlineExceeded},
	} {
		t.Run(name, func(t *testing.T) {
			ln := &scripted{answers: []error{end, nil}}
			loop := Loop{Listener: ln, Log: func(format string, args ...any) { t.Errorf(format, args...) }}
			if conn, err := loop.Accept(); conn != nil || err != end || len(ln.asked) != 1 {
				t.Errorf("it answered %v, %v after %d accepts, want the listener's own answer to the first", conn, err, len(ln.asked))
			}
		})
	}
}

// A loop whose owner is done ends at the next failure, whatever the listener
// answers, and does not finish a pause.
func TestALoopEndsWhenItsOwnerIsDone(t *testing.T) {
	gone := errors.New("operation canceled")
	t.Run("before", func(t *testing.T) {
		done := make(chan struct{})
		close(done)
		ln := &scripted{answers: []error{gone, nil}}
		loop := Loop{Listener: ln, Done: done, Log: func(format string, args ...any) { t.Errorf(format, args...) }}
		if conn, err := loop.Accept(); conn != nil || err != gone || len(ln.asked) != 1 {
			t.Errorf("it answered %v, %v after %d accepts", conn, err, len(ln.asked))
		}
	})
	t.Run("in a pause", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			done, began := make(chan struct{}), time.Now()
			// Its ninth pause is a second long and begins after 1.275.
			time.AfterFunc(1500*time.Millisecond, func() { close(done) })
			loop := Loop{Listener: &scripted{answers: slices.Repeat([]error{gone}, 100)}, Done: done}
			if conn, err := loop.Accept(); conn != nil || err != gone {
				t.Errorf("it answered %v, %v", conn, err)
			}
			if took := time.Since(began); took != 1500*time.Millisecond {
				t.Errorf("it ended after %s, want 1.5s", took)
			}
		})
	})
}

// One line in ten seconds, though connections are accepted in between.
func TestALoopSaysOnceInTenSecondsThatItCannotAccept(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var lines []string
		ln := &scripted{answers: slices.Repeat([]error{full, full, nil}, 3)}
		loop := Loop{Listener: ln, Name: "here: ", Log: func(format string, args ...any) { lines = append(lines, fmt.Sprintf(format, args...)) }}
		for i, want := range []int{1, 1, 2} {
			if i == 2 {
				time.Sleep(10 * time.Second)
			}
			if _, err := loop.Accept(); err != nil {
				t.Fatal(err)
			}
			if len(lines) != want {
				t.Fatalf("after connection %d it had said %q, want %d line(s)", i+1, lines, want)
			}
		}
		if want := "here: could not accept a connection, and is trying again: accept tcp: accept: too many open files"; lines[0] != want {
			t.Errorf("it said %q, want %q", lines[0], want)
		}
	})
}
