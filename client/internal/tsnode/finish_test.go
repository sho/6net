package tsnode

import (
	"errors"
	"io"
	"net"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/link/loopback"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"

	"github.com/sho/6net/client/internal/version"
)

// finishLimit is the limit these tests give a far end that takes nothing. The
// stack looks at it when it next asks the far end for room, so it is over a
// few times that at the most.
const finishLimit = time.Second

// queuedOn is how many bytes the stack holds for the far end of near.
func queuedOn(t *testing.T, near *resettable) func() int {
	t.Helper()
	used := reflect.ValueOf(near.own).Elem().FieldByName("sndQueueInfo").FieldByName("SndBufUsed")
	if !used.IsValid() || !used.CanInt() {
		t.Fatal("gVisor's endpoint does not count its queue where this looks: the pinned library has moved")
	}
	return func() int {
		near.own.LockUser()
		defer near.own.UnlockUser()
		return int(used.Int())
	}
}

// fills writes to conn until it takes nothing for a while, and answers how
// much it took.
func fills(t *testing.T, conn net.Conn) int {
	t.Helper()
	took := 0
	for {
		_ = conn.SetWriteDeadline(time.Now().Add(200 * time.Millisecond))
		n, err := conn.Write(make([]byte, 64<<10))
		took += n
		if err != nil && n == 0 {
			_ = conn.SetWriteDeadline(time.Time{})
			return took
		}
	}
}

// finishing is near.Finish, and what it answers when it does.
func finishing(near *resettable, limit time.Duration) <-chan bool {
	done := make(chan bool, 1)
	go func() { done <- near.Finish(limit) }()
	return done
}

func finished(t *testing.T, done <-chan bool, within time.Duration, want bool) {
	t.Helper()
	select {
	case gaveUp := <-done:
		if gaveUp != want {
			t.Errorf("Finish answered %t to whether the far end was given up, want %t", gaveUp, want)
		}
	case <-time.After(within):
		t.Fatalf("the connection was not finished with in %s", within)
	}
}

// A far end that takes nothing for the limit is given up: nothing is queued
// for it any more, and when it reads again it reads what had reached it and
// an error, not the end of the stream.
func TestAFarEndThatTakesNothingIsGivenUpAndItsQueueWithIt(t *testing.T) {
	for _, name := range []string{"finished", "closed first", "closed meanwhile"} {
		t.Run(name, func(t *testing.T) {
			near, far := newInMemory(t).dial()
			queued := queuedOn(t, near)
			sent := fills(t, near)
			if queued() < 1<<20 {
				t.Fatalf("%d bytes are queued: the far end is not behind", queued())
			}

			switch name {
			case "finished":
				finished(t, finishing(near, finishLimit), 20*finishLimit, true)
			case "closed first":
				_ = near.Close()
				// Its place is not waited on once it was closed.
				finished(t, finishing(near, finishLimit), finishLimit/2, false)
			case "closed meanwhile":
				// Long enough that it is closed well before.
				done := finishing(near, 4*finishLimit)
				time.Sleep(2 * finishLook)
				_ = near.Close()
				finished(t, done, finishLimit, false)
			}
			for until := time.Now().Add(20 * finishLimit); queued() != 0; time.Sleep(10 * time.Millisecond) {
				if time.Now().After(until) {
					t.Fatalf("%d bytes are still queued", queued())
				}
			}

			_ = far.SetReadDeadline(time.Now().Add(10 * time.Second))
			got, err := io.Copy(io.Discard, far)
			if err == nil || !strings.Contains(err.Error(), "reset") {
				t.Errorf("the far end read %d of %d bytes and then %v, want a reset", got, sent, err)
			}
		})
	}
}

// withLittleRoom is a stack that holds little for the end that reads, so nearly
// all that is sent is waited for, and is taken in small steps.
func withLittleRoom(t *testing.T) *inMemory {
	t.Helper()
	m := newInMemory(t)
	room := tcpip.TCPReceiveBufferSizeRangeOption{Min: 4 << 10, Default: 64 << 10, Max: 64 << 10}
	if err := m.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &room); err != nil {
		t.Fatal(err)
	}
	// A connection that is accepted has the room its listener was made with.
	_ = m.listener.Close()
	m.listener = m.listen(servicePort)
	return m
}

