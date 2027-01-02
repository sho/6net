// Command 6net-gateway runs 6net's platform gateway: a platform-owned machine
// node that terminates TLS on the overlay and forwards what arrives to the
// control plane's overlay listener over the deploy's docker network.
//
// It is a separate binary from the user CLI (cmd/6net) on purpose. The gateway
// is configured entirely by OVERLAY_* environment variables a deploy sets, runs
// only inside a container, and has nothing to say to a person at a terminal;
// the CLI a customer installs should not carry a door that is only ever the
// platform's to open.
//
// The runtime is the one Gentility's connector runs as `connector gateway`
// (node/cmd/connector/gateway.go), ported onto this module's own packages so
// 6net can run its gateway with no dependency on gentility-core.
package main

import (
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
	"github.com/sho/6net/client/internal/traffic"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// name is what this binary calls itself in every line it prints.
const name = "6net-gateway"

const synopsis = name + " [--verbose] [--version]"

const about = `
Runs 6net's platform gateway. Configuration is entirely environment:

  OVERLAY_HEAD_URL         the head's control URL (required)
  OVERLAY_HOSTNAME         the tailnet hostname to join as (required)
  OVERLAY_STATE_DIR        where the gateway's identity lives (required)
  OVERLAY_UPSTREAM         the control plane's overlay listener, http://host:port (required)
  OVERLAY_INGRESS_SECRET   the secret the control plane also holds (required)
  OVERLAY_LEASE_ADDR       where the lease API listens, never an overlay address (required)
  OVERLAY_LEASE_ORG_SLOTS  how many of the 64 lease slots one organization's services may hold (32)
  OVERLAY_LEASE_SILENCE    how long a lease may go nowhere before it is closed (10m)
  OVERLAY_PREAUTH_KEY      first boot only, with OVERLAY_ENROLLMENT_ID and OVERLAY_NONCE

After the first boot the state directory is the identity, and the three
one-shot variables may be unset.
`

func main() {
	os.Exit(underSignals(func(ctx context.Context) int {
		return run(ctx, os.Args[1:], os.Stdout, os.Stderr)
	}))
}

// underSignals runs f on a context that SIGINT or SIGTERM ends, and answers
// what f answers.
//
// The signals stay taken until the process is gone. A second one, from whoever
// tired of waiting, therefore ends nothing: f is on its way out already, its
// way out is bounded (drain), and it ends with the node being closed. Nor does
// one that comes once f has returned, and the gateway ends with f's code. What
// stops a gateway that will not stop is SIGKILL, as it always was.
func underSignals(f func(context.Context) int) int {
	ctx, _ := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)

	return f(ctx)
}

// drain is the gateway's last step before its node is closed. It ends the
// gateway's context, if nothing has yet, closes the leases that are open
// (leases, which answers how many there were), and waits for the inbound door
// to have closed every connection it accepted (gateway.Listen), which takes
// it gateway.InboundGrace at most.
//
// Closing the node first is what the gateway used to do. A device's poll, or
// a report it was part-way through, then got neither an answer nor a close,
// and the device found out when its own request ran out. A lease was worse
// off: its caller was told at once, by the process ending, and the service at
// the far end was told nothing and held its end until its own timers gave up.
//
// The leases are closed first, before the wait, because their close is a
// packet the node has to send and the wait is the time it has to send it in.
// Where a lease was open the node therefore stays up for linger at least,
// door or no door; where none was, nothing is added to the stop.
//
// bound is a bound. A door that has not let go by then is logged and left,
// and the node is closed under it as before: whatever sent SIGTERM has a
// deadline of its own.
func drain(stop context.CancelFunc, leases func() int, linger time.Duration, listening <-chan struct{}, bound time.Duration, say func(string, ...any)) {
	stop()

	began := time.Now()
	open := 0
	if leases != nil {
		open = leases()
	}

	timer := time.NewTimer(bound)
	defer timer.Stop()

	select {
	case <-listening:
	case <-timer.C:
		say("the inbound door still held connections %s after the gateway began to stop, and the node is closed under them", bound)
	}

	if open > 0 {
		time.Sleep(linger - time.Since(began))
	}
}

