package enroll

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"path/filepath"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// Join brings this node up on the overlay with its single-use pre-auth key,
// and leaves it able to dial.
//
// Three things happen and the order is not free:
//
//  1. tsnode.Up presents the key and blocks until the netmap arrives, which is
//     the moment the head has decided what addresses this node holds;
//  2. those addresses are adopted as grants, because the exchange has to be
//     dialled from one of them and the config document that would name them
//     properly is what the exchange earns;
//  3. nothing else. The node serves nothing until it holds a config document,
//     so there is no listener to bind here.
//
// tsnet keeps its own state in state.TSNetDir beside the connector's own files,
// never among them: one is the library's to write and the other is ours, and a
// library that tidied up its directory would take the node's credential with
// it.
//
// The returned Node owns its tsnet server; Close shuts the whole node down.
func Join(ctx context.Context, env Env, logf func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
	return JoinWith(ctx, env, logf, nil, nil)
}

// up is tsnode.Up. A test puts an engine of its own here: one that comes up
// with no address without failing is interface mode's, which needs root.
var up = tsnode.Up

// JoinOrWait is Join for a node that waits where the head gives it no overlay
// address, which is a device with no place in any organization, instead of
// failing with tsnode.ErrNoAddress. Only the daemon does: a command that joins
// for a moment has nobody to wait for.
//
// noAddress is tsnode.Options.NoAddress: it says so, waits, and answers false
// to give up. A nil one is Join. The wait ends too when the head removes the
// node, with what Join answers a removed node.
func JoinOrWait(
	ctx context.Context, env Env, logf func(string, ...any), noAddress func(context.Context) bool,
) (*tsnode.Node, []netip.Addr, error) {
	return JoinWith(ctx, env, logf, nil, noAddress)
}

// JoinWith is JoinOrWait with somewhere for the node to say what an operator
// has to read (tsnode.Options.Warnf): logf is the library's chatter, which
// callers drop, and warnf is not. Nil is the process's standard logger.
//
// The engine of a join that failed may still be closing when this returns. What
// must not be given to another node before it is down is let go with
// tsnode.AfterFailed. A panic that passes through, as one of noAddress, finds the
// node closed, or still closing after tsnode.CloseLimit, and AfterClosing is for that.
func JoinWith(
	ctx context.Context, env Env, logf, warnf func(string, ...any), noAddress func(context.Context) bool,
) (joined *tsnode.Node, _ []netip.Addr, reterr error) {
	opts := options(env, logf, noAddress)
	opts.Warnf = warnf
	node, err := up(ctx, opts)
	if err != nil {
		return nil, nil, upRefusal(err)
	}
	defer func() {
		if joined == nil && reterr == nil {
			node.CloseInPanic(opts.Dir) // as of noAddress
		}
	}()

	addresses, err := node.AdoptAddresses(ctx)
	if noAddress != nil && errors.Is(err, tsnode.ErrNoAddress) {
		// Interface mode, which comes up with no address. Userspace mode has
		// done its waiting in Up.
		addresses, err = awaitAddresses(ctx, node, noAddress)
	}
	if err != nil {
		node.Close()
		return nil, nil, node.WhileClosing(err)
	}

	return node, addresses, nil
}

// AfterClosing runs letGo, which lets go of what the node on stateDir needs to itself,
// once no engine is closing there that a join has not told the caller of, by a node or
// by an error. So it is for a caller that has neither, because a panic passed through
// the join (tsnode.AfterClosing). stateDir is Env.StateDir, as it was written there.
func AfterClosing(stateDir string, letGo func()) {
	tsnode.AfterClosing(engineDir(stateDir), letGo)
}

// engineDir is where the engine of the node on stateDir keeps what it has.
func engineDir(stateDir string) string { return filepath.Join(stateDir, state.TSNetDir) }

// awaitAddresses asks a node that is up for its addresses until it has one,
// noAddress gives up, or the head removes the node.
func awaitAddresses(
	ctx context.Context, node *tsnode.Node, noAddress func(context.Context) bool,
) ([]netip.Addr, error) {
	ctx, stop := node.UntilRevoked(ctx)
	defer stop()

	for {
		if !noAddress(ctx) {
			if errors.Is(context.Cause(ctx), tsnode.ErrNodeRevoked) {
				return nil, upRefusal(fmt.Errorf("tsnode: joining: %w", tsnode.ErrNodeRevoked))
			}
			return nil, fmt.Errorf("tsnode: %w", tsnode.ErrNoAddress)
		}
		addresses, err := node.AdoptAddresses(ctx)
		if !errors.Is(err, tsnode.ErrNoAddress) {
			return addresses, err
		}
	}
}

// options is what Join asks of tsnode.Up for env: everything about the node
// that this start decides, on the path that waits for an address (noAddress)
// as on the one that does not.
func options(env Env, logf func(string, ...any), noAddress func(context.Context) bool) tsnode.Options {
	return tsnode.Options{
		Product: env.Product, ControlURL: env.HeadURL,
		AuthKey:   env.PreauthKey,
		Hostname:  env.Hostname,
		Dir:       engineDir(env.StateDir),
		Ephemeral: env.Ephemeral,
		Interface: env.Interface,
		NoAddress: noAddress,
		Logf:      logf,

		LeaveWithdrawnOpen: env.LeaveWithdrawnOpen,

		RanOnInterface:           env.RanOnInterface,
		LastMode:                 env.LastMode,
		RequireIngressFilter:     env.RequireIngressFilter,
		AllowUnfilteredInterface: env.AllowUnfilteredInterface,
	}
}

