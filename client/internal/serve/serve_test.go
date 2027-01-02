package serve

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A server that has already enrolled comes back on the identity it wrote down,
// and MUST NOT exchange again: the pre-auth key it joined on was single-use and
// the enrollment material was purged an hour later, so a second exchange is a
// 410 that would kill a node which was working perfectly. What brings it back
// is the node key tsnet persisted beside node.json.
func TestRunComesBackOnTheStoredIdentityWithoutExchanging(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", LastRevision: state.NoRevision,
		HeadURL: "https://head.example", Hostname: "relay-1",
	}); err != nil {
		t.Fatal(err)
	}

	spy := &spy{}
	err := Run(context.Background(), Options{StateDir: dir, Hostname: "ignored"}, spy.deps())

	if err != nil {
		t.Fatalf("Run = %v, want nil", err)
	}
	if spy.exchanges != 0 {
		t.Fatalf("exchanged %d time(s) on a reconnect, want 0", spy.exchanges)
	}
	if spy.joined.HeadURL != "https://head.example" || spy.joined.Hostname != "relay-1" {
		t.Fatalf("joined as %+v, want the stored identity's head and hostname", spy.joined)
	}
	// The name the head knows this node by, not the one the flag defaults to: a
	// server that came back under a different hostname would come back as a
	// different node.
	if spy.joined.PreauthKey != "" {
		t.Fatalf("a reconnect presented a pre-auth key: %+v", spy.joined)
	}
	if spy.attended.Identity.NodeID != "node-1" {
		t.Fatalf("attended as %v, want node-1", spy.attended.Identity.NodeID)
	}
}

// The daemon keeps its identity by its state directory's plain path, however
// the directory was named to it: what it joins with, locks and writes in is
// then one directory.
func TestRunTakesItsStateDirectoryByItsPlainPath(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", LastRevision: state.NoRevision,
		HeadURL: "https://head.example", Hostname: "relay-1",
	}); err != nil {
		t.Fatal(err)
	}

	spy := &spy{}
	given := filepath.Dir(dir) + "/./x/../" + filepath.Base(dir) + "/"
	if err := Run(context.Background(), Options{StateDir: given, Hostname: "ignored"}, spy.deps()); err != nil {
		t.Fatalf("Run = %v, want nil", err)
	}
	if spy.joined.StateDir != dir {
		t.Fatalf("joined on the state directory %q, want %q", spy.joined.StateDir, dir)
	}
}

// The first start is the other half: no identity yet, so the enrollment
// `connector login --server` wrote down is spent on one — and cleared the
// moment it has been, because node.json then holds everything a rejoin needs
// and what is left is an hour-lived bearer of two secrets.
func TestRunSpendsTheEnrollmentOnceAndThenForgetsIt(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	if err := store.SaveEnrollment(enrollment()); err != nil {
		t.Fatal(err)
	}

	spy := &spy{}
	err := Run(context.Background(), Options{StateDir: dir, Hostname: "relay-1"}, spy.deps())

	if err != nil {
		t.Fatalf("Run = %v, want nil", err)
	}
	if spy.exchanges != 1 {
		t.Fatalf("exchanged %d time(s) on a first start, want 1", spy.exchanges)
	}
	if spy.joined.PreauthKey != "preauth-shhh" || spy.joined.Nonce != "nonce-shhh" {
		t.Fatalf("joined with %+v, want the enrollment's material", spy.joined)
	}
	if _, err := store.LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("LoadEnrollment after the exchange = %v, want it cleared", err)
	}
	if _, err := store.LoadNode(); err != nil {
		t.Fatalf("LoadNode after the exchange = %v, want the identity", err)
	}
}

// A machine nobody has enrolled has not failed at anything; it has been asked
// to do the second step first. It is a refusal and not a retry: the supervisor
// must not start it again, because it will be just as unenrolled next time.
func TestRunRefusesAMachineThatWasNeverEnrolled(t *testing.T) {
	s := &spy{}
	err := Run(context.Background(), Options{StateDir: t.TempDir()}, s.deps())

	assertFatal(t, err, exitcodes.Usage, "not enrolled")
	if s.joins != 0 {
		t.Fatalf("joined %d time(s) with no material, want 0", s.joins)
	}

	custom := &spy{}
	err = Run(context.Background(), Options{
		StateDir: t.TempDir(),
		Product:  product.ProductConfig{Name: "gentility", Label: "ai.gentility.connector"},
	}, custom.deps())
	assertFatal(t, err, exitcodes.Usage, "`gentility join`")
}

// The pre-auth key lives ten minutes. A `login --server` that was
// never followed by an `install` leaves one behind that cannot buy anything,
// and the head's answer to it is an auth failure nobody can read — so the fuse
// is checked here, where the connector can say what actually happened and what
// to type.
func TestRunRefusesAnExpiredEnrollmentBeforeItJoins(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}

	expired := enrollment()
	expired.ExpiresAt = "2020-01-01T00:00:00Z"
	if err := store.SaveEnrollment(expired); err != nil {
		t.Fatal(err)
	}

	spy := &spy{}
	err := Run(context.Background(), Options{StateDir: dir}, spy.deps())

	assertFatal(t, err, exitcodes.MaterialExpired, "2020-01-01T00:00:00Z")
	if spy.joins != 0 {
		t.Fatalf("joined %d time(s) on expired material, want 0", spy.joins)
	}
}

// Without a gateway there is nowhere to exchange: the node would come up on the
// overlay, find no address to reach Gentility at, and time out. The mothership
// now refuses to mint an enrollment for an organization with no placed gateway,
// so this is the belt to that braces — and it names the thing an admin has to
// do rather than the connection that failed.
func TestRunRefusesAnEnrollmentWithNoGatewayToExchangeAt(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}

	gatewayless := enrollment()
	gatewayless.GatewayAddr, gatewayless.GatewayPort, gatewayless.GatewayCA = "", 0, ""
	if err := store.SaveEnrollment(gatewayless); err != nil {
		t.Fatal(err)
	}

	spy := &spy{}
	err := Run(context.Background(), Options{StateDir: dir}, spy.deps())

	assertFatal(t, err, exitcodes.Usage, "no gateway is placed")
	if spy.joins != 0 {
		t.Fatalf("joined %d time(s) with no gateway, want 0", spy.joins)
	}
}

// A binary below the mothership's floor is one only a new binary fixes, so it
// exits saying exactly that and the supervisor is expected not to start it
// again. There is no fail-static mode: the config loop is what carries
// revocations, and a node that kept serving while its lifeline was refused
// would be a node nobody could revoke.
func TestRunExitsFatalWhenTheMothershipRefusesThisCapver(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", LastRevision: state.NoRevision,
		HeadURL: "https://head.example", Hostname: "relay-1",
	}); err != nil {
		t.Fatal(err)
	}

	spy := &spy{attend: exitcodes.Wrap(
		exitcodes.CapverTooOld, &config.CapverTooOldError{Declared: 1, Floor: 2},
	)}

	err := Run(context.Background(), Options{StateDir: dir}, spy.deps())

	assertFatal(t, err, exitcodes.CapverTooOld, "upgrade it")
}