// leave is drain as the gateway runs it: with its own leases, the linger
// their close is given, and the bound the inbound door is given. What is left
// of that bound is for the callers whose answer had ended and who do not have
// all of it yet: they are released while the door is waited for, and the
// process does not end under them before the bound.
func leave(stop context.CancelFunc, leases *gateway.Lease, listening <-chan struct{}, say func(string, ...any)) {
	const bound = gateway.InboundGrace + time.Second
	began := time.Now()
	drain(stop, leases.Stop, gateway.LeaseLinger, listening, bound, say)
	leases.Released(bound - time.Since(began))
}

// nodeClosed is told when the gateway's node has been closed, on its way
// out. A test looks at the state directory then, which must still be held.
var nodeClosed = func() {}

// run parses the command line and, unless it was asked only for help or the
// version, runs the gateway until ctx ends or something stops it.
func run(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet(name, flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	verbose := flags.Bool("verbose", false, "print the overlay library's own logging")
	showVersion := flags.Bool("version", false, "print the version and exit")

	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return help(stdout, flags)
		}
		diagnosticf(stderr, "%s: %v", name, err)
		return exitcodes.Usage
	}
	if flags.NArg() > 0 {
		diagnosticf(stderr, "%s: unexpected argument %q", name, flags.Arg(0))
		return exitcodes.Usage
	}
	if *showVersion {
		fmt.Fprintln(stdout, version.String())
		return exitcodes.OK
	}

	return runGateway(ctx, *verbose, stdout, stderr)
}

