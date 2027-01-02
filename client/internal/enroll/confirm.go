package enroll

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// ErrGatewayUnconfirmed is a wait for the network to name its gateway that ended
// before it did. Nothing was sent to the gateway that was given.
var ErrGatewayUnconfirmed = errors.New("the network has not named its gateway, and nothing was sent to the one given")

const (
	// firstLook is how long a wait for the gateway is before it looks at the
	// network's map again, doubled each time up to mostLook. A look reads what
	// the engine holds, and sends nothing.
	firstLook = 250 * time.Millisecond
	mostLook  = 5 * time.Second

	// leastWait is how long a wait goes on at the least where the time by which it is
	// to end is past as it begins, or nearly. This machine's clock may be ahead, and
	// the gateway be named in the next map.
	leastWait = 5 * time.Second

	// markEvery is how often the mark of a wait is written again. It is less
	// than the 30 seconds that a reader is promised (state.StateGatewayUnconfirmed),
	// so that a write that is late is within them.
	markEvery = 25 * time.Second
)

// GatewayWait is what a caller has to say of a wait for the gateway
// (ConfirmGateway). Every field may be left out.
type GatewayWait struct {
	// Say is told, once, that there is a wait, and told of a gateway at another
	// address than the one given. Nil is what WithLog was given.
	Say func(format string, args ...any)
	// ExpiresAt is when what the caller is about to hand over runs out, for one
	// that has an identity and presents an enrollment with it. Env.ExpiresAt is
	// for a machine that has none yet.
	ExpiresAt time.Time
	// Enrollments is what a daemon's status says of them (state.Status).
	Enrollments *state.EnrollmentsStatus
	// Passed says that the state directory is another program's by now, so that
	// nothing more is written there. Nil is that it never is.
	Passed func() bool
}

type waitKey struct{}

// WithGatewayWait has a wait for the gateway under ctx go by wait.
func WithGatewayWait(ctx context.Context, wait GatewayWait) context.Context {
	return context.WithValue(ctx, waitKey{}, wait)
}

// GatewayWaitOf is what WithGatewayWait was given for ctx, with what was left out
// filled in.
func GatewayWaitOf(ctx context.Context) GatewayWait {
	wait, _ := ctx.Value(waitKey{}).(GatewayWait)
	if wait.Say == nil {
		wait.Say, _ = ctx.Value(logKey{}).(func(string, ...any))
	}
	if wait.Say == nil {
		wait.Say = func(string, ...any) {}
	}
	if wait.Passed == nil {
		wait.Passed = func() bool { return false }
	}
	return wait
}

// ConfirmGateway is where this node may reach 6net, before it has sent 6net
// anything. Until a node has applied a config document, which comes from 6net
// itself, the address it has for the gateway is one that was written down or
// handed over. So the address is held to what the head's network map names as the
// platform's gateway (tsnode.Node.NamedGateways), and neither the credential nor
// the nonce goes to any other:
//
//   - the map names the address that was given: that is it;
//   - the map names only others, in organizations the node is in: one of them, and
//     one in the organization of the address given where there is one. The port and
//     the roots stay the ones given, and what verifies is still the roots;
//   - the map names none: this waits and looks again, and never falls back on the
//     address given.
//
// The wait ends with ErrGatewayUnconfirmed when ctx does, which the error is too,
// with its cause; when the head removes the node; and, with
// exitcodes.MaterialExpired, when what the caller has to hand over has run out:
// Env.ExpiresAt for a node with no identity, and GatewayWait.ExpiresAt. The map is
// looked at before the time is, and the time ends no wait that has lasted less than
// leastWait: a gateway that is named as this starts, or soon after, is used whatever
// this machine's clock says. Neither time is asked about a node that has its
// identity and presents only that.
//
// While it waits it says so, once in the log, and in the state directory's status
// (state.StateGatewayUnconfirmed), which the caller has to hold.
//
// A node that has applied a document uses the address it was given. So does a
// connector built for development that is given a loopback address, where there is
// no gateway and no overlay in between (Direct): a release is not built as one,
// and refuses such an address (Pinned).
func ConfirmGateway(ctx context.Context, env Env, identity state.Node, node *tsnode.Node) (netip.AddrPort, error) {
	if env.StateDir != "" && !GatewayWaitOf(ctx).Passed() {
		if err := (&state.Store{Dir: env.StateDir}).ClearUnconfirmed(); err != nil {
			GatewayWaitOf(ctx).Say("could not take back that an earlier program waited for the gateway: %v", err)
		}
	}
	if !Unproven(identity) || !env.GatewayAddr.IsValid() || Direct(env.GatewayAddr) {
		return env.GatewayAddr, nil
	}
	// What cannot be used at any address is not waited for.
	if _, _, _, err := Pinned(env.GatewayAddr, trusted(env, identity), env.GatewayInsecure); err != nil {
		return netip.AddrPort{}, err
	}
	ctx, stop := node.UntilRevoked(ctx)
	defer stop()
	return confirm(ctx, env, identity, node.NamedGateways)
}