// The config channel saying node_revoked, the config channel saying
// unknown_peer, and the head refusing a rejoin's first poll, end Run the same
// way: the typed error, exit 3, the mark in status.json, and everything else
// in the state directory untouched.
//
// unknown_peer is what 6net answers a revoked node in practice, because it
// looks the address up before the credential. It used to end Run with exit 3
// and no mark, so `6net status` went on saying live whenever the config
// channel was ahead of the head.
func TestRunMarksARevokedDeviceAndKeepsItsState(t *testing.T) {
	refused := exitcodes.Wrap(exitcodes.EnrollRefused, &config.HTTPError{StatusCode: 401, Reason: "node_revoked"})
	unknown := exitcodes.Wrap(exitcodes.EnrollRefused, &config.HTTPError{StatusCode: 403, Reason: "unknown_peer"})
	atJoin := exitcodes.Wrap(exitcodes.EnrollRefused, fmt.Errorf("tsnode: joining: %w", tsnode.ErrNodeRevoked))
	for name, s := range map[string]*spy{
		"config channel, node_revoked": {attend: refused},
		"config channel, unknown_peer": {attend: unknown},
		"join":                         {join: atJoin},
	} {
		t.Run(name, func(t *testing.T) {
			store := enrolledStore(t)
			if err := store.SaveStatus(state.Status{
				WrittenAt: time.Now().Add(-time.Hour), Revision: 7, Name: "relay-1.acme.6net.io",
				Organizations: []state.OrgStatus{{Org: "acme", Address: "fd06:6e7:0:1::a"}},
			}); err != nil {
				t.Fatal(err)
			}
			before, err := store.LoadNode()
			if err != nil {
				t.Fatal(err)
			}

			err = Run(context.Background(), Options{StateDir: store.Dir}, s.deps())

			assertFatal(t, err, exitcodes.EnrollRefused, "revoked")
			if !errors.Is(err, tsnode.ErrNodeRevoked) {
				t.Fatalf("Run = %v, want ErrNodeRevoked", err)
			}
			got, err := store.LoadStatus()
			if err != nil || got.State != state.StateRevoked || got.Revision != 7 || got.Name != "relay-1.acme.6net.io" ||
				len(got.Organizations) != 0 || time.Since(got.WrittenAt) > time.Minute {
				t.Fatalf("status.json = %+v, %v", got, err)
			}
			if after, err := store.LoadNode(); err != nil || after != before {
				t.Fatalf("node.json = %v, %v; want it untouched", after, err)
			}
		})
	}
}

// A device with no place in any organization is given no address by the head.
// Its daemon does not stop: it says what it knows of why, where a start used
// to fail with only that the netmap was empty, writes that down for `status`,
// and goes on once the head gives it an address. Nothing it holds is touched.
func TestRunWaitsForAPlaceWhenTheHeadGivesItNoAddress(t *testing.T) {
	past, ahead := time.Now().Add(-time.Hour), time.Now().Add(time.Hour)

	for name, c := range map[string]struct {
		status *state.Status
		lapsed []string
	}{
		"its one organization's sign-in has passed": {
			status: &state.Status{Organizations: []state.OrgStatus{
				{Org: "acme", Address: "fd06:6e7:0:1::a", SignInExpiresAt: past},
			}},
			lapsed: []string{"acme"},
		},
		"the last document listed the lapse": {
			status: &state.Status{SignInExpired: []state.ExpiredSignIn{{Org: "acme", Since: past}, {Org: "widgets", Since: past}}},
			lapsed: []string{"acme", "widgets"},
		},
		"another organization's sign-in still stands": {
			status: &state.Status{Organizations: []state.OrgStatus{
				{Org: "acme", Address: "fd06:6e7:0:1::a", SignInExpiresAt: past},
				{Org: "widgets", Address: "fd06:6e7:0:2::a", SignInExpiresAt: ahead},
			}},
			lapsed: []string{"acme"},
		},
		"no sign-in of its expires": {
			status: &state.Status{Organizations: []state.OrgStatus{{Org: "acme", Address: "fd06:6e7:0:1::a"}}},
		},
		"it has written no status": {},
	} {
		t.Run(name, func(t *testing.T) {
			store := enrolledStore(t)
			if c.status != nil {
				c.status.WrittenAt, c.status.Revision, c.status.Name = past, 7, "relay-1.acme.6net.io"
				if err := store.SaveStatus(*c.status); err != nil {
					t.Fatal(err)
				}
			}
			before, err := store.LoadNode()
			if err != nil {
				t.Fatal(err)
			}

			var said []string
			var got state.Status
			var read error
			s := &spy{looks: 3}
			s.waited = func() { got, read = store.LoadStatus() }
			deps := s.deps()
			deps.NoPlaceLook = time.Millisecond
			deps.Log = func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }

			if err := Run(context.Background(), Options{StateDir: store.Dir}, deps); err != nil {
				t.Fatalf("Run = %v, want it to wait and go on", err)
			}
			if s.joins != 1 || s.asked != 3 || s.attended.Store == nil {
				t.Fatalf("joined %d times, looked %d times, attended %v; want one join that looked three times and went on",
					s.joins, s.asked, s.attended.Store != nil)
			}

			log := strings.Join(said, "\n")
			if !strings.Contains(log, "this device has no place in any organization") {
				t.Fatalf("said %q, want it to say the device has no place", log)
			}
			lapse := strings.Contains(log, "sign-in to "+strings.Join(c.lapsed, ", ")+" has expired") &&
				strings.Contains(log, "login` on it to sign in again")
			if lapse != (len(c.lapsed) > 0) || strings.Contains(log, "sign-in") != (len(c.lapsed) > 0) {
				t.Fatalf("said %q, lapsed %v", log, c.lapsed)
			}
			if strings.Count(log, "It is waiting") != 1 {
				t.Fatalf("said %q, want the wait said once in three looks", log)
			}
			if !strings.Contains(log, "has a place again") {
				t.Fatalf("said %q, want it to say it has a place again", log)
			}

			if read != nil || got.State != state.StateNoPlace || time.Since(got.WrittenAt) > time.Minute {
				t.Fatalf("status.json while it waited = %+v, %v; want the wait written down", got, read)
			}
			// With a place again the mark is gone at once: the next snapshot
			// waits for a config, and until then the mark would be wrong.
			if after, err := store.LoadStatus(); !errors.Is(err, state.ErrNoStatus) {
				t.Fatalf("status.json once it has a place = %+v, %v; want the mark taken back", after, err)
			}
			if len(got.Organizations) != 0 || len(got.Addresses) != 0 {
				t.Fatalf("status.json = %+v, want no organization and no address", got)
			}
			var names []string
			for _, lapsed := range got.SignInExpired {
				names = append(names, lapsed.Org)
			}
			if c.status != nil && (got.Revision != 7 || got.Name != "relay-1.acme.6net.io") {
				t.Fatalf("status.json = %+v, want the revision and the name kept", got)
			}
			if !slices.Equal(names, c.lapsed) {
				t.Fatalf("status.json lists the lapse in %v, want %v", names, c.lapsed)
			}
			if after, err := store.LoadNode(); err != nil || after != before {
				t.Fatalf("node.json = %v, %v; want it untouched", after, err)
			}
		})
	}
}

// A daemon that is stopped while it waits for a place stops cleanly, as one
// with a place does: nothing failed.
func TestRunStoppedWhileItWaitsForAPlaceIsACleanStop(t *testing.T) {
	store := enrolledStore(t)
	ctx, cancel := context.WithCancel(context.Background())
	s := &spy{looks: 1 << 30, join: fmt.Errorf("tsnode: joining: %w", tsnode.ErrNoAddress)}
	deps := s.deps()
	deps.NoPlaceLook = time.Millisecond
	base := deps.Join
	deps.Join = func(ctx context.Context, env enroll.Env, noAddress func(context.Context) bool) (Session, error) {
		return base(ctx, env, func(ctx context.Context) bool {
			if s.asked == 5 {
				cancel()
			}
			if s.asked > 50 {
				t.Error("the daemon went on looking for a place after it was stopped")
				return false
			}
			return noAddress(ctx)
		})
	}

	if err := Run(ctx, Options{StateDir: store.Dir}, deps); err != nil {
		t.Fatalf("Run = %v, want a clean stop", err)
	}
	if s.attended.Store != nil {
		t.Fatal("the daemon went on to serve with no place")
	}
	if got, err := store.LoadStatus(); err != nil || got.State != state.StateNoPlace {
		t.Fatalf("status.json = %+v, %v; want the wait left written down", got, err)
	}
}