// runGateway is the platform's own node: a machine node, terminating TLS on
// the overlay and forwarding what arrives to the control plane over the
// deploy's docker network.
//
// It is `join` plus a door. The join half is identical — come up, exchange,
// hold the config channel open, beat presence — and the three differences are
// all consequences of being the thing every other node is named by:
//
//   - it reaches the control plane directly by container alias rather than
//     over the overlay through a gateway, because it is the gateway;
//   - it names ITSELF in the signed peer header, with the same secret and the
//     same MAC it names everybody else with;
//   - it serves as soon as it holds addresses and a certificate, without
//     waiting for its own config document. This door is how every other
//     node's document reaches it, and a gateway that waited for its own would
//     be half of a deadlock.
//
// It runs two doors. Inbound is TLS on 443 on every overlay address it holds;
// outbound is the lease API on OVERLAY_LEASE_ADDR, on the docker network and
// never on the overlay. The inbound door serves without a config document; the
// outbound one answers 503 until it has one, because a lease resolves a
// service out of the document and a gateway with none has no authority to say
// whether a service exists.
//
// A gateway that was revoked exits EnrollRefused, whether the head or the
// config channel said so. Its identity stays on disk.
func runGateway(ctx context.Context, verbose bool, stdout, stderr io.Writer) int {
	say, complain := narrate(stdout, stderr)

	cfg, err := gateway.Read()
	if err != nil {
		return complain(err)
	}

	// The state directory is this gateway's for as long as it runs, and is
	// taken before the node comes up (state.Occupy). A second gateway
	// started on the same directory, as by a deploy that starts the new
	// container before the old one is gone, ends here with state.ErrBusy and
	// the exit code Temporary, and does not bring a second engine up on the
	// gateway's identity.
	release, err := state.Occupy(cfg.Join.StateDir)
	if err != nil {
		return complain(err)
	}
	defer release()

	store := &state.Store{Dir: cfg.Join.StateDir}
	node, addresses, err := enroll.Join(ctx, cfg.Join, libraryLogger(verbose, stderr))
	if err != nil {
		if errors.Is(err, tsnode.ErrNodeRevoked) {
			enroll.MarkRevoked(store, say)
		}
		return complain(err)
	}
	// The node is closed while the directory is still held: the release above
	// was deferred first, and runs last.
	defer func() {
		node.Close()
		nodeClosed()
	}()
	node.SayClosed(say)
	say("%s joined as %s with %d address(es)", version.String(), cfg.Join.Hostname, len(addresses))
	if cfg.Join.LeaveWithdrawnOpen {
		say(enroll.WithdrawnLeftOpen, gateway.VarLeaveWithdrawnOpen)
	}

	// This gateway reaches the control plane without the overlay, so its config
	// channel can still say the node was revoked. The head may say it first, and
	// is the only one to say it while the control plane is away. Everything below
	// runs on this context, and every refusal below goes through refuse.
	ctx, stop := node.UntilRevoked(ctx)
	defer stop()
	refuse := func(err error) int {
		if revoked := enroll.Revoked(ctx, err); revoked != nil {
			enroll.MarkRevoked(store, say)
			err = revoked
		}
		return complain(err)
	}

	// The address this gateway names itself by until it has a certificate, and
	// — since it is its own gateway — the one it writes down as the gateway it
	// reaches the control plane through. Every address it holds resolves to this
	// same node, and the lowest is stable across restarts.
	self, err := enroll.SelfPeer(addresses)
	if err != nil {
		return refuse(err)
	}
	cfg.Join.GatewayAddr = netip.AddrPortFrom(self, gateway.Port)

	client := gateway.SelfClient(cfg.Secret, self)

	stored, err := identity(ctx, &asking{control: cfg.Upstream.Host, say: say}, func() (state.Node, error) { return gatewayIdentity(ctx, cfg, store, client) })
	if err != nil {
		return refuse(err)
	}
	say("exchanged: node %s", stored.NodeID)

	certs := gateway.NewCerts(cfg.Upstream, cfg.Secret, nil, say)

	_, named, err := firstCertificate(ctx, &asking{control: cfg.Upstream.Host, say: say}, certs, addresses, node.Addresses)
	if err != nil {
		return refuse(firstCertFailure(err))
	}
	// Everything below names this gateway by an address its certificate names.
	if named != self {
		say("this gateway names itself %s", named)
		client = gateway.SelfClient(cfg.Secret, named)
	}

	go func() {
		if err := certs.Run(ctx, node.Addresses); err != nil && ctx.Err() == nil {
			say("the renewal loop stopped: %v", err)
		}
	}()

	inbound := gateway.NewInbound(cfg.Upstream, gateway.Attributor(node.WhoIs), cfg.Secret, say)

	// TLS 1.3 and nothing older. Both ends of this handshake are ours — the
	// connector on one side, a leaf our own CA issued on the other — so there
	// is no old client to keep working.
	//
	// http/1.1 and only http/1.1, because that is what the door behind this
	// speaks: Inbound is an httputil.ReverseProxy over http.Transport, so a
	// client that negotiated h2 would be talking a protocol nothing here
	// serves.
	listening := make(chan struct{})
	go func() {
		defer close(listening)
		gateway.Listen(ctx, node, gatewayTLS(certs.GetCertificate), inbound, say)
	}()

	// The outbound door. One secret in the list today: this container holds a
	// single OVERLAY_INGRESS_SECRET, and the list is what a rotation would
	// grow.
	services := &gateway.Services{}
	leases := leaseDoor(cfg, services, node.DialBound, say)

	// Whichever way this function returns from here on, the leases that are
	// open are closed at both ends and the inbound door closes its
	// connections, before the node is closed (node.Close, deferred above,
	// which runs after this). The state directory is let go last of all,
	// after the node has closed.
	defer leave(stop, leases, listening, say)

	// The outbound door is bound before the config loop starts so that an
	// address already in use is a refusal at boot rather than a gateway that
	// looked healthy and had no way onto the overlay.

	leaseListener, err := net.Listen("tcp", cfg.LeaseAddr.String())
	if err != nil {
		return refuse(fmt.Errorf("binding the lease API on %s: %w", cfg.LeaseAddr, err))
	}
	say("lease API on %s", leaseListener.Addr())

	go func() {
		if err := gateway.Serve(ctx, leaseListener, leases, gateway.LeaseGrace); err != nil && ctx.Err() == nil {
			say("the lease API stopped: %v", err)
		}
	}()

	configs := config.New(cfg.Upstream.String(), stored, store, overlayhttp.Unpinned(client))
	configs.Log = say

	presence := &report.Reporter{
		BaseURL:    cfg.Upstream.String(),
		Credential: stored.NodeCredential,
		HTTP:       client,
		Status:     heartbeat(node, say),
		Ready:      configs.Ready,
		Refused:    configs.Refused,
		Log:        say,
	}
	go presence.Run(ctx)

	// What the gateway carries for every organization it serves, per peer
	// (internal/traffic).
	counted := &traffic.Reporter{
		BaseURL:    cfg.Upstream.String(),
		Credential: stored.NodeCredential,
		HTTP:       client,
		Read:       node.PeerCounters,
		After:      trafficAfter,
		Ready:      configs.Ready,
		Refused:    configs.Refused,
		Log:        say,
	}
	go counted.Run(ctx)

	err = configs.Run(ctx, func(document *config.Document) error {
		grants, err := document.AdoptGrants(node)
		if err != nil {
			return err
		}

		// The same grants the dialler will pin a source from, so the directory
		// and the dial cannot disagree about which organizations this gateway
		// is in.
		services.Apply(document, grants)

		// A served node is not a revoked one, and nothing else here writes
		// status.json to replace the mark.
		if err := store.ClearRevoked(); err != nil {
			say("%v", err)
		}
		say("config rev %d applied", document.Revision)
		return nil
	})

	if errors.Is(err, context.Canceled) && enroll.Revoked(ctx, err) == nil {
		return exitcodes.OK
	}
	return refuse(err)
}

