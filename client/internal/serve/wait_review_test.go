package serve

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	reading "github.com/sho/6net/client/internal/status"
	"github.com/sho/6net/client/internal/tsnode"
)

// A first start has an enrollment to spend and no identity. Given no address
// it does not wait: it ends as it always has, on an error a supervisor starts
// again from, with nothing written down and the enrollment still there. A
// wait would let the enrollment's ten-minute key and one-hour nonce run out
// under a daemon whose status says nothing of it.
func TestAFirstStartGivenNoAddressEndsAndDoesNotWait(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	if err := store.SaveEnrollment(enrollment()); err != nil {
		t.Fatal(err)
	}

	var said []string
	joins := 0
	deps := Deps{
		NoPlaceLook: time.Millisecond,
		Log:         func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) },
		Join: func(_ context.Context, env enroll.Env, noAddress func(context.Context) bool) (Session, error) {
			joins++
			if env.PreauthKey == "" {
				t.Error("the first start did not join with its enrollment")
			}
			if noAddress != nil {
				t.Error("a first start was told to wait for a place")
			}
			// What the join answers a head that gives the node no address,
			// where nothing waits.
			return Session{}, fmt.Errorf("tsnode: joining: %w", tsnode.ErrNoAddress)
		},
		Exchange: func(context.Context, enroll.Env, *state.Store, Session) (state.Node, error) {
			t.Error("a start that never came up exchanged")
			return state.Node{}, nil
		},
		Attend: func(context.Context, Options, Attendance) error {
			t.Error("a start that never came up went on to serve")
			return nil
		},
	}

	began := time.Now()
	err := Run(context.Background(), Options{StateDir: dir, Hostname: "relay-1"}, deps)

	if !errors.Is(err, tsnode.ErrNoAddress) || joins != 1 {
		t.Fatalf("Run = %v after %d join(s), want the one join's ErrNoAddress", err, joins)
	}
	if code, fatal := exitcodes.Of(err); fatal {
		t.Fatalf("Run = %v is fatal with %d, want the error a supervisor starts again from", err, code)
	}
	if time.Since(began) > 5*time.Second {
		t.Fatalf("Run took %s, want it to end at once", time.Since(began))
	}
	if log := strings.Join(said, "\n"); strings.Contains(log, "waiting") || strings.Contains(log, "no place") {
		t.Fatalf("said %q, want nothing of a wait", log)
	}
	if got, err := store.LoadStatus(); !errors.Is(err, state.ErrNoStatus) {
		t.Fatalf("status.json = %+v, %v; want none written", got, err)
	}
	if _, err := store.LoadEnrollment(); err != nil {
		t.Fatalf("the enrollment: %v; want it kept for the next start", err)
	}
	if _, err := store.LoadNode(); !state.IsNotEnrolled(err) {
		t.Fatalf("node.json: %v; want none", err)
	}
}