// A device the head removes while its daemon waits for a place is revoked, as
// it is anywhere else: the daemon stops with the code a supervisor does not
// start again on, and says so in status.json.
func TestRunRevokedWhileItWaitsForAPlaceIsRevoked(t *testing.T) {
	store := enrolledStore(t)
	revoked := exitcodes.Wrap(exitcodes.EnrollRefused, tsnode.ErrNodeRevoked)
	s := &spy{looks: 2, join: revoked}
	deps := s.deps()
	deps.NoPlaceLook = time.Millisecond

	err := Run(context.Background(), Options{StateDir: store.Dir}, deps)

	assertFatal(t, err, exitcodes.EnrollRefused, "revoked")
	if got, err := store.LoadStatus(); err != nil || got.State != state.StateRevoked {
		t.Fatalf("status.json = %+v, %v; want the revocation written over the wait", got, err)
	}
}

// A device the head removes at the moment its waiting daemon is stopped is
// revoked all the same: the stop does not hide it.
func TestRunRevokedAndStoppedWhileItWaitsForAPlaceIsRevoked(t *testing.T) {
	store := enrolledStore(t)
	ctx, cancel := context.WithCancel(context.Background())
	s := &spy{looks: 1 << 30, join: exitcodes.Wrap(exitcodes.EnrollRefused, tsnode.ErrNodeRevoked)}
	deps := s.deps()
	deps.NoPlaceLook = time.Millisecond
	base := deps.Join
	deps.Join = func(ctx context.Context, env enroll.Env, noAddress func(context.Context) bool) (Session, error) {
		return base(ctx, env, func(ctx context.Context) bool {
			if s.asked == 5 {
				cancel()
			}
			if s.asked > 50 {
				t.Error("the daemon went on looking for a place after it was stopped")
				return false
			}
			return noAddress(ctx)
		})
	}

	err := Run(ctx, Options{StateDir: store.Dir}, deps)

	assertFatal(t, err, exitcodes.EnrollRefused, "revoked")
	if got, err := store.LoadStatus(); err != nil || got.State != state.StateRevoked {
		t.Fatalf("status.json = %+v, %v; want the revocation written over the wait", got, err)
	}
}

// A join that waited for a place and then failed for another reason, with
// nothing having stopped the daemon, has failed: the error is kept for the
// supervisor, and is not passed off as a clean stop.
func TestRunKeepsAnErrorThatEndsTheWaitForAPlace(t *testing.T) {
	store := enrolledStore(t)
	down := errors.New("tsnode: joining https://head.example: the head went away")
	s := &spy{looks: 2, join: down}
	deps := s.deps()
	deps.NoPlaceLook = time.Millisecond

	err := Run(context.Background(), Options{StateDir: store.Dir}, deps)

	if !errors.Is(err, down) {
		t.Fatalf("Run = %v, want the join's error kept", err)
	}
	if s.asked != 2 || s.attended.Store != nil {
		t.Fatalf("looked %d times, attended %v; want two looks and no serving", s.asked, s.attended.Store != nil)
	}
}

// A daemon stopped while it is still joining, with no wait said, stops
// cleanly too, as one that attends or waits for a place does: it was asked
// to, and nothing failed. Nothing is written of a wait that never was.
func TestRunStoppedWhileItJoinsIsACleanStop(t *testing.T) {
	store := enrolledStore(t)
	ctx, cancel := context.WithCancel(context.Background())
	deps := (&spy{}).deps()
	deps.Join = func(ctx context.Context, _ enroll.Env, _ func(context.Context) bool) (Session, error) {
		cancel()
		return Session{}, fmt.Errorf("tsnode: joining https://head.example: %w", ctx.Err())
	}

	if err := Run(ctx, Options{StateDir: store.Dir}, deps); err != nil {
		t.Fatalf("Run = %v, want a clean stop", err)
	}
	if _, err := store.LoadStatus(); !errors.Is(err, state.ErrNoStatus) {
		t.Fatalf("status.json = %v, want nothing written of a wait that never was", err)
	}
}

// The clean stop is for a join the stop ended. One that failed for a reason
// of its own is that failure, though the daemon was stopped beside it; and a
// cancellation that is not the daemon's, with its context still running, is
// a failure as well.
func TestRunKeepsAJoinsOwnErrorThoughItWasStopped(t *testing.T) {
	refused := exitcodes.Wrap(exitcodes.EnrollRefused, fmt.Errorf("tsnode: rejoining: %w", tsnode.ErrRejoinRefused))
	down := errors.New("tsnode: joining https://head.example: the head went away")
	for name, tc := range map[string]struct {
		stop bool
		join error
	}{
		"refused, and stopped":                           {true, refused},
		"the head went away, and stopped":                {true, down},
		"a deadline of the join's own, and stopped":      {true, fmt.Errorf("tsnode: joining: %w", context.DeadlineExceeded)},
		"cancelled by something else, and never stopped": {false, fmt.Errorf("tsnode: joining: %w", context.Canceled)},
	} {
		t.Run(name, func(t *testing.T) {
			store := enrolledStore(t)
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			deps := (&spy{}).deps()
			deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (Session, error) {
				if tc.stop {
					cancel()
				}
				return Session{}, tc.join
			}

			if err := Run(ctx, Options{StateDir: store.Dir}, deps); !errors.Is(err, tc.join) {
				t.Fatalf("Run = %v, want the join's error kept", err)
			}
		})
	}
}

// A first start that is stopped while it trades its enrollment for an
// identity stops cleanly, and the enrollment is where it was for the next
// start. An exchange that failed for a reason of its own is that failure.
func TestRunStoppedDuringTheExchangeIsACleanStop(t *testing.T) {
	down := errors.New("enroll: the gateway went away")
	for name, tc := range map[string]struct {
		stop     bool
		exchange func(ctx context.Context) error
		want     error
	}{
		"stopped": {true, func(ctx context.Context) error { return fmt.Errorf("enroll: exchanging: %w", ctx.Err()) }, nil},
		"stopped, and the exchange failed by itself": {true, func(context.Context) error { return down }, down},
		"cancelled by something else, never stopped": {false, func(context.Context) error { return context.Canceled }, context.Canceled},
	} {
		t.Run(name, func(t *testing.T) {
			store := &state.Store{Dir: t.TempDir()}
			if err := store.SaveEnrollment(enrollment()); err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			s := &spy{}
			deps := s.deps()
			deps.Exchange = func(ctx context.Context, _ enroll.Env, _ *state.Store, _ Session) (state.Node, error) {
				if tc.stop {
					cancel()
				}
				return state.Node{}, tc.exchange(ctx)
			}

			err := Run(ctx, Options{StateDir: store.Dir}, deps)

			if tc.want == nil && err != nil {
				t.Fatalf("Run = %v, want a clean stop", err)
			}
			if tc.want != nil && !errors.Is(err, tc.want) {
				t.Fatalf("Run = %v, want the exchange's error kept", err)
			}
			if s.attended.Store != nil {
				t.Error("the daemon went on to serve with no identity")
			}
			if _, err := store.LoadEnrollment(); err != nil {
				t.Errorf("the enrollment after a start that was stopped: %v, want it kept for the next start", err)
			}
		})
	}
}

// The same with the real join: a device whose head does not answer goes on
// trying to come up, and a stop in the middle of that ends the join with the
// engine's own account of a cancelled context, through every layer that
// passes it up. Run takes that for the stop it is.
func TestRunStoppedDuringARealJoinIsACleanStop(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := t.TempDir()
	head.Enroll(t, ctx, filepath.Join(dir, state.TSNetDir))
	head.Answer(tsnodetest.Outages()["502"])

	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", LastRevision: state.NoRevision,
		HeadURL: head.URL, Hostname: "device",
	}); err != nil {
		t.Fatal(err)
	}

	deps := Default(t.Logf)
	var joinEnded atomic.Pointer[error]
	join := deps.Join
	deps.Join = func(ctx context.Context, env enroll.Env, noAddress func(context.Context) bool) (Session, error) {
		session, err := join(ctx, env, noAddress)
		joinEnded.Store(&err)
		return session, err
	}
	deps.Attend = func(context.Context, Options, Attendance) error {
		t.Error("a daemon whose head does not answer went on to serve")
		return nil
	}

	told, stop := context.WithCancel(ctx)
	defer stop()
	done := make(chan error, 1)
	go func() { done <- Run(told, Options{StateDir: dir}, deps) }()

	// Still joining a while later.
	select {
	case err := <-done:
		t.Fatalf("Run = %v while the head did not answer, want it still joining", err)
	case <-time.After(2 * time.Second):
	}
	stop()
	select {
	case err := <-done:
		ended := joinEnded.Load()
		if ended == nil || *ended == nil || !errors.Is(*ended, context.Canceled) {
			t.Fatalf("the join ended with %v, want an error that is a cancelled context's", ended)
		}
		t.Logf("the join ended with: %v", *ended)
		if err != nil {
			t.Fatalf("Run = %v, want a clean stop", err)
		}
	case <-ctx.Done():
		t.Fatal("the daemon did not stop")
	}
}