// One that is only slow has all of it, though it needs many times the limit.
func TestAFarEndThatTakesSlowlyIsGivenAllOfIt(t *testing.T) {
	near, far := withLittleRoom(t).dial()
	sent := fills(t, near)
	const limit = 3 * finishLimit
	done, waited := make(chan bool, 1), make(chan time.Duration, 1)
	go func() {
		began := time.Now()
		done <- near.Finish(limit)
		waited <- time.Since(began)
	}()

	got := 0
	some := make([]byte, sent/16)
	for {
		time.Sleep(limit / 7)
		_ = far.SetReadDeadline(time.Now().Add(10 * time.Second))
		n, err := io.ReadFull(far, some)
		got += n
		if err == io.EOF || err == io.ErrUnexpectedEOF {
			break
		}
		if err != nil {
			t.Fatalf("the far end read %d of %d bytes and then %v", got, sent, err)
		}
	}
	if got != sent {
		t.Errorf("the far end read %d bytes and the end of the stream, want %d", got, sent)
	}
	finished(t, done, 5*time.Second, false)
	if waited := <-waited; waited < limit {
		t.Errorf("it was waited for %s, so this did not show a far end that needs more than the limit of %s", waited, limit)
	}
}

// Nor is one cut that goes on taking over a link that loses some of what is
// sent. gVisor's own limit would: it goes on counting while anything is on its
// way to the far end.
func TestAFarEndThatTakesOverALinkThatLosesIsGivenAllOfIt(t *testing.T) {
	m := newInMemoryOver(t, &losing{LinkEndpoint: loopback.New(), small: true})
	// As a node's stack has them.
	sack, recovery := tcpip.TCPSACKEnabled(true), tcpip.TCPRecovery(0)
	for _, option := range []tcpip.SettableTransportProtocolOption{&sack, &recovery} {
		if err := m.stack.SetTransportProtocolOption(tcp.ProtocolNumber, option); err != nil {
			t.Fatal(err)
		}
	}
	near, far := m.dial()
	queued := queuedOn(t, near)
	m.link.every.Store(3)
	sent := 512 << 10
	_ = near.SetWriteDeadline(time.Now().Add(10 * time.Second))
	if n, err := near.Write(make([]byte, sent)); err != nil {
		t.Fatalf("the stack took %d of %d bytes and then %v", n, sent, err)
	}
	type reading struct {
		got int64
		err error
	}
	reads := make(chan reading, 1)
	go func() {
		got, err := io.Copy(io.Discard, far)
		reads <- reading{got, err}
	}()

	done := finishing(near, finishLimit)
	for range 3 {
		before := queued()
		select {
		case <-done:
			t.Fatalf("the far end was given up while it was taking, with %d bytes queued for it", queued())
		case <-time.After(finishLimit):
		}
		if queued() == before {
			t.Fatalf("the far end took nothing in %s, so this does not show one that goes on taking", finishLimit)
		}
	}

	m.link.every.Store(0) // the link loses no more
	finished(t, done, 20*time.Second, false)
	if r := <-reads; r.got != int64(sent) || r.err != nil {
		t.Errorf("the far end read %d of %d bytes and then %v, want all of them and the end of the stream", r.got, sent, r.err)
	}
}

// What the far end says meanwhile does not cost it what is queued for it: a
// connection closed with something on it unread is reset by the stack.
func TestAFarEndThatIsStillTalkingIsGivenAllOfIt(t *testing.T) {
	near, far := newInMemory(t).dial()
	sent := fills(t, near)
	fills(t, far)
	done := finishing(near, 30*time.Second)
	go func() {
		for {
			if _, err := far.Write(make([]byte, 64<<10)); err != nil {
				return
			}
		}
	}()

	time.Sleep(300 * time.Millisecond)
	_ = far.SetReadDeadline(time.Now().Add(20 * time.Second))
	got, err := io.CopyN(io.Discard, far, int64(sent))
	if err != nil {
		t.Errorf("the far end read %d of %d bytes and then %v", got, sent, err)
	}
	// It has all there was, so it is not listened to for as long as it talks.
	finished(t, done, 5*time.Second, false)
}

