package tsnode

import (
	"errors"
	"fmt"
	"log"
	"os"
	"strings"
	"sync"

	"tailscale.com/net/tsaddr"

	"github.com/sho/6net/client/internal/overlayingress"
)

// The overlay ingress filter: in interface mode on Linux, traffic for the
// overlay's addresses, or from them, is accepted only from the overlay
// interface and from this machine itself (internal/overlayingress). The
// engine's packet filter is the policy for what crosses the TUN; this is the
// rule for every other interface. NetfilterMode stays off (engine.go): this
// is a table of our own, with nothing of the engine's or of an installed
// Tailscale's in it.
//
// It is installed before the TUN exists and removed after the engine has
// taken the node's addresses off it (Node.Close), by CleanUp after a stop
// that did not get that far, and replaced at the next start.
//
// A refusal that may pass is waited out first, for up to ten seconds and
// before the interface is made: one request the kernel did not answer, or
// the lock held for the moment a preflight takes. The node says that it is
// waiting, and has no overlay interface while it does.
//
// Where the filter still cannot be installed (a kernel without nf_tables or
// no permission to use it; and, on a kernel without table owners, a table of
// its name that is somebody else's or its lock held by another process), a
// node starts in one case only: it last came up in interface mode
// (Options.RanOnInterface). Refusing would take a machine off the overlay
// that may be reachable no other way. It says so in its log and in its
// status at every start, and goes on trying, every second, so that the node
// is not left without the filter until it is restarted. When the filter goes
// in, that is said too.
//
// Every other start is refused. A first join, because a node that has never
// run can run in userspace mode and nobody is yet relying on it. And a node
// that has its identity and did not last come up in interface mode: it
// joined, or has been running, in userspace mode, and being started in
// interface mode now is a change of mode, not a restart. Having an identity
// is not having run in interface mode. Options.RequireIngressFilter refuses
// the one case that is left. Options.AllowUnfilteredInterface starts a node
// that has joined whatever is known of how it last ran: it is a person
// saying that the node did run in interface mode, where no record does.
//
// The filter is given the interface's own file to hold (ingressGuard.hold),
// so that in a process that ends without closing the interface goes before
// the table that goes with the process.
//
// On a kernel with table owners (Linux 5.12 and later) the filter has a
// second table that needs neither the lock nor the first table's name, so a
// node there is in place with that table where the first is refused, and
// says which it has.
//
// The filter is about the overlay's range, so nothing outside that range is
// put on the interface in the first place: see overlayonly.go.
//
// What the filter has to say goes to Options.Warnf, not to Logf: Logf is the
// library's chatter, which a caller may drop, and a filter that is missing is
// not chatter. With no Warnf it goes to the process's standard logger.

// ErrNoIngressFilter is a start in interface mode refused on a system where
// the overlay ingress filter cannot be installed: a first join, a node that
// did not last run in interface mode, and any node that is set to run only
// behind the filter.
var ErrNoIngressFilter = errors.New("interface mode is refused")

// ErrIngressFilterAwaited is the ErrNoIngressFilter of a node that has joined
// and is set to run only behind the filter. Nothing is wrong with how it was
// started, and a machine is not to stay off the overlay for good because the
// filter could not be installed at one start: whoever supervises the node
// starts it again (enroll's upRefusal), and it is up once the filter can be.
var ErrIngressFilterAwaited = errors.New("it has joined, and comes up at the first start at which the filter can be installed")

// Ingress is the overlay ingress filter as a node has it.
type Ingress struct {
	// Applies is false where there is no such filter: userspace mode, and
	// every system but Linux. The rest is then zero.
	Applies bool
	// Installed, and why not when it is not.
	Installed bool
	Reason    string
	// StartedWithout says, of a filter that is not installed, why the node
	// was started without it: it last ran in interface mode, or it was told
	// to (Options.AllowUnfilteredInterface). Empty where the node started
	// behind the filter, and while the filter is in.
	StartedWithout string
	// Lost says, of a filter that is not installed, that it is known to be
	// out and not coming back by itself (overlayingress.State.Lost): what
	// a node that runs only behind the filter stops on. One found out of
	// place for the moment a removal takes is not lost.
	Lost bool
	// Tables is which of its two tables the filter is in place with
	// (overlayingress.TablesBoth, TablesOwned or TablesFirst), and Lacking
	// why one of them is not there, where the kernel has both to give.
	Tables  string
	Lacking string
	// The packets the rules have dropped since this node started: those to
	// the overlay's range, those from it, and ICMPv6 errors about either,
	// that arrived on another interface; and those for the overlay's range
	// that were leaving by another. And how often the rules were found
	// missing or changed and were put back.
	DroppedToOverlay, DroppedFromOverlay, DroppedAboutOverlay, DroppedLeaving, Restored uint64
}