// upRefusal names the exit code for the refusals Up can make that a
// restart would only repeat.
//
// Interface mode started without root is Usage: the command is wrong, not the
// moment, and the units list Usage among the codes a supervisor must not
// restart into. Left as Temporary it would be retried every two seconds. A
// first join in interface mode on a system that cannot install the overlay
// ingress filter is the same: the mode is wrong for this machine. So is one on a
// system whose IPv6 cannot be used.
//
// A node that has joined and is set to run only behind that filter is
// Temporary where the filter cannot be installed: the supervisor goes on
// starting it, and it is back once the filter can be.
//
// A head that no longer holds this node's identity is EnrollRefused, which is
// the code a revoked node's exchange already gets, because it is the same fact
// and the same remedy: the mothership does not recognise this node, a restart
// will not change that, and only a person minting a new enrollment can. The unit files list that code among the ones
// systemd must not restart into (internal/supervise), so a stale state
// directory stops the service instead of knocking on the head every two
// seconds forever.
//
// A head that answers the first poll with "node not found" is the same fact
// found a moment later, and the same code.
//
// An engine state that holds no identity to start on in interface mode is the
// same remedy, and the same code.
//
// Everything else Up can fail with stays retryable and comes back as Temporary,
// because everything else — a head that is down, a network that is not up yet —
// is fixed by starting again.
func upRefusal(err error) error {
	if errors.Is(err, tsnode.ErrIngressFilterAwaited) {
		return exitcodes.Wrap(exitcodes.Temporary, err)
	}
	if errors.Is(err, tsnode.ErrNeedsRoot) || errors.Is(err, tsnode.ErrNoIngressFilter) || errors.Is(err, tsnode.ErrNoIPv6) {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}
	if errors.Is(err, tsnode.ErrRejoinRefused) || errors.Is(err, tsnode.ErrNodeRevoked) || errors.Is(err, tsnode.ErrEngineState) {
		return exitcodes.Wrap(exitcodes.EnrollRefused, err)
	}
	return err
}

// Revoked returns the error a joined session ends with when this device was
// revoked, and nil when it ended for any other reason. ctx is the one the
// session ran on (tsnode.Node.UntilRevoked), and err what it returned.
//
// There are two ways to learn it and either may come first. The head says so
// on its next poll, which ends ctx. The config channel says so, which is err:
// with a 401 node_revoked, or with the 403 unknown_peer that 6net answers a
// node with once it is revoked, because the address is looked up before the
// credential and a revoked node's address names nothing. The config channel
// cannot say either once the head has taken the overlay path to the gateway
// away.
//
// An unknown_peer reaches here only as the config loop's last word. The
// daemon's loop has by then asked every other gateway this node could have a
// grant through, and each said the same (serve's failover). It is also what a
// node that has lost every organization it was in is told, and the remedy is
// the same one: enrol again.
func Revoked(ctx context.Context, err error) error {
	switch {
	case errors.Is(err, tsnode.ErrNodeRevoked), config.UnknownPeer(err):
		return exitcodes.Wrap(exitcodes.EnrollRefused, fmt.Errorf("%w (%w)", tsnode.ErrNodeRevoked, err))
	case errors.Is(context.Cause(ctx), tsnode.ErrNodeRevoked):
		return exitcodes.Wrap(exitcodes.EnrollRefused, tsnode.ErrNodeRevoked)
	default:
		return nil
	}
}

// MarkRevoked writes down that this device was revoked, for `6net status`.
// Failing to is a line in the log: the exit says the same.
func MarkRevoked(store *state.Store, logf func(string, ...any)) {
	if err := store.MarkRevoked(time.Now(), version.Connector); err != nil {
		logf("could not write down that this device was revoked: %v", err)
	}
}

// Dialer is the dial every call to 6net is made through, for a client made
// for the gateway at that address: the destination decides the organization,
// and the source is pinned to this node's own address in it.
//
// Primary-source dialling is what this prevents. A node holding grants in two
// organizations has one primary address, and a connection to the second
// organization's gateway leaving from the first organization's address is
// dropped by that gateway's packet filter with no error and an eight-second
// timeout.
//
// The connection to gateway is the node's own channel to the platform, and is
// not held to the node's rules (tsnode.Node.DialGateway). A connection to any
// other address is: the client this dial is under is handed to embedding
// programs (serve.Binding.HTTP), and a request one of them makes with it to a
// peer is a connection like any other the node opens.
func Dialer(node *tsnode.Node, gateway netip.AddrPort) func(context.Context, string, string) (net.Conn, error) {
	return func(ctx context.Context, network, address string) (net.Conn, error) {
		if network != "tcp" && network != "tcp4" && network != "tcp6" {
			return nil, fmt.Errorf("enroll: the overlay carries tcp, not %q", network)
		}

		dst, err := netip.ParseAddrPort(address)
		if err != nil {
			return nil, fmt.Errorf("enroll: %q is not an overlay address and port: %w", address, err)
		}

		// DialGateway and not DialInOrg for the gateway this dial was made
		// for, and for nothing else: that one connection is never closed for
		// want of a rule.
		if dst == gateway {
			return node.DialGateway(ctx, dst)
		}
		return node.DialInOrg(ctx, dst)
	}
}