// A sign-in may lapse after the wait began: the device's clock was behind the
// control plane's when its place went, or the place went for another reason
// first. The mark keeps each organization the device was in with its sign-in's
// time, so the lapse is found at a later write of the mark, and is then in
// status.json, in `6net status`, and said once in the log.
func TestAWaitingDaemonSaysASignInThatLapsesWhileItWaits(t *testing.T) {
	store := enrolledStore(t)
	start := time.Now().Add(-time.Hour).Truncate(time.Second).UTC()
	lapses := start.Add(10 * time.Minute)
	if err := store.SaveStatus(state.Status{
		WrittenAt: start.Add(-time.Minute), Revision: 7, Name: "laptop.acme.6net.io",
		Addresses: []string{"fd06:6e7:0:1::a", "fd06:6e7:0:2::a"},
		Organizations: []state.OrgStatus{
			{Org: "acme", Address: "fd06:6e7:0:1::a", SignInExpiresAt: lapses},
			{Org: "widgets", Address: "fd06:6e7:0:2::a"},
		},
	}); err != nil {
		t.Fatal(err)
	}

	at := start
	var said []string
	waiting := &placeless{
		store: store, every: time.Millisecond, now: func() time.Time { return at },
		logf: func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) },
	}
	defer waiting.stop()
	look := func(after time.Duration) state.Status {
		t.Helper()
		at = start.Add(after)
		if !waiting.look(context.Background()) {
			t.Fatalf("the look %s in gave up", after)
		}
		got, err := store.LoadStatus()
		if err != nil || got.State != state.StateNoPlace {
			t.Fatalf("status.json %s in = %+v, %v; want the wait written down", after, got, err)
		}
		return got
	}
	held := []state.HadOrg{{Org: "acme", SignInExpiresAt: lapses}, {Org: "widgets"}}
	same := func(got []state.HadOrg) bool {
		return len(got) == 2 && got[0].Org == held[0].Org && got[0].SignInExpiresAt.Equal(lapses) && got[1] == held[1]
	}

	// Before the sign-in's time: no lapse, and the mark holds no address and
	// no place, and the two organizations with the one's time.
	first := look(0)
	if len(first.SignInExpired) != 0 || len(first.Organizations) != 0 || len(first.Addresses) != 0 || !same(first.Had) {
		t.Fatalf("the first mark = %+v; want no lapse, no place, and the organizations it was in", first)
	}
	if log := strings.Join(said, "\n"); strings.Contains(log, "sign-in") {
		t.Fatalf("said %q before any sign-in had lapsed", log)
	}
	// Written again and again, it keeps them.
	for _, after := range []time.Duration{noPlaceMark, 2 * noPlaceMark, 9 * time.Minute} {
		if got := look(after); len(got.SignInExpired) != 0 || !same(got.Had) {
			t.Fatalf("the mark %s in = %+v; want it as the first", after, got)
		}
	}

	// Past it, at the mark's next write.
	lapsed := look(10*time.Minute + noPlaceMark)
	if len(lapsed.SignInExpired) != 1 || lapsed.SignInExpired[0].Org != "acme" || !lapsed.SignInExpired[0].Since.Equal(lapses) {
		t.Fatalf("the mark past the sign-in's time = %+v; want acme's lapse in it", lapsed)
	}
	if !same(lapsed.Had) {
		t.Fatalf("the mark past the sign-in's time lost what the device was in: %+v", lapsed.Had)
	}
	log := strings.Join(said, "\n")
	if strings.Count(log, "sign-in to acme has expired") != 1 || !strings.Contains(log, "login` on it to sign in again") {
		t.Fatalf("said %q, want the lapse and what to do about it, once", log)
	}
	// And once only, however long it goes on waiting.
	look(11 * time.Minute)
	look(12 * time.Minute)
	if strings.Count(strings.Join(said, "\n"), "has expired") != 1 {
		t.Fatalf("said %q, want the lapse said once", strings.Join(said, "\n"))
	}

	// What a person is shown says so, and what to do.
	shown, err := reading.Load(store, start.Add(12*time.Minute))
	if err != nil || shown.State != reading.NoPlace || len(shown.SignInExpired) != 1 || shown.SignInExpired[0].Org != "acme" {
		t.Fatalf("status = %+v, %v; want no place, with acme's lapse", shown, err)
	}
}

// The mark is stale to a reader after three of its writes are missed, as a
// live status is after three heartbeats: the two numbers are tied here, where
// each is written down by itself.
func TestTheWaitIsWrittenDownOftenEnoughNotToReadAsStale(t *testing.T) {
	if noPlaceMark != 30*time.Second {
		t.Errorf("the mark is written every %s; the README says 30 seconds", noPlaceMark)
	}
	if reading.StaleAfter != 90*time.Second {
		t.Errorf("a status is stale after %s; the README says 90 seconds", reading.StaleAfter)
	}
	if 3*noPlaceMark > reading.StaleAfter {
		t.Errorf("a mark written every %s is stale after %s: a daemon that waits and is well would read as stale between writes",
			noPlaceMark, reading.StaleAfter)
	}
	if NoPlaceLook != 5*time.Second {
		t.Errorf("a waiting daemon looks every %s; the README says 5 seconds", NoPlaceLook)
	}
	if NoPlaceLook >= noPlaceMark {
		t.Errorf("a look every %s cannot write the mark every %s", NoPlaceLook, noPlaceMark)
	}
}