// A waiting daemon writes its wait down at the first look and again once the
// mark is thirty seconds old, and at no look between: often enough that its
// status never goes stale while it runs, and no oftener.
func TestAWaitingDaemonWritesItsWaitDownAgainEveryThirtySeconds(t *testing.T) {
	store := enrolledStore(t)
	start := time.Now().Add(-time.Hour).Truncate(time.Second).UTC()
	at := start
	waiting := &placeless{
		store: store, logf: func(string, ...any) {}, every: time.Millisecond,
		now: func() time.Time { return at },
	}

	for _, look := range []struct {
		after time.Duration
		want  time.Duration
	}{
		{0, 0},
		{5 * time.Second, 0},
		{noPlaceMark - time.Second, 0},
		{noPlaceMark, noPlaceMark},
		{noPlaceMark + 5*time.Second, noPlaceMark},
		{2*noPlaceMark - time.Second, noPlaceMark},
		{2 * noPlaceMark, 2 * noPlaceMark},
	} {
		at = start.Add(look.after)
		if !waiting.look(context.Background()) {
			t.Fatalf("the look %s in gave up, and nothing stopped the daemon", look.after)
		}
		got, err := store.LoadStatus()
		if err != nil || got.State != state.StateNoPlace {
			t.Fatalf("status.json %s in = %+v, %v; want the wait written down", look.after, got, err)
		}
		if !got.WrittenAt.Equal(start.Add(look.want)) {
			t.Fatalf("status.json %s in was written %s in, want %s in",
				look.after, got.WrittenAt.Sub(start), look.want)
		}
	}
}

// A join that fails with no address and was never asked to wait fails as it
// did: the error is kept, and is one a supervisor starts again on.
func TestRunKeepsAJoinThatGaveUpOnAnAddress(t *testing.T) {
	store := enrolledStore(t)
	empty := fmt.Errorf("tsnode: %w, so it holds no grant anywhere", tsnode.ErrNoAddress)

	err := Run(context.Background(), Options{StateDir: store.Dir}, (&spy{join: empty}).deps())

	if !errors.Is(err, tsnode.ErrNoAddress) {
		t.Fatalf("Run = %v, want ErrNoAddress kept", err)
	}
	if code, fatal := exitcodes.Of(err); fatal {
		t.Fatalf("Run = %v is fatal with %d, want it retryable", err, code)
	}
}

// The same through the library, against a head that holds the node and gives
// it no address: the engine stays up and holds its poll of the head, the
// daemon says whose sign-in lapsed and waits, and when the head gives the node
// its address on that poll the daemon goes on by itself.
func TestRunWaitsOnARealJoinTheHeadGivesNoAddressUntilItGivesOne(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := t.TempDir()
	head.Enroll(t, ctx, filepath.Join(dir, state.TSNetDir))
	head.NoAddress()

	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", LastRevision: state.NoRevision,
		HeadURL: head.URL, Hostname: "device",
	}); err != nil {
		t.Fatal(err)
	}
	past := time.Now().Add(-time.Hour)
	if err := store.SaveStatus(state.Status{
		WrittenAt: past, Revision: 7,
		Organizations: []state.OrgStatus{{Org: "acme", Address: "fd06:6e7:0:1::a", SignInExpiresAt: past}},
	}); err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	var said []string
	waiting := make(chan struct{})
	deps := Default(func(format string, args ...any) {
		line := fmt.Sprintf(format, args...)
		mu.Lock()
		defer mu.Unlock()
		said = append(said, line)
		if strings.Contains(line, "It is waiting") {
			close(waiting)
		}
	})
	deps.NoPlaceLook = 50 * time.Millisecond
	var looks atomic.Int64
	join := deps.Join
	deps.Join = func(ctx context.Context, env enroll.Env, noAddress func(context.Context) bool) (Session, error) {
		return join(ctx, env, func(ctx context.Context) bool {
			looks.Add(1)
			return noAddress(ctx)
		})
	}
	var attended []netip.Addr
	deps.Attend = func(_ context.Context, _ Options, a Attendance) error {
		attended = a.Session.Addresses
		return nil
	}

	done := make(chan error, 1)
	go func() { done <- Run(ctx, Options{StateDir: dir}, deps) }()

	select {
	case <-waiting:
	case err := <-done:
		t.Fatalf("Run = %v before it said it was waiting", err)
	case <-ctx.Done():
		t.Fatal("the daemon never said it was waiting")
	}
	// It goes on waiting, and has written so down.
	select {
	case err := <-done:
		t.Fatalf("Run = %v while the head gave it no address", err)
	case <-time.After(time.Second):
	}
	if got, err := store.LoadStatus(); err != nil || got.State != state.StateNoPlace ||
		len(got.SignInExpired) != 1 || got.SignInExpired[0].Org != "acme" {
		t.Fatalf("status.json = %+v, %v; want the wait and the lapse written down", got, err)
	}

	// Looking costs the head nothing: it reads what the engine already holds.
	// The engine may send the head a word of its own in that time, so what is
	// refused is a request for each look.
	// Ten looks, however long a loaded machine takes over them.
	looked, asked := looks.Load(), head.Asked()
	for began := time.Now(); looks.Load()-looked < 10; time.Sleep(50 * time.Millisecond) {
		if time.Since(began) > 30*time.Second {
			t.Fatalf("the daemon looked %d times in %s", looks.Load()-looked, time.Since(began))
		}
	}
	looked, asked = looks.Load()-looked, head.Asked()-asked
	if asked >= looked {
		t.Fatalf("the head was asked %d times while the daemon looked %d times: a look should ask it nothing", asked, looked)
	}
	t.Logf("%d looks, and the head was asked %d times in that time", looked, asked)

	head.Address(t)

	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run = %v, want it to go on once it had an address", err)
		}
	case <-ctx.Done():
		t.Fatal("the daemon did not go on when the head gave it an address")
	}
	if len(attended) == 0 {
		t.Fatal("the daemon went on with no address")
	}
	mu.Lock()
	defer mu.Unlock()
	log := strings.Join(said, "\n")
	for _, want := range []string{"sign-in to acme has expired", "login` on it to sign in again", "has a place again"} {
		if !strings.Contains(log, want) {
			t.Fatalf("said %q, want it to say %q", log, want)
		}
	}
}