// Ingress reads the overlay ingress filter's state from the kernel.
func (n *Node) Ingress() Ingress {
	if n == nil {
		return Ingress{}
	}
	return n.ingress.state()
}

// WatchIngress has fn called with the filter's state after each change in
// it: found missing or changed, put back, or not. Each is also said to
// Options.Warnf. One fn at a time; it is not called where there is no filter.
func (n *Node) WatchIngress(fn func(Ingress)) {
	if n == nil || n.ingress == nil {
		return
	}
	n.ingress.watch(fn)
}

// ingressGuard is the filter, or the reason there is none.
type ingressGuard struct {
	filter *overlayingress.Filter
	reason string
	// because is why the node was started without the filter, where it was.
	because string
	warnf   func(string, ...any)

	closing  sync.Once
	closeErr error
}

// The package's entry points, held in variables so a test can stand in a
// system that has no filter, or one that refuses it.
var (
	ingressSupported = overlayingress.Supported
	installIngress   = overlayingress.Install
	retryIngress     = overlayingress.Retry
	removeIngress    = overlayingress.Remove
	closeIngress     = (*overlayingress.Filter).Close
)

// warnTo is where the filter's state is said: warnf, or the process's
// standard logger where the caller gave none. Never nowhere.
func warnTo(warnf func(string, ...any)) func(string, ...any) {
	if warnf != nil {
		return warnf
	}
	return log.Printf
}

// guardIngress installs the filter for the interface named tun, or decides
// what its absence means: see the comment at the top of this file. It
// returns nil, and no error, where there is no such filter.
func guardIngress(opts Options, tun string) (*ingressGuard, error) {
	if opts.RequireIngressFilter && opts.AllowUnfilteredInterface {
		return nil, fmt.Errorf("tsnode: %w: a node is set to run only behind the overlay ingress filter, or allowed to run without it, and not both", ErrNoIngressFilter)
	}
	if !ingressSupported {
		return nil, nil
	}
	warnf := warnTo(opts.Warnf)
	filter, err := installIngress(tun, tsaddr.TailscaleULARange(), warnf)
	if err == nil {
		return &ingressGuard{filter: filter, warnf: warnf}, nil
	}
	// Without the package's own words for it, which ours repeat.
	why := strings.TrimPrefix(err.Error(), overlayingress.ErrUnavailable.Error()+": ")
	name := opts.Product.Resolve().Name
	because := "it last ran in interface mode and may be reachable no other way"
	switch {
	case opts.RequireIngressFilter:
		refused := fmt.Errorf("tsnode: %w: the overlay ingress filter cannot be installed (%s), and this node is set to run only behind it", ErrNoIngressFilter, why)
		// One that presents a key, and is not known to have run in interface
		// mode, is a first join, as below. A filter that was asked for
		// wrongly is asked for as wrongly at the next start.
		if (opts.AuthKey == "" || opts.RanOnInterface) && errors.Is(err, overlayingress.ErrUnavailable) {
			return nil, fmt.Errorf("%w: %w", refused, ErrIngressFilterAwaited)
		}
		return nil, refused
	case opts.AuthKey != "" && !opts.RanOnInterface:
		// A first join. One that presents its key at every start and is
		// known to have run in interface mode is not that.
		also := ""
		if opts.AllowUnfilteredInterface {
			also = ". --allow-unfiltered-interface starts a node that has joined, and joins none"
		}
		return nil, fmt.Errorf("tsnode: %w: the overlay ingress filter cannot be installed (%s). "+
			"Without it a node is not joined in interface mode: join with --userspace, and start it with `%s serve --userspace` every time after%s",
			ErrNoIngressFilter, why, name, also)
	case !opts.RanOnInterface && !opts.AllowUnfilteredInterface:
		found := opts.LastMode
		if found == "" {
			found = "there is no record of how it last ran"
		}
		return nil, fmt.Errorf("tsnode: %w: the overlay ingress filter cannot be installed (%s), and nothing says this node last ran in interface mode: %s. "+
			"If it has run in userspace mode, start it that way, with `%s serve --userspace`. "+
			"If it did run in interface mode, mend what stops the filter, which is said above, and start it again. "+
			"Failing both, `%s serve --allow-unfiltered-interface` starts it in interface mode without the filter",
			ErrNoIngressFilter, why, found, name, name)
	case !opts.RanOnInterface:
		because = "it was told to (--allow-unfiltered-interface), whatever is known of how it last ran"
	}
	warnf("WARNING: the overlay ingress filter is not installed (%s): traffic for the overlay's addresses is accepted from every interface, not only the overlay's. "+
		"This node is started without it because %s", why, because)
	guard := &ingressGuard{reason: why, because: because, warnf: warnf}
	if errors.Is(err, overlayingress.ErrUnavailable) {
		// Tried again for as long as the node runs. Anything else is a
		// filter that was asked for wrongly, which no retry mends.
		guard.filter = retryIngress(tun, tsaddr.TailscaleULARange(), warnf, err)
	}
	return guard, nil
}