// leaseDoor is the outbound door as this gateway was told to run it: a
// gateway told to leave withdrawn connections open leaves a lease open whose
// service has left its directory, too, and the door's two settings are the
// ones the gateway was given, where it was given any.
func leaseDoor(cfg gateway.Config, directory gateway.Directory, dial gateway.Dialer, say func(string, ...any)) *gateway.Lease {
	leases := gateway.NewLease([][]byte{cfg.Secret}, directory, dial, say)
	leases.LeaveWithdrawnOpen = cfg.Join.LeaveWithdrawnOpen
	if cfg.LeaseOrgSlots != 0 {
		leases.OrgSlots = cfg.LeaseOrgSlots
		say("%s is set: the leases to one organization's services may hold %d of this gateway's lease slots", gateway.VarLeaseOrgSlots, leases.OrgSlots)
	}
	if cfg.LeaseSilence != 0 {
		leases.Silence = cfg.LeaseSilence
		say("%s is set: a lease that goes nowhere for %s is closed", gateway.VarLeaseSilence, leases.Silence)
	}
	return leases
}

// gatewayTLS is the inbound door's TLS configuration: TLS 1.3 only, and
// http/1.1 only. See runGateway for why each.
func gatewayTLS(getCertificate func(*tls.ClientHelloInfo) (*tls.Certificate, error)) *tls.Config {
	return &tls.Config{
		GetCertificate: getCertificate,
		MinVersion:     tls.VersionTLS13,
		NextProtos:     []string{"http/1.1"},
	}
}

// gatewayIdentity answers who this gateway is, exchanging the nonce only if it
// has to. The material lives an hour, and a restarted process that exchanged
// again past it would be a 410 that kills a gateway that was working
// perfectly.
//
// The environment is read on the same rule (enroll.ReadJoinOrRejoin): a
// container re-created without the spent one-shot variables comes back on the
// node in its state volume.
func gatewayIdentity(ctx context.Context, cfg gateway.Config, store *state.Store, client *http.Client) (state.Node, error) {
	stored, err := store.LoadNode()
	switch {
	case err == nil:
		return stored, nil
	case !state.IsNotEnrolled(err):
		return state.Node{}, err
	}

	return enroll.Exchange(ctx, client, cfg.Upstream.String(), cfg.Join, store)
}

// certAgain is the wait between two requests for the first certificate where the
// control plane declines the addresses. Where it does not answer the waits are
// controlFirst, twice as long each time, and controlMost at most. certStill is how
// often a gateway that goes on asking says so.
var (
	certAgain    = 5 * time.Second
	controlFirst = 2 * time.Second
	controlMost  = 30 * time.Second
	certStill    = gateway.SayEvery
)

// waited is what a wait ends with. The tests stand in for it.
var waited = time.After

// trafficAfter stands in for the wait between two traffic reports in the tests.
var trafficAfter func(time.Duration) <-chan time.Time