// The head removes a device while its daemon waits for a place: the daemon
// ends as a revoked one does, on the real engine, and status.json says so.
func TestRunOnARealJoinIsRevokedWhenTheHeadRemovesItWhileItWaits(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := t.TempDir()
	head.Enroll(t, ctx, filepath.Join(dir, state.TSNetDir))
	head.NoAddress()

	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", LastRevision: state.NoRevision,
		HeadURL: head.URL, Hostname: "device",
	}); err != nil {
		t.Fatal(err)
	}

	waiting := make(chan struct{})
	var once sync.Once
	deps := Default(func(format string, args ...any) {
		if strings.Contains(fmt.Sprintf(format, args...), "It is waiting") {
			once.Do(func() { close(waiting) })
		}
	})
	deps.NoPlaceLook = 50 * time.Millisecond
	deps.Attend = func(context.Context, Options, Attendance) error {
		t.Error("the daemon went on to serve")
		return nil
	}

	done := make(chan error, 1)
	go func() { done <- Run(ctx, Options{StateDir: dir}, deps) }()
	select {
	case <-waiting:
	case err := <-done:
		t.Fatalf("Run = %v before it said it was waiting", err)
	case <-ctx.Done():
		t.Fatal("the daemon never said it was waiting")
	}

	head.Answer(tsnodetest.NodeNotFound)

	select {
	case err := <-done:
		if !errors.Is(err, tsnode.ErrNodeRevoked) {
			t.Fatalf("Run = %v, want the device revoked", err)
		}
		assertFatal(t, err, exitcodes.EnrollRefused, "")
	case <-ctx.Done():
		t.Fatal("the daemon went on waiting for a place on a head that had removed it")
	}
	if got, err := store.LoadStatus(); err != nil || got.State != state.StateRevoked {
		t.Fatalf("status.json = %+v, %v; want it to say the device was revoked", got, err)
	}
}

// Every other refusal ends Run too, and says nothing about a revocation.
func TestRunDoesNotMarkAnotherRefusal(t *testing.T) {
	for _, attend := range []error{
		nil,
		context.Canceled,
		exitcodes.Wrap(exitcodes.EnrollRefused, &config.HTTPError{StatusCode: 401, Reason: "bad_credential"}),
		exitcodes.Wrap(exitcodes.EnrollRefused, &config.HTTPError{StatusCode: 403, Reason: "refused"}),
		exitcodes.Wrap(exitcodes.CapverTooOld, &config.CapverTooOldError{Declared: 1, Floor: 2}),
	} {
		store := enrolledStore(t)
		err := Run(context.Background(), Options{StateDir: store.Dir}, (&spy{attend: attend}).deps())
		if errors.Is(err, tsnode.ErrNodeRevoked) {
			t.Errorf("Attend = %v made Run = %v", attend, err)
		}
		if _, err := store.LoadStatus(); !state.IsNoStatus(err) {
			t.Errorf("Attend = %v wrote a status (%v)", attend, err)
		}
	}
}

func enrolledStore(t *testing.T) *state.Store {
	t.Helper()
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", LastRevision: state.NoRevision,
		HeadURL: "https://head.example", Hostname: "relay-1",
	}); err != nil {
		t.Fatal(err)
	}
	return store
}

// --interface is a property of this start and not of the identity: both doors
// carry it to the join, and a start without it joins in userspace.
func TestRunCarriesTheInterfaceModeToTheJoin(t *testing.T) {
	for _, mode := range []bool{true, false} {
		dir := t.TempDir()
		store := &state.Store{Dir: dir}
		if err := store.SaveEnrollment(enrollment()); err != nil {
			t.Fatal(err)
		}

		first := &spy{}
		opts := Options{StateDir: dir, Hostname: "relay-1", Interface: mode}
		if err := Run(context.Background(), opts, first.deps()); err != nil {
			t.Fatalf("Run (first start, interface %v) = %v, want nil", mode, err)
		}
		if first.joined.Interface != mode {
			t.Fatalf("first start joined with Interface %v, want %v", first.joined.Interface, mode)
		}

		// The same directory again is the reconnect door.
		again := &spy{}
		if err := Run(context.Background(), opts, again.deps()); err != nil {
			t.Fatalf("Run (reconnect, interface %v) = %v, want nil", mode, err)
		}
		if again.exchanges != 0 || again.joined.Interface != mode {
			t.Fatalf("reconnect joined with Interface %v (%d exchanges), want %v and none",
				again.joined.Interface, again.exchanges, mode)
		}
	}
}

// Whether a connection that is open when access to it is withdrawn is closed
// is a property of this start too: both doors carry it to the join, and a
// start that does not say closes them.
func TestRunCarriesLeavingWithdrawnConnectionsOpenToTheJoin(t *testing.T) {
	for _, leave := range []bool{true, false} {
		dir := t.TempDir()
		store := &state.Store{Dir: dir}
		if err := store.SaveEnrollment(enrollment()); err != nil {
			t.Fatal(err)
		}

		first := &spy{}
		opts := Options{StateDir: dir, Hostname: "relay-1", LeaveWithdrawnOpen: leave}
		if err := Run(context.Background(), opts, first.deps()); err != nil {
			t.Fatalf("Run (first start, leave open %v) = %v, want nil", leave, err)
		}
		if first.joined.LeaveWithdrawnOpen != leave {
			t.Fatalf("first start joined with LeaveWithdrawnOpen %v, want %v", first.joined.LeaveWithdrawnOpen, leave)
		}

		again := &spy{}
		if err := Run(context.Background(), opts, again.deps()); err != nil {
			t.Fatalf("Run (reconnect, leave open %v) = %v, want nil", leave, err)
		}
		if again.exchanges != 0 || again.joined.LeaveWithdrawnOpen != leave {
			t.Fatalf("reconnect joined with LeaveWithdrawnOpen %v (%d exchanges), want %v and none",
				again.joined.LeaveWithdrawnOpen, again.exchanges, leave)
		}

		// And a start that waits for a place first: the head gives the node
		// no address twice, and the join that waited carries it the same.
		waits := &spy{looks: 2}
		deps := waits.deps()
		deps.NoPlaceLook = time.Millisecond
		if err := Run(context.Background(), opts, deps); err != nil {
			t.Fatalf("Run (waiting for a place, leave open %v) = %v, want nil", leave, err)
		}
		if waits.asked != 2 || waits.joined.LeaveWithdrawnOpen != leave {
			t.Fatalf("a start that waited %d time(s) for a place joined with LeaveWithdrawnOpen %v, want two waits and %v",
				waits.asked, waits.joined.LeaveWithdrawnOpen, leave)
		}
	}
}

// A person's machine runs no egress relay, and the mothership refuses `egress`
// from a user node, all-or-nothing: offering it got every heartbeat answered
// 422. So in interface mode the heartbeat carries no services key at all, and a
// server goes on offering its relay on the port it was given.
func TestOffersNothingFromAPersonsMachineAndTheRelayFromAServer(t *testing.T) {
	person, err := json.Marshal(report.Status{Services: offers(Options{Interface: true, EgressPort: DefaultEgressPort})})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(person), `"services"`) {
		t.Fatalf("interface-mode heartbeat = %s, want no services key", person)
	}

	server := offers(Options{EgressPort: 9443})
	if len(server) != 1 || server[0] != (report.Service{Kind: "egress", Port: 9443}) {
		t.Fatalf("userspace offers = %+v, want egress on 9443", server)
	}
}

// A runner host advertises its runner and no egress: with none offered no
// egress is declared and no relay runs.
func TestOffersTheRunnerFromAHostThatForwardsOne(t *testing.T) {
	forwarding := offers(Options{EgressPort: DefaultEgressPort, Forward: forward.Spec{Kind: "vmrunner", Socket: "/run/vmrunner/door.sock"}})
	want := []report.Service{{Kind: "vmrunner", Port: 7470}}
	if !slices.Equal(forwarding, want) {
		t.Fatalf("a runner host offers %+v, want %+v", forwarding, want)
	}
}