// What the far end says is read, and does not fill the connection: a far end
// that has to say all it has before it reads anything would read nothing.
func TestWhatTheFarEndSaysIsThrownAway(t *testing.T) {
	near, far := newInMemory(t).dial()
	fills(t, near)
	unread := func() int {
		n, err := near.own.GetSockOptInt(tcpip.ReceiveQueueSizeOption)
		if err != nil {
			t.Fatal(err)
		}
		return n
	}
	until := func(what string, so func() bool) {
		t.Helper()
		for end := time.Now().Add(10 * time.Second); !so(); time.Sleep(time.Millisecond) {
			if time.Now().After(end) {
				t.Fatalf("never so: %s (%d bytes are unread)", what, unread())
			}
		}
	}
	const said = 16 << 10
	if _, err := far.Write(make([]byte, said)); err != nil {
		t.Fatal(err)
	}
	until("what the far end said has come", func() bool { return unread() == said })

	done := finishing(near, time.Minute)
	until("what the far end said is read", func() bool { return unread() == 0 })
	select {
	case <-done:
		t.Error("the far end, which has not taken all of it, was not waited for")
	default:
	}
	_ = near.Close()
	finished(t, done, 5*time.Second, false)
}

// Nothing is waited for where nothing is owed, or nobody is left to take it.
func TestNothingIsWaitedForWhereNothingIsOwed(t *testing.T) {
	const limit = time.Minute
	for name, c := range map[string]func(t *testing.T, near *resettable, far net.Conn){
		"the far end has all of it and says nothing": func(*testing.T, *resettable, net.Conn) {},
		"the far end has ended its side":             func(_ *testing.T, _ *resettable, far net.Conn) { _ = far.Close() },
		"the far end hung up with it unread": func(t *testing.T, near *resettable, far net.Conn) {
			fills(t, near)
			_ = far.Close()
		},
		"the connection was over before its endpoint was found": func(_ *testing.T, near *resettable, _ net.Conn) {
			near.own = nil
		},
		"the connection was reset": func(t *testing.T, near *resettable, _ net.Conn) {
			fills(t, near)
			_ = near.Reset()
		},
	} {
		t.Run(name, func(t *testing.T) {
			near, far := newInMemory(t).dial()
			open(t, near, far)
			c(t, near, far)
			finished(t, finishing(near, limit), 5*time.Second, false)
			if !near.closed.Load() {
				t.Error("the connection was finished with and is not closed")
			}
		})
	}
}

// A far end that is gone is given up as one that takes nothing.
func TestAFarEndThatIsGoneIsGivenUp(t *testing.T) {
	m := newInMemory(t)
	near, _ := m.dial()
	m.link.lost.Store(true)
	if _, err := near.Write([]byte("lost")); err != nil {
		t.Fatal(err)
	}
	finished(t, finishing(near, finishLimit), 20*finishLimit, true)
	if state := tcp.EndpointState(near.own.State()); state != tcp.StateError {
		t.Errorf("the connection is in %v, want it over", state)
	}
}

// The stack can give a far end up before the limit, where it has asked it often
// enough. That is one given up all the same.
func TestAFarEndThatTheStackGivesUpIsGivenUp(t *testing.T) {
	m := newInMemory(t)
	few := tcpip.TCPMaxRetriesOption(2)
	if err := m.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &few); err != nil {
		t.Fatal(err)
	}
	near, _ := m.dial()
	m.link.lost.Store(true)
	if _, err := near.Write([]byte("lost")); err != nil {
		t.Fatal(err)
	}
	finished(t, finishing(near, time.Minute), 30*time.Second, true)
}