// unanswered says whether err, of a request to the control plane, is that there was no
// answer, or a 5xx: that the control plane is not up yet, and nothing about this gateway.
func unanswered(err error) bool {
	var certificate *gateway.RefusedError
	if errors.As(err, &certificate) {
		return certificate.StatusCode >= http.StatusInternalServerError
	}
	var exchange *enroll.HTTPError
	if errors.As(err, &exchange) {
		return exchange.StatusCode >= http.StatusInternalServerError
	}
	var none *url.Error
	return errors.As(err, &none)
}

// asking is a gateway that waits for what it needs of the control plane before it can
// serve. control is the address it asks.
type asking struct {
	control string
	say     func(string, ...any)

	began, said time.Time
	// Whether the last wait was for a control plane that did not answer, and how long
	// the next such wait is.
	away bool
	next time.Duration
}

// wait waits before the next request, and says why: at once where it is the first wait or
// another kind than the last, and now and then while it stays the same. ctx ends it, and
// what a request met once ctx was over is not said.
func (a *asking) wait(ctx context.Context, away bool, why error) error {
	now := time.Now()
	if a.began.IsZero() {
		a.began = now
	}
	other := a.said.IsZero() || away != a.away
	if a.away = away; other {
		a.next = controlFirst
	}
	pause := certAgain
	if away {
		pause, a.next = a.next, min(2*a.next, controlMost)
	}

	switch {
	case ctx.Err() != nil:
	case other && away:
		a.say("the control plane at %s does not serve yet: %v; asking again until it does, every %s at the latest, and listening on nothing until there is a certificate", a.control, why, controlMost)
		a.said = now
	case other:
		a.say("no certificate for this gateway's addresses yet: %v; asking again every %s, and listening on nothing until there is one", why, certAgain)
		a.said = now
	case now.Sub(a.said) >= certStill:
		a.say("still no certificate after %s: %v", now.Sub(a.began).Round(time.Second), why)
		a.said = now
	}

	select {
	case <-ctx.Done():
		return fmt.Errorf("waiting for a certificate: %w", ctx.Err())
	case <-waited(pause):
		return nil
	}
}

// identity is gatewayIdentity, asked again for as long as the control plane does not
// answer. That decides nothing about an enrollment, and the same exchange may be
// repeated. Every refusal is the answer, at once.
func identity(ctx context.Context, a *asking, ask func() (state.Node, error)) (state.Node, error) {
	for {
		stored, err := ask()
		if err == nil || !unanswered(err) {
			return stored, err
		}
		if err := a.wait(ctx, true, err); err != nil {
			return state.Node{}, err
		}
	}
}

// firstCertificate asks for the gateway's first certificate, and answers it
// with the address the gateway names itself by from then on: the lowest of the
// addresses asked for that the certificate names (enroll.SelfPeer).
//
// Where the control plane does not answer (unanswered), or declines the addresses
// (gateway.InvalidAddress), they are read again and asked for again, for as long as
// it takes. A certificate that names none of them leaves the gateway no address to
// name itself by, and is taken as the addresses declined. Any other failure is the
// answer, at once. ctx ends the wait.
func firstCertificate(
	ctx context.Context,
	a *asking,
	certs *gateway.Certs,
	addresses []netip.Addr,
	held func(context.Context) ([]netip.Addr, error),
) (*gateway.Leaf, netip.Addr, error) {
	var unread error
	for {
		// There is nothing to ask for while the node holds no address, or
		// while its addresses cannot be read.
		why, away := errors.New("this node holds no overlay address"), false
		if unread != nil {
			why = fmt.Errorf("reading this node's addresses: %w", unread)
		} else if len(addresses) > 0 {
			leaf, err := certs.Fetch(ctx, addresses)
			switch {
			case err == nil:
				if self, err := enroll.SelfPeer(leaf.Named(addresses)); err == nil {
					a.say("certificate issued, good until %s", leaf.NotAfter.Format("2006-01-02"))
					certs.SayUnnamed(leaf, addresses)
					return leaf, self, nil
				}
				why = errors.New("the certificate names none of this node's addresses")
			case unanswered(err):
				why, away = err, true
			case gateway.InvalidAddress(err):
				why = err
			default:
				return nil, netip.Addr{}, err
			}
		}

		if err := a.wait(ctx, away, why); err != nil {
			return nil, netip.Addr{}, err
		}
		addresses, unread = held(ctx)
	}
}