// The door is advertised for the organization the forward is for, once a
// document has said which, and as it always was until then. The member is
// the door's alone, and what the node offers is not written over.
func TestTheDoorIsAdvertisedForTheOrganizationItsForwardIsFor(t *testing.T) {
	const org = "0195c0de-aaaa-7000-8000-00000000000a"
	door := report.Service{Kind: "vmrunner", Port: 7470}
	relay := report.Service{Kind: "egress", Port: 9443}
	advertised := &advertisement{services: []report.Service{door, relay}}

	if got := advertised.offered(); !slices.Equal(got, []report.Service{door, relay}) {
		t.Fatalf("before any document it offers %+v, want what it always did", got)
	}
	plain, err := json.Marshal(report.Status{Services: advertised.offered()[:1]})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(plain), `"services":[{"kind":"vmrunner","port":7470}]`) {
		t.Fatalf("heartbeat = %s, want the door as it always was written", plain)
	}

	advertised.doorIn(org, "")
	in := report.Service{Kind: "vmrunner", Port: 7470, OrgID: org}
	if got := advertised.offered(); !slices.Equal(got, []report.Service{in, relay}) {
		t.Fatalf("it offers %+v, want the door in %s and the relay as it was", got, org)
	}
	if !slices.Equal(advertised.services, []report.Service{door, relay}) {
		t.Fatalf("what the node offers was written over: %+v", advertised.services)
	}
	named, err := json.Marshal(report.Status{Services: advertised.offered()[:1]})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(named), `"services":[{"kind":"vmrunner","port":7470,"org_id":"`+org+`"}]`) {
		t.Fatalf("heartbeat = %s, want the door with its organization's id", named)
	}

	// A node that advertises nothing advertises nothing, whatever it knows.
	advertised.clear()
	if got := advertised.offered(); got != nil {
		t.Fatalf("cleared, it offers %+v", got)
	}
	advertised.restore()

	// A document that no longer says which: as it always was, again.
	advertised.doorIn("", "")
	if got := advertised.offered(); !slices.Equal(got, []report.Service{door, relay}) {
		t.Fatalf("it offers %+v once no document says where the door is", got)
	}

	// Withheld, the door is not offered, and what is no door still is. It is
	// news once, and again for another reason or after it was offered.
	for _, step := range []struct {
		org, withheld string
		news          bool
		want          []report.Service
	}{
		{"", "no place", true, []report.Service{relay}},
		{"", "no place", false, []report.Service{relay}},
		{"", "two places", true, []report.Service{relay}},
		{org, "", false, []report.Service{in, relay}},
		{"", "two places", true, []report.Service{relay}},
	} {
		news := advertised.doorIn(step.org, step.withheld)
		if got := advertised.offered(); news != step.news || !slices.Equal(got, step.want) {
			t.Fatalf("doorIn(%q, %q) = %v and it offers %+v, want %v and %+v",
				step.org, step.withheld, news, got, step.news, step.want)
		}
	}
	if !slices.Equal(advertised.services, []report.Service{door, relay}) {
		t.Fatalf("what the node offers was written over: %+v", advertised.services)
	}

	// Where there is no door to offer, its absence is no news.
	if doorless := (&advertisement{services: []report.Service{relay}}); doorless.doorIn("", "no place") {
		t.Fatal("a node that offers no door says that none is announced")
	}
}

// A forward that names an organization the node has no place in announces no
// door, and says so once however many documents say the same. The document
// that gives it the place has the door announced there; the one that ends it
// has it withheld again, and not declared wherever else the node is.
func TestAForwardForAnOrganizationTheNodeIsNotInAnnouncesNoDoor(t *testing.T) {
	const acme, other = "0195c0de-aaaa-7000-8000-00000000000a", "0195c0de-bbbb-7000-8000-00000000000b"
	without := forwardDocument()
	without.Grants[0].OrgID = acme
	with := forwardDocument()
	with.Grants[0].OrgID = acme
	with.Grants = append(with.Grants, tsnode.ConfigGrant{
		OrgID: other, Org: "other", Address: "fd06:6e7:0:2::5", GatewayAddress: "fd06:6e7:0:2::9",
	})

	for _, c := range []struct {
		kind, org string
		says      bool
	}{{"vmrunner", "other", true}, {"vmrunner", other, true}, {"ssh", "other", false}} {
		t.Run(c.kind+"@"+c.org, func(t *testing.T) {
			forwarder := &forward.Forwarder{
				Spec:   forward.Spec{Kind: c.kind, Socket: "/run/door.sock", Org: c.org},
				Listen: func(netip.Addr, uint16) (net.Listener, error) { return net.Listen("tcp", "127.0.0.1:0") },
			}
			t.Cleanup(forwarder.Stop)
			advertised := &advertisement{services: offers(Options{Forward: forwarder.Spec})}
			line := "forward " + forwarder.Spec.String() + ": no door announced, this node has no place in " + c.org
			var said []string
			logf := func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }

			times := 0
			for i, d := range []*config.Document{without, without, with, without, without} {
				carryOut(context.Background(), forwarder, d, nil, advertised, logf)
				var want []report.Service
				if d == with && c.says {
					want = []report.Service{{Kind: "vmrunner", Port: 7470, OrgID: other}}
				}
				if got := advertised.offered(); !slices.Equal(got, want) {
					t.Fatalf("document %d: it offers %+v, want %+v", i, got, want)
				}
				body, err := json.Marshal(report.Status{Services: advertised.offered()})
				if err != nil {
					t.Fatal(err)
				}
				if strings.Contains(string(body), "services") != (want != nil) {
					t.Fatalf("document %d: heartbeat = %s", i, body)
				}
				if c.says && (i == 0 || i == 3) {
					times++
				}
				if got := len(slices.DeleteFunc(slices.Clone(said), func(s string) bool { return s != line })); got != times {
					t.Fatalf("document %d: said %d times that no door is announced, want %d: %q", i, got, times, said)
				}
			}
		})
	}
}

// Each document a forwarding node carries out says where its door is: the
// home's id for a forward that names no organization, which follows the home,
// and none where the document carries no id for the place.
func TestADocumentCarriedOutSaysWhereTheDoorIsAdvertised(t *testing.T) {
	const acme, other = "0195c0de-aaaa-7000-8000-00000000000a", "0195c0de-bbbb-7000-8000-00000000000b"
	const inOther, otherGateway = "fd06:6e7:0:2::5", "fd06:6e7:0:2::9"

	document := func(gateway string, ids ...string) *config.Document {
		d := forwardDocument()
		d.Grants = append(d.Grants, tsnode.ConfigGrant{Org: "other", Address: inOther, GatewayAddress: otherGateway})
		d.Grants[0].GatewayAddress = d.Gateway.Address
		d.Gateway.Address = gateway
		for i, id := range ids {
			d.Grants[i].OrgID = id
		}
		return d
	}
	home := forwardDocument().Gateway.Address

	for name, c := range map[string]struct {
		org       string
		documents []*config.Document
		want      string
	}{
		"no organization named: the home's":         {"", []*config.Document{document(home, acme, other)}, acme},
		"and the new home's once it has changed":    {"", []*config.Document{document(home, acme, other), document(otherGateway, acme, other)}, other},
		"the organization named, whichever is home": {"other", []*config.Document{document(home, acme, other)}, other},
		"none from a document that carries no id":   {"", []*config.Document{document(home, acme, other), document(home)}, ""},
	} {
		t.Run(name, func(t *testing.T) {
			forwarder := &forward.Forwarder{
				Spec:   forward.Spec{Kind: "vmrunner", Socket: "/run/vmrunner/door.sock", Org: c.org},
				Listen: func(netip.Addr, uint16) (net.Listener, error) { return net.Listen("tcp", "127.0.0.1:0") },
			}
			t.Cleanup(forwarder.Stop)
			advertised := &advertisement{services: offers(Options{Forward: forwarder.Spec})}

			for _, d := range c.documents {
				carryOut(context.Background(), forwarder, d, nil, advertised, t.Logf)
			}
			want := []report.Service{{Kind: "vmrunner", Port: 7470, OrgID: c.want}}
			if got := advertised.offered(); !slices.Equal(got, want) {
				t.Fatalf("it offers %+v, want %+v", got, want)
			}
		})
	}
}

// A Sites guest's service is the server's alone to declare: no owner may
// advertise it, and one refused kind refuses the whole heartbeat.
func TestOffersNothingFromASitesGuest(t *testing.T) {
	guest := offers(Options{EgressPort: DefaultEgressPort, Forward: forward.SiteRuntime()})
	if len(guest) != 0 {
		t.Fatalf("a Sites guest offers %+v, want nothing", guest)
	}
}