// A connection the stack gave up while it was in use, and that whoever used it
// has closed, is over already: Finish did not give its far end up, and a lease
// whose service's host died is not said to be one whose service took nothing.
func TestAConnectionThatBrokeAndWasClosedIsNotGivenUpByFinish(t *testing.T) {
	m := newInMemory(t)
	few := tcpip.TCPMaxRetriesOption(2)
	if err := m.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &few); err != nil {
		t.Fatal(err)
	}
	near, _ := m.dial()
	m.link.lost.Store(true)
	if _, err := near.Write([]byte("lost")); err != nil {
		t.Fatal(err)
	}
	_ = near.SetReadDeadline(time.Now().Add(30 * time.Second))
	if _, err := near.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("the read of a connection whose far end is gone ended with %v, want the stack's giving it up", err)
	}
	_ = near.Close()
	finished(t, finishing(near, time.Minute), 5*time.Second, false)
}

// A connection closed for another reason while its far end is waited for is
// not waited for any more: its access was withdrawn, or the gateway stops.
func TestAConnectionThatIsClosedMeanwhileIsNotWaitedFor(t *testing.T) {
	for name, limit := range map[string]time.Duration{"a long limit": time.Minute, "no limit": 0} {
		t.Run(name, func(t *testing.T) {
			near, _ := newInMemory(t).dial()
			fills(t, near)
			done := finishing(near, limit)
			select {
			case <-done:
				t.Fatal("the far end, which has not taken all of it, was not waited for")
			case <-time.After(5 * finishLook):
			}
			_ = near.Close()
			finished(t, done, 5*time.Second, false)
		})
	}
}

// canFinish is a connection that keeps the limit it was finished with.
type canFinish struct {
	*ending
	limit time.Duration
	then  func()
}

func (f *canFinish) Finish(limit time.Duration) bool {
	f.limit = limit
	f.then()
	return true
}

// A connection in the node's record stays in it, held to the node's rules,
// until its far end has been finished with, and one that cannot be finished
// with is closed.
func TestAHeldConnectionIsHeldUntilItIsFinishedWith(t *testing.T) {
	s := newStanding()
	kept := func() int {
		s.mu.Lock()
		defer s.mu.Unlock()
		return len(s.open)
	}

	under := &canFinish{ending: &ending{}}
	under.then = func() {
		if kept() != 1 {
			t.Error("the connection left the record before it was finished with")
		}
	}
	c := &held{Conn: under, set: s}
	s.open[c] = struct{}{}
	if gaveUp := c.Finish(time.Minute); !gaveUp || under.limit != time.Minute {
		t.Errorf("finishing answered %t with a limit of %s, want what the connection under it does", gaveUp, under.limit)
	}
	if kept() != 0 {
		t.Error("the connection is in the record still")
	}

	cannot := &ending{}
	c = &held{Conn: cannot, set: s}
	s.open[c] = struct{}{}
	if gaveUp := c.Finish(time.Minute); gaveUp || len(cannot.how) != 1 || cannot.how[0] != "closed" || kept() != 0 {
		t.Errorf("finishing answered %t and the connection was %v, want it closed and out of the record", gaveUp, cannot.how)
	}
}

// saysOften has far say a little every so often, until it cannot.
func saysOften(far net.Conn) {
	go func() {
		for {
			time.Sleep(finishLimit / 10)
			if _, err := far.Write([]byte("still here")); err != nil {
				return
			}
		}
	}()
}

// A far end that takes nothing and says a little every so often is given up
// at the limit like any other: it is what it takes that counts.
func TestAFarEndThatTakesNothingAndTalksIsGivenUp(t *testing.T) {
	near, far := newInMemory(t).dial()
	queued := queuedOn(t, near)
	fills(t, near)
	saysOften(far)
	finished(t, finishing(near, finishLimit), 3*finishLimit, true)
	if left := queued(); left != 0 || !near.closed.Load() {
		t.Errorf("%d bytes are still queued for it, and the connection is closed: %t", left, near.closed.Load())
	}
}