// firstCertFailure names the one refusal at boot that is nobody's to retry.
//
// A 401 from the cert endpoint means the control plane and this container do
// not hold the same OVERLAY_INGRESS_SECRET, and that is not a state that
// improves by starting again: the same mismatch would refuse every peer header
// too. Everything else that ends the first request (firstCertificate) is
// retryable, and a supervisor restarting into it is the retry. A control plane
// that does not answer does not end it.
func firstCertFailure(err error) error {
	var refused *gateway.RefusedError
	if errors.As(err, &refused) && refused.StatusCode == http.StatusUnauthorized {
		return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
			"%w — the control plane did not accept this container's internal bearer, which means "+
				"the two do not hold the same %s",
			err, gateway.VarIngressSecret,
		))
	}

	return err
}

// heartbeat is what a beat says about this node's own path to the overlay.
func heartbeat(node *tsnode.Node, say func(string, ...any)) func(context.Context) (report.Status, error) {
	return func(ctx context.Context) (report.Status, error) {
		seen, err := node.Status(ctx)
		if err != nil {
			return report.Status{}, err
		}
		return statusOf(seen, say), nil
	}
}

// statusOf turns what the overlay library observed into a presence beat. An
// incomplete observation is a line in the log and never a skipped beat:
// presence is what makes this node visible.
func statusOf(seen tsnode.Report, say func(string, ...any)) report.Status {
	if seen.ObservationsErr != nil {
		say("network observations incomplete: %v", seen.ObservationsErr)
	}

	addresses := make([]string, 0, len(seen.Addresses))
	for _, address := range seen.Addresses {
		addresses = append(addresses, address.String())
	}

	return report.Status{
		NetworkReportVersion: 1,
		PeerPaths:            seen.PeerPaths,
		LocalAddresses:       seen.LocalAddresses,
		HomeDERP:             seen.HomeDERP,
		Endpoint:             seen.Endpoint,
		Relayed:              seen.Relayed,
		Addresses:            addresses,
	}
}

// narrate is how the gateway talks to whoever started it: say for the
// ordinary line on stdout, complain for the one that ends the process.
//
// complain is the whole of the exit-code conversation. A refusal that named
// its own code keeps it — Usage means fix the recipe, EnrollRefused means
// enrol again — and everything else is Temporary, which is a supervisor's
// instruction to start the command again.
func narrate(stdout, stderr io.Writer) (func(string, ...any), func(error) int) {
	say := func(format string, args ...any) {
		fmt.Fprintln(stdout, terminal.Text(fmt.Sprintf(format, args...)))
	}

	complain := func(err error) int {
		diagnosticf(stderr, "%s: %v", name, err)
		if code, fatal := exitcodes.Of(err); fatal {
			return code
		}
		return exitcodes.Temporary
	}

	return say, complain
}

// libraryLogger is the --verbose overlay logger, or nil when quiet: nil is
// what tsnet reads as "say nothing".
func libraryLogger(verbose bool, stderr io.Writer) func(string, ...any) {
	if !verbose {
		return nil
	}
	return func(format string, args ...any) { diagnosticf(stderr, format, args...) }
}

// diagnosticf writes one terminal line. The completed message is sanitized so
// an error returned by a library cannot insert terminal controls or new lines.
func diagnosticf(w io.Writer, format string, args ...any) {
	message := strings.TrimSuffix(fmt.Sprintf(format, args...), "\n")
	fmt.Fprintln(w, terminal.Text(message))
}

// help answers --help from the very flag set the parse used, so a flag cannot
// go undocumented. It returns the exit code, which is 0.
func help(w io.Writer, flags *flag.FlagSet) int {
	fmt.Fprintf(w, "usage: %s\n\n", synopsis)
	flags.SetOutput(w)
	flags.PrintDefaults()
	fmt.Fprint(w, about)
	return exitcodes.OK
}