// spy is the network, remembered rather than performed: what Run decides is
// which door it takes and what it spends, and neither needs an overlay.
type spy struct {
	joins     int
	joined    enroll.Env
	exchanges int
	attended  Attendance
	attend    error
	join      error
	// looks is how many times the head gives the node no address before it
	// gives it one. A join that waits asks noAddress that many times, and
	// fails with join where noAddress gives up.
	looks int
	asked int
	// waited, where it is set, is called once the join has looked that many
	// times, before the head gives the node an address.
	waited func()
}

func (s *spy) deps() Deps {
	return Deps{
		Join: func(ctx context.Context, env enroll.Env, noAddress func(context.Context) bool) (Session, error) {
			s.joins++
			s.joined = env
			for ; s.asked < s.looks; s.asked++ {
				if !noAddress(ctx) {
					return Session{}, s.join
				}
			}
			if s.waited != nil {
				s.waited()
			}
			return Session{}, s.join
		},
		Exchange: func(_ context.Context, env enroll.Env, store *state.Store, _ Session) (state.Node, error) {
			s.exchanges++
			node := state.Node{
				NodeID: "node-1", NodeCredential: "cred", LastRevision: state.NoRevision,
				HeadURL: env.HeadURL, Hostname: env.Hostname,
			}
			return node, store.SaveNode(node)
		},
		Attend: func(_ context.Context, _ Options, a Attendance) error {
			s.attended = a
			return s.attend
		},
	}
}

func enrollment() state.Enrollment {
	return state.Enrollment{
		EnrollmentID: "enr-1",
		PreauthKey:   "preauth-shhh",
		Nonce:        "nonce-shhh",
		HeadURL:      "https://head.example",
		ExpiresAt:    time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339),
		GatewayAddr:  "fd06:6e7:0:1::1",
		GatewayPort:  443,
		GatewayCA:    "-----BEGIN CERTIFICATE-----\nnot a real one\n-----END CERTIFICATE-----\n",
	}
}

func assertFatal(t *testing.T, err error, code int, says string) {
	t.Helper()

	if err == nil {
		t.Fatalf("Run = nil, want a refusal exiting %d", code)
	}
	got, fatal := exitcodes.Of(err)
	if !fatal || got != code {
		t.Fatalf("Run = %v (exit %d, fatal %v), want exit %d", err, got, fatal, code)
	}
	if !strings.Contains(err.Error(), says) {
		t.Fatalf("Run = %q, want it to say %q", err, says)
	}
}

// Whether a node last came up in interface mode is read from what the daemon
// wrote down, and carried to the join with the switch that makes a missing
// overlay ingress filter fatal: the node decides on the two whether it may
// start without the filter. A first start has no identity, and so no record.
func TestRunTellsTheJoinWhetherTheNodeLastRanInInterfaceMode(t *testing.T) {
	at := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	for _, c := range []struct {
		what  string
		write func(*state.Store)
		want  bool
	}{
		{"an identity and nothing else", func(*state.Store) {}, false},
		{"last up on an interface", func(s *state.Store) {
			if err := s.SaveMode(state.Mode{Interface: "6net0", NodeID: "node-1", At: at}); err != nil {
				t.Fatal(err)
			}
		}, true},
		{"last up in userspace mode", func(s *state.Store) {
			if err := s.SaveMode(state.Mode{NodeID: "node-1", At: at}); err != nil {
				t.Fatal(err)
			}
		}, false},
		{"no mode file, and a status on an interface", func(s *state.Store) {
			if err := s.SaveStatus(state.Status{WrittenAt: at, Interface: "6net0"}); err != nil {
				t.Fatal(err)
			}
		}, true},
	} {
		store := enrolledStore(t)
		c.write(store)
		allowed, spy := &spy{}, &spy{}
		opts := Options{StateDir: store.Dir, Interface: true, RequireIngressFilter: c.want}
		if err := Run(context.Background(), opts, spy.deps()); err != nil {
			t.Fatalf("%s: Run = %v", c.what, err)
		}
		if spy.joined.RanOnInterface != c.want || spy.joined.RequireIngressFilter != c.want {
			t.Errorf("%s: joined with RanOnInterface %v and RequireIngressFilter %v, want both %v",
				c.what, spy.joined.RanOnInterface, spy.joined.RequireIngressFilter, c.want)
		}
		if spy.joined.AllowUnfilteredInterface {
			t.Errorf("%s: joined as a node allowed to run without the filter, which nobody said", c.what)
		}

		// The switch that allows a start without the filter is carried as
		// it is given, and changes nothing of what is read of the last run.
		// In a state directory of its own: the run above has written down
		// how its stand-in for a node came up.
		store = enrolledStore(t)
		c.write(store)
		if err := Run(context.Background(), Options{StateDir: store.Dir, Interface: true, AllowUnfilteredInterface: true}, allowed.deps()); err != nil {
			t.Fatalf("%s, allowed to run without the filter: Run = %v", c.what, err)
		}
		if !allowed.joined.AllowUnfilteredInterface || allowed.joined.RequireIngressFilter || allowed.joined.RanOnInterface != c.want {
			t.Errorf("%s: joined with AllowUnfilteredInterface %v, RequireIngressFilter %v and RanOnInterface %v, want true, false and %v",
				c.what, allowed.joined.AllowUnfilteredInterface, allowed.joined.RequireIngressFilter, allowed.joined.RanOnInterface, c.want)
		}
	}

	dir := t.TempDir()
	if err := (&state.Store{Dir: dir}).SaveEnrollment(enrollment()); err != nil {
		t.Fatal(err)
	}
	first := &spy{}
	if err := Run(context.Background(), Options{StateDir: dir, Hostname: "relay-1", Interface: true}, first.deps()); err != nil {
		t.Fatal(err)
	}
	if first.joined.RanOnInterface {
		t.Error("a first start joined as a node that last ran in interface mode")
	}
}

// Once the node is up and has its identity, how it came up is written down,
// for the next start to read: on both doors. A node that came up in userspace
// mode is then not one that last ran in interface mode, whatever it wrote
// before.
func TestRunWritesDownTheModeTheNodeCameUpIn(t *testing.T) {
	// The reconnect door, over a record of interface mode.
	store := enrolledStore(t)
	if err := store.SaveMode(state.Mode{Interface: "6net0", NodeID: "node-1", At: time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)}); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	if err := Run(context.Background(), Options{StateDir: store.Dir}, (&spy{}).deps()); err != nil {
		t.Fatal(err)
	}
	// The spy's node is on no interface, as a userspace node is.
	if mode, err := store.LoadMode(); err != nil || mode.Interface != "" || mode.NodeID != "node-1" || mode.At.Before(start) {
		t.Fatalf("after a start in userspace mode the record is %+v, %v", mode, err)
	}
	if ran, _ := store.RanOnInterface(); ran {
		t.Error("a node that came up in userspace mode is still taken for one that last ran in interface mode")
	}

	// The first-start door: written under the identity the exchange earned.
	dir := t.TempDir()
	fresh := &state.Store{Dir: dir}
	if err := fresh.SaveEnrollment(enrollment()); err != nil {
		t.Fatal(err)
	}
	if err := Run(context.Background(), Options{StateDir: dir, Hostname: "relay-1"}, (&spy{}).deps()); err != nil {
		t.Fatal(err)
	}
	if mode, err := fresh.LoadMode(); err != nil || mode.NodeID != "node-1" {
		t.Fatalf("after a first start the record is %+v, %v", mode, err)
	}

	// And on an interface, its name.
	if err := store.SaveMode(state.Mode{Interface: "6net0", NodeID: "node-1", At: start}); err != nil {
		t.Fatal(err)
	}
	if ran, evidence := store.RanOnInterface(); !ran || !strings.Contains(evidence, "6net0") {
		t.Errorf("after coming up on 6net0: %v (%s)", ran, evidence)
	}
}