// hold has the filter keep the overlay interface, by its own file, until
// after the filter's second table in a process that is killed
// (overlayingress.Filter.Hold). It is safe on a nil guard, and does nothing
// where there is no filter.
func (g *ingressGuard) hold(tun *os.File) error {
	if g == nil || g.filter == nil {
		return nil
	}
	return g.filter.Hold(tun)
}

func (g *ingressGuard) state() Ingress {
	if g == nil {
		return Ingress{}
	}
	if g.filter == nil {
		// Asked for wrongly, and never tried again.
		return Ingress{Applies: true, Reason: g.reason, StartedWithout: g.because, Lost: true}
	}
	return g.of(g.filter.State())
}

// of is the filter's state as the node says it: with why the node was
// started without the filter, for as long as the filter is not in.
func (g *ingressGuard) of(s overlayingress.State) Ingress {
	startedWithout := ""
	if !s.Installed {
		startedWithout = g.because
	}
	return Ingress{
		Applies: true, Installed: s.Installed, Reason: s.Reason, Lost: s.Lost,
		StartedWithout: startedWithout,
		Tables:         s.Tables, Lacking: s.Lacking,
		DroppedToOverlay: s.ToOverlay, DroppedFromOverlay: s.FromOverlay,
		DroppedAboutOverlay: s.AboutOverlay, DroppedLeaving: s.Leaving, Restored: s.Restored,
	}
}

func (g *ingressGuard) watch(fn func(Ingress)) {
	if g.filter == nil {
		return
	}
	if fn == nil {
		g.filter.Watch(nil)
		return
	}
	g.filter.Watch(func(s overlayingress.State) { fn(g.of(s)) })
}

// close removes the filter, once: every call returns when it is gone, with
// the same error if it could not be removed, and that is said to warnf the
// one time. It is safe on a nil guard.
func (g *ingressGuard) close() error {
	if g == nil || g.filter == nil {
		return nil
	}
	g.closing.Do(func() {
		if g.closeErr = closeIngress(g.filter); g.closeErr != nil {
			g.warnf("the overlay ingress filter could not be removed, and is left in place: %v", g.closeErr)
		}
	})
	return g.closeErr
}

// removeLeftoverIngress removes the filter a node that stopped without
// closing left for the interface named tun. One a running node is keeping is
// not a leftover: it is left where it is, and that node removes it when it
// stops.
func removeLeftoverIngress(logf func(string, ...any), tun string) error {
	err := removeIngress(tun)
	if errors.Is(err, overlayingress.ErrBusy) {
		logf("tsnode: the overlay ingress filter is left in place: %v", err)
		return nil
	}
	return err
}