// How long a look waits is NoPlaceLook where the daemon is given no other
// time, and the time it is given where it is.
func TestALookWaitsAsLongAsItIsTold(t *testing.T) {
	store := enrolledStore(t)
	for name, c := range map[string]struct {
		every time.Duration
		least time.Duration
		most  time.Duration
	}{
		"the time it is given": {every: 300 * time.Millisecond, least: 300 * time.Millisecond, most: 3 * time.Second},
	} {
		t.Run(name, func(t *testing.T) {
			waiting := &placeless{store: store, logf: func(string, ...any) {}, every: c.every}
			defer waiting.stop()
			began := time.Now()
			if !waiting.look(context.Background()) {
				t.Fatal("the look gave up, and nothing stopped the daemon")
			}
			if took := time.Since(began); took < c.least || took > c.most {
				t.Fatalf("the look waited %s, want between %s and %s", took, c.least, c.most)
			}
		})
	}

	// With no time given it is the constant's: a look that is stopped a
	// moment in was still waiting, and one of a millisecond would have ended.
	waiting := &placeless{store: store, logf: func(string, ...any) {}}
	defer waiting.stop()
	ctx, cancel := context.WithTimeout(context.Background(), 400*time.Millisecond)
	defer cancel()
	began := time.Now()
	if waiting.look(ctx) {
		t.Fatalf("the look ended by itself after %s, want it to wait %s", time.Since(began), NoPlaceLook)
	}
	if took := time.Since(began); took < 400*time.Millisecond || took > 3*time.Second {
		t.Fatalf("the look was stopped after %s, want it stopped with the daemon", took)
	}
}

// Once the device has a place the daemon stops answering handoffs that it has
// none: the one that is left for it then is the attending daemon's to take
// and present. While it waited, one was answered.
func TestADaemonThatHasItsPlaceAgainNoLongerRefusesHandoffs(t *testing.T) {
	store := enrolledStore(t)
	request := func(id string) state.AttachRequest {
		return state.AttachRequest{
			ID: id, Kind: state.AttachKindPresent, NodeID: "node-1", Via: state.ViaEnrollment,
			NotAfter:   time.Now().Add(time.Minute).UTC().Format(time.RFC3339),
			Enrollment: enrollment().ForAttach(),
		}
	}
	const while, after = "00000000-0000-4000-8000-0000000000a1", "00000000-0000-4000-8000-0000000000a2"

	s := &spy{looks: 1 << 30}
	deps := s.deps()
	deps.NoPlaceLook = 20 * time.Millisecond
	base := deps.Join
	answered := false
	deps.Join = func(ctx context.Context, env enroll.Env, noAddress func(context.Context) bool) (Session, error) {
		return base(ctx, env, func(ctx context.Context) bool {
			switch {
			case s.asked == 1:
				// Left while the daemon waits.
				if err := store.OfferAttach(request(while)); err != nil {
					t.Error(err)
				}
			case s.asked > 1 && !answered:
				if outcome, err := store.LoadAttachOutcome(); err == nil {
					if outcome.ID != while || outcome.Result != state.AttachDiscarded || outcome.Reason != "no_place" {
						t.Errorf("the answer while it waited = %+v, want the handoff discarded for no place", outcome)
					}
					answered = true
					// The head gives the node its address at the next look.
					s.looks = s.asked + 1
				}
			}
			if s.asked > 1000 {
				t.Error("a handoff left for a waiting daemon was not answered in a thousand looks")
				s.looks = s.asked
			}
			return noAddress(ctx)
		})
	}
	deps.Attend = func(context.Context, Options, Attendance) error {
		if err := store.ClearAttachOutcome(); err != nil {
			t.Error(err)
		}
		if err := store.OfferAttach(request(after)); err != nil {
			t.Error(err)
		}
		// Longer than two of the looks a waiting daemon gives a handoff.
		time.Sleep(2500 * time.Millisecond)
		if outcome, err := store.LoadAttachOutcome(); err == nil {
			t.Errorf("a daemon that has its place answered a handoff as one that waits: %+v", outcome)
		}
		if taken, found, err := store.TakeAttach(); err != nil || !found || taken.ID != after {
			t.Errorf("the handoff left for the attending daemon = %+v, %t, %v; want it still there", taken, found, err)
		}
		return nil
	}

	if err := Run(context.Background(), Options{StateDir: store.Dir}, deps); err != nil {
		t.Fatalf("Run = %v", err)
	}
	if !answered {
		t.Fatal("the handoff left while the daemon waited was not answered")
	}
}