// Unproven says whether a node has applied no config document: it has no identity,
// or has one that says so.
func Unproven(identity state.Node) bool {
	return identity.NodeID == "" && identity.NodeCredential == "" || identity.LastRevision == state.NoRevision
}

// trusted is the roots a node verifies the gateway with as it starts.
func trusted(env Env, identity state.Node) string {
	if identity.CAPEM != "" {
		return identity.CAPEM
	}
	return env.GatewayCA
}

func confirm(
	ctx context.Context, env Env, identity state.Node, named func(context.Context) ([]netip.Addr, error),
) (netip.AddrPort, error) {
	wait := GatewayWaitOf(ctx)
	expires := wait.ExpiresAt
	if expires.IsZero() && identity.NodeID == "" && identity.NodeCredential == "" {
		expires = env.ExpiresAt
	}
	ends := expires
	if least := time.Now().Add(leastWait); !expires.IsZero() && expires.Before(least) {
		ends = least
	}

	var mark *UnconfirmedMark
	defer func() {
		if mark != nil {
			mark.End()
		}
	}()
	for look := firstLook; ; look = min(2*look, mostLook) {
		addresses, err := named(ctx)
		if at, ok := among(addresses, env.GatewayAddr.Addr()); ok {
			if at != env.GatewayAddr.Addr() {
				wait.Say("the network names its gateway at %s, and not at the %s written here: using that, with the certificate roots already given", at, env.GatewayAddr.Addr())
			}
			return netip.AddrPortFrom(at, env.GatewayAddr.Port()), nil
		}
		if ctx.Err() != nil {
			return netip.AddrPort{}, unconfirmed(ctx)
		}
		left := look
		if !expires.IsZero() {
			if left = min(look, time.Until(ends)); left <= 0 {
				return netip.AddrPort{}, exitcodes.Wrap(exitcodes.MaterialExpired, fmt.Errorf(
					"%w; what this machine was given to enroll with expired at %s, so enroll again",
					ErrGatewayUnconfirmed, expires.UTC().Format(time.RFC3339),
				))
			}
		}
		if mark == nil {
			wait.Say("%s", overlayhttp.WaitingForGateway)
			mark = MarkUnconfirmed(&state.Store{Dir: env.StateDir}, "", wait)
		}
		mark.Placeless(errors.Is(err, tsnode.ErrNoAddress))
		_ = pause(ctx, left) // ctx is asked about after the next look.
	}
}

// among is the gateway to use of the ones named, for a node that was given one at
// kept: that one, or the lowest in its organization, or the lowest.
func among(named []netip.Addr, kept netip.Addr) (netip.Addr, bool) {
	if len(named) == 0 {
		return netip.Addr{}, false
	}
	if slices.Contains(named, kept) {
		return kept, true
	}
	named = slices.SortedFunc(slices.Values(named), netip.Addr.Compare)
	if org, err := tsnode.OrgPrefix(kept); err == nil {
		if i := slices.IndexFunc(named, org.Contains); i >= 0 {
			return named[i], true
		}
	}
	return named[0], true
}