// Where a missing filter is to be fatal, a node stops when its filter is
// lost: no table of it in force and none put back, or unreadable for three
// checks running, which is what the filter says with Lost. Not for one that
// is out of place and not said to be lost: a table found gone for the moment
// a removal takes while the other is in force, or one unanswered read.
func TestARequiredFilterThatIsLostStopsTheNode(t *testing.T) {
	gone := tsnode.Ingress{Applies: true, Lost: true, Reason: "its table is gone, and it could not be put back: operation not permitted"}
	out := tsnode.Ingress{Applies: true, Reason: "its rules cannot be read: operation not permitted"}
	for _, c := range []struct {
		what    string
		require bool
		in      tsnode.Ingress
		lost    bool
	}{
		{"required, and lost", true, gone, true},
		{"required, and out of place for now", true, out, false},
		{"not required, and lost", false, gone, false},
		{"required, and in place", true, tsnode.Ingress{Applies: true, Installed: true, Tables: "both"}, false},
		{"required, with its second table only", true, tsnode.Ingress{Applies: true, Installed: true, Tables: "owned", Lacking: "the lock is held"}, false},
		{"required, on a node with no filter", true, tsnode.Ingress{}, false},
	} {
		err := ingressLost(c.require, c.in)
		if (err != nil) != c.lost {
			t.Errorf("%s: %v, want lost %v", c.what, err, c.lost)
		}
		if err != nil && (!errors.Is(err, ErrIngressFilterLost) || !strings.Contains(err.Error(), "operation not permitted")) {
			t.Errorf("%s: %v, want ErrIngressFilterLost saying why", c.what, err)
		}
	}
}

// A required filter that is lost ends the daemon with ErrIngressFilterLost
// whatever the daemon is doing then: spending its enrollment, which it keeps
// for the next start, or attending.
func TestARequiredFilterThatIsLostEndsRunAtAnyStage(t *testing.T) {
	was := watchIngress
	t.Cleanup(func() { watchIngress = was })
	watchIngress = func(_ enroll.IngressWatched, fn func(tsnode.Ingress)) {
		fn(tsnode.Ingress{Applies: true, Lost: true, Reason: "its table is gone"})
	}
	until := func(ctx context.Context) error { <-ctx.Done(); return ctx.Err() }

	t.Run("the exchange", func(t *testing.T) {
		dir := t.TempDir()
		store := &state.Store{Dir: dir}
		if err := store.SaveEnrollment(enrollment()); err != nil {
			t.Fatal(err)
		}
		deps := (&spy{}).deps()
		deps.Exchange = func(ctx context.Context, _ enroll.Env, _ *state.Store, _ Session) (state.Node, error) {
			return state.Node{}, until(ctx)
		}
		err := Run(t.Context(), Options{StateDir: dir, Hostname: "relay-1", Interface: true, RequireIngressFilter: true}, deps)
		if !errors.Is(err, ErrIngressFilterLost) {
			t.Errorf("Run = %v, want ErrIngressFilterLost", err)
		}
		if _, err := store.LoadEnrollment(); err != nil {
			t.Errorf("the enrollment is not there for the next start: %v", err)
		}
	})
	t.Run("attending", func(t *testing.T) {
		dir := t.TempDir()
		store := &state.Store{Dir: dir}
		if err := store.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred", HeadURL: "https://head.example", Hostname: "relay-1"}); err != nil {
			t.Fatal(err)
		}
		deps := (&spy{}).deps()
		deps.Attend = func(ctx context.Context, _ Options, _ Attendance) error { return until(ctx) }
		err := Run(t.Context(), Options{StateDir: dir, Interface: true, RequireIngressFilter: true}, deps)
		if !errors.Is(err, ErrIngressFilterLost) {
			t.Errorf("Run = %v, want ErrIngressFilterLost", err)
		}
	})
}

// The filter's status is there while the daemon runs and gone when Run has
// returned: no node is then behind what it says.
func TestTheFiltersStatusGoesWhenRunEnds(t *testing.T) {
	was := watchIngress
	t.Cleanup(func() { watchIngress = was })
	watchIngress = func(_ enroll.IngressWatched, fn func(tsnode.Ingress)) {
		fn(tsnode.Ingress{Applies: true, Installed: true, Tables: "both"})
	}
	store := enrolledStore(t)
	deps := (&spy{}).deps()
	attended := false
	deps.Attend = func(context.Context, Options, Attendance) error {
		attended = true
		if in, err := store.LoadIngress(); err != nil || !in.Installed {
			t.Errorf("while the daemon runs the filter's status is %+v, %v, want it installed", in, err)
		}
		return nil
	}
	if err := Run(t.Context(), Options{StateDir: store.Dir, Interface: true}, deps); err != nil || !attended {
		t.Fatalf("Run = %v, attended %v", err, attended)
	}
	if in, err := store.LoadIngress(); !errors.Is(err, state.ErrNoIngress) {
		t.Errorf("after Run the filter's status is %+v, %v, want none", in, err)
	}
}

// A daemon that ends because another 6net may run on its directory leaves the filter's
// status to that one, and writes none of its own after that.
func TestTheFiltersStatusIsLeftToAnother6net(t *testing.T) {
	was := watchIngress
	t.Cleanup(func() { watchIngress = was })
	var say func(tsnode.Ingress)
	watchIngress = func(_ enroll.IngressWatched, fn func(tsnode.Ingress)) { say = fn }
	for name, c := range map[string]struct {
		cause error
		stays bool
	}{
		"for another 6net": {ForAnother{Err: &state.HeldDirError{Dir: "/var/lib/6net", PID: 4711}}, true},
		"for a caller's":   {exitcodes.Wrap(exitcodes.Temporary, &state.HeldDirError{Dir: "/var/lib/another", PID: 4711}), false},
		"asked to":         {nil, false},
	} {
		t.Run(name, func(t *testing.T) {
			store := enrolledStore(t)
			theirs := state.IngressStatus{WrittenAt: time.Now(), Installed: true, Tables: "another's"}
			ctx, end := context.WithCancelCause(t.Context())
			defer end(nil)
			deps := (&spy{}).deps()
			deps.Attend = func(ctx context.Context, _ Options, _ Attendance) error {
				end(c.cause)
				<-ctx.Done()
				if err := store.SaveIngress(theirs); err != nil {
					t.Error(err)
				}
				say(tsnode.Ingress{Applies: true, Installed: true, Tables: "both"})
				if in, err := store.LoadIngress(); err != nil || (in.Tables == theirs.Tables) != c.stays {
					t.Errorf("as it ends the filter's status is %+v, %v", in, err)
				}
				return ctx.Err()
			}
			if err := Run(ctx, Options{StateDir: store.Dir, Interface: true}, deps); err != nil {
				t.Errorf("Run = %v", err)
			}
			in, err := store.LoadIngress()
			if c.stays && (err != nil || in.Tables != theirs.Tables) || !c.stays && !errors.Is(err, state.ErrNoIngress) {
				t.Errorf("after Run the filter's status is %+v, %v", in, err)
			}
		})
	}
}

// changing is a filter that is lost between the first question asked of it
// and the second, and tells its watcher, if it has one by then.
type changing struct {
	asked bool
	fn    func(tsnode.Ingress)
}

func (c *changing) state() tsnode.Ingress {
	return tsnode.Ingress{Applies: true, Installed: !c.asked, Lost: c.asked}
}

func (c *changing) change() {
	if !c.asked {
		c.asked = true
		if c.fn != nil {
			c.fn(c.state())
		}
	}
}

func (c *changing) Ingress() tsnode.Ingress { defer c.change(); return c.state() }

func (c *changing) WatchIngress(fn func(tsnode.Ingress)) { c.fn = fn; c.change() }

// A change in the filter while the daemon begins to watch it is told.
func TestAChangeAsTheWatchBeginsIsTold(t *testing.T) {
	var last tsnode.Ingress
	watchIngress(&changing{}, func(in tsnode.Ingress) { last = in })
	if !last.Lost {
		t.Errorf("the last state told is %+v, want the filter lost", last)
	}
}