// One that takes a little inside each limit is not given up, whether or not it
// talks, however many limits it goes on for.
func TestAFarEndThatTakesALittleInsideEachLimitIsNotGivenUp(t *testing.T) {
	const limit = 3 * finishLimit
	for name, talks := range map[string]bool{"and says nothing": false, "and talks": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			near, far := withLittleRoom(t).dial()
			queued := queuedOn(t, near)
			fills(t, near)
			if talks {
				saysOften(far)
			}
			done := finishing(near, limit)
			for range 4 {
				time.Sleep(limit / 2)
				// Its system makes room in steps, so it reads until that is
				// seen here.
				before := queued()
				for end := time.Now().Add(limit); queued() == before; {
					if time.Now().After(end) {
						t.Fatal("what the far end read made no room")
					}
					_ = far.SetReadDeadline(time.Now().Add(20 * time.Millisecond))
					if _, err := far.Read(make([]byte, 16<<10)); err != nil && !os.IsTimeout(err) {
						t.Fatalf("the far end's reading ended with %v, with %d bytes queued for it", err, queued())
					}
				}
			}
			select {
			case <-done:
				t.Fatalf("the far end was not waited for, with %d bytes queued for it", queued())
			default:
			}
			_ = near.Close()
			finished(t, done, 5*time.Second, false)
		})
	}
}

// Where the count of what is queued cannot be read, a far end is given up at
// the limit from when the connection was finished with: the place it holds
// comes back.
func TestAFarEndIsGivenUpWhereItsQueueCannotBeRead(t *testing.T) {
	near, far := newInMemory(t).dial()
	fills(t, near)
	saysOften(far)

	pinned := queueCount
	t.Cleanup(func() { queueCount = pinned })
	queueCount[1] = "notThere"
	finished(t, finishing(near, finishLimit), 3*finishLimit, true)
}

// The pinned gVisor counts what is queued where queueCountIn looks, and one
// that counts it elsewhere or as something else is refused by the field's name
// and the pinned version.
func TestTheQueueIsCountedWhereTheNodeLooks(t *testing.T) {
	if _, err := queueCountIn(reflect.TypeFor[tcp.Endpoint]()); err != nil {
		t.Error(err)
	}

	type queue struct{ SndBufUsed int }
	type wide struct{ SndBufUsed uint64 }
	for name, of := range map[string]reflect.Type{
		"the queue has another name":    reflect.TypeFor[struct{ sndQueue queue }](),
		"the queue is behind a pointer": reflect.TypeFor[struct{ sndQueueInfo *queue }](),
		"the count has another name":    reflect.TypeFor[struct{ sndQueueInfo struct{ used int } }](),
		"the count is no int":           reflect.TypeFor[struct{ sndQueueInfo wide }](),
	} {
		t.Run(name, func(t *testing.T) {
			_, err := queueCountIn(of)
			if err == nil {
				t.Fatal("it was accepted")
			}
			for _, want := range []string{queueCount[0], queueCount[1], version.Genscale} {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal does not name %q: %v", want, err)
				}
			}
		})
	}
}

// A far end that has ended its side is asked for its state ever less often,
// and not without a pause: a read of it answers at once. The pauses are one
// millisecond and then double, so the ninth read is no sooner than the eight
// before it take. gVisor counts the reads.
func TestAFarEndThatHasEndedItsSideIsNotWaitedForWithoutAPause(t *testing.T) {
	near, far := newInMemory(t).dial()
	fills(t, near)
	reads := &near.own.Stats().(*tcp.Stats).ReadErrors.ReadClosed
	_ = far.(interface{ CloseWrite() error }).CloseWrite()

	began := time.Now()
	done := finishing(near, time.Minute)
	for reads.Value() < 9 {
		if time.Since(began) > 10*time.Second {
			t.Fatalf("%d reads found that the far end had ended its side", reads.Value())
		}
		time.Sleep(time.Millisecond)
	}
	if took := time.Since(began); took < 100*time.Millisecond {
		t.Errorf("nine reads took %s", took)
	}
	_ = near.Close()
	finished(t, done, 5*time.Second, false)
}