// waitEnded is ErrGatewayUnconfirmed, the error of the context that ended the wait,
// and why that ended.
type waitEnded struct{ ended, cause error }

func (e waitEnded) Error() string   { return ErrGatewayUnconfirmed.Error() + ": " + e.cause.Error() }
func (e waitEnded) Unwrap() []error { return []error{ErrGatewayUnconfirmed, e.cause, e.ended} }

func unconfirmed(ctx context.Context) error {
	err := waitEnded{ended: ctx.Err(), cause: context.Cause(ctx)}
	if errors.Is(err.cause, tsnode.ErrNodeRevoked) {
		return exitcodes.Wrap(exitcodes.EnrollRefused, err)
	}
	return err
}

// UnconfirmedMark keeps the word that 6net's gateway is not confirmed in a state
// directory's status, for as long as that is so.
//
// Each of its calls is done once the disk has answered, and so takes as long as the
// disk does. End has to: what is written after it, by whoever has the directory next
// to say something in, would be written over by a write of this one's that came late.
type UnconfirmedMark struct {
	store  *state.Store
	aside  *state.SetAside
	reason string
	wait   GatewayWait

	mu        sync.Mutex
	placeless bool

	end, ended chan struct{}
}

// MarkUnconfirmed writes the word now and again until End, which has to be called.
// reason is state.Status.GatewayReason, or nothing. What could not be written is
// said, and stops nothing.
func MarkUnconfirmed(store *state.Store, reason string, wait GatewayWait) *UnconfirmedMark {
	m := &UnconfirmedMark{store: store, reason: reason, wait: wait, end: make(chan struct{}), ended: make(chan struct{})}
	if store.Dir != "" && !wait.Passed() {
		aside, err := store.SetStatusAside()
		if err != nil {
			wait.Say("could not read the status to write down that the gateway is not confirmed: %v", err)
		}
		m.aside = aside
	}
	if m.aside == nil {
		close(m.ended)
		return m
	}
	m.write()
	go func() {
		defer close(m.ended)
		again := time.NewTicker(markEvery)
		defer again.Stop()
		for {
			select {
			case <-m.end:
				return
			case <-again.C:
				m.mu.Lock()
				m.write()
				m.mu.Unlock()
			}
		}
	}()
	return m
}

// Placeless has the status say, while yes, that the device has no place in any
// organization (state.StateNoPlace): with no address it has nothing to confirm a
// gateway by. A machine with no identity has no such word, and keeps this one.
func (m *UnconfirmedMark) Placeless(yes bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.aside == nil || m.placeless == yes {
		return
	}
	if yes {
		if _, err := m.store.LoadNode(); err != nil {
			return
		}
		// The word for it is made from the daemon's last status.
		if err := m.aside.PutBack(); err != nil {
			m.wait.Say("could not put the status back: %v", err)
		}
	}
	m.placeless = yes
	m.write()
}

func (m *UnconfirmedMark) write() {
	if m.wait.Passed() {
		return
	}
	var err error
	if m.placeless {
		err = m.store.MarkWaiting(time.Now(), version.Connector, m.wait.Enrollments)
	} else {
		err = m.aside.Mark(time.Now(), version.Connector, m.reason, m.wait.Enrollments)
	}
	if err != nil {
		m.wait.Say("could not write down that the gateway is not confirmed: %v", err)
	}
}

// End stops the writing and makes the status what it was before. Nothing is
// written once it has returned.
func (m *UnconfirmedMark) End() {
	close(m.end)
	<-m.ended
	if m.aside == nil || m.wait.Passed() {
		return
	}
	if err := m.aside.PutBack(); err != nil {
		m.wait.Say("could not take back that the gateway is not confirmed: %v", err)
	}
}
