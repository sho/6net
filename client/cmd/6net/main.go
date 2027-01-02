// Command 6net runs the standalone network client.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
	"github.com/sho/6net/client/internal/version"
	"github.com/sho/6net/client/sixnet"
	"golang.org/x/sys/unix"
)

const usage = `6net login [--label NAME] [--accounts-origin URL] [--no-browser] [--yes]
6net orgs [--json]
6net accept
6net devices [--json]
6net share PORT --org SLUG --kind ssh|desk|api
6net unshare PORT --org SLUG
6net policy get|validate|set|clear --org SLUG [FILE|-]
6net tag set|clear --org SLUG NODE_ID [TAG...]
6net link list|offer|accept|revoke --org SLUG [TARGET]
6net logout
6net join --origin https://control.example [--stage] [--userspace] [--yes] [--require-ingress-filter] [--file] PATH|-
6net serve [--userspace [--socks5 ADDR [--socks5-password-file PATH]] [--forward-shares | --forward KIND[@ORG]=SOCKET]] [--require-ingress-filter | --allow-unfiltered-interface]
6net status [--json]
6net update [--check] [--pre]
6net net check [--json] [--endpoints]
6net install [--place-binary /usr/local/bin/6net] [--expect-head URL] [--require-ingress-filter | --allow-unfiltered-interface]
6net uninstall
6net leave [--yes]
6net version

Login signs in to a 6net account and joins this device. Accept reads an invite
link or token from stdin (never as an argument). Logout removes this device
from the account's organizations and deletes the local login. It deletes the
device's key only when the account is all the device ever belonged to.
Join runs in the foreground. Use --stage then install for a system daemon.
Use a private enrollment file or pipe it on stdin with -. Supply the trusted
control origin separately. Leave revokes this device across ALL organizations.

A device that is on 6net already can belong to more than one organization or
account at once. Login, or join with another organization's enrollment, adds
it and asks first, saying every organization it would be added to: it keeps
its key and what it belongs to. Off a terminal, pass --yes to agree. Leave
asks before removing such a device everywhere, and off a terminal refuses
without --yes.
Status says when the control plane advertises a newer release. Update installs
it once its signed manifest verifies, restarts the service, and puts the old
binary back if the service does not come up; --check only reports.
SIXNET_UPDATE=off silences the notice.
Serve --userspace sets up no routes. With it, --socks5 127.0.0.1:PORT (or
[::1]:PORT, or unix:/absolute/socket) gives programs on this machine a SOCKS5
proxy into 6net and nowhere else, and --forward-shares carries each port this
device shares to the same port on this machine. --forward KIND=/absolute/socket
carries one service of that kind, which the control plane declares on this
device and a person approves, to a Unix socket: only its organization's
gateway is let in. It is the home organization's service unless
KIND@ORG=/absolute/socket names another, by id or slug: a name of the form of
an id is read as an id and never as a slug.

On Linux install asks before it runs a device as root that the 6net account has
kept until now: the device names its own control server. Off a terminal, pass the
address this machine's network uses with --expect-head.
On Linux a node in interface mode runs behind the overlay ingress filter.
--require-ingress-filter (SIXNET_REQUIRE_INGRESS_FILTER) stops it wherever
the filter is not in place. --allow-unfiltered-interface
(SIXNET_ALLOW_UNFILTERED_INTERFACE) starts a joined node without the filter
where it cannot be installed, whatever is known of how it last ran: until the
filter is in, the overlay's addresses answer on every interface. The two
together are refused. Either variable takes 1, true, yes or on, and 0, false,
no or off; anything else is refused.
State defaults to /var/lib/6net. Override with SIXNET_STATE_DIR.
Accounts origin defaults to https://login.6net.io. Override with SIXNET_ACCOUNTS_ORIGIN.
`

// exit is how the program ends, in a variable so a test can have a signal come
// between a command's end and its own.
var exit = os.Exit

// main ends with the code of the command it ran. The signals that call a command
// off stay taken until the process is gone, so one that comes as a command ends,
// as the hangup of a terminal that it saw close, does not end it in its place.
func main() {
	ctx, _ := signal.NotifyContext(context.Background(), callsOff(os.Args[1:])...)
	exit(run(ctx, os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

// callsOff is what calls a command off: Ctrl-C, a SIGTERM, and the hangup its
// terminal sends as it closes. A program started with hangups ignored, as nohup
// starts one, goes on ignoring them: to ask to be told of one would undo that.
//
// An install and an uninstall ignore them from here, before anything is told of
// one. Told first, a hangup that came just before they did would call them off a
// moment later, wherever they had got to: a binary placed, and no unit.
func callsOff(args []string) []os.Signal {
	if len(args) > 0 && (args[0] == "install" || args[0] == "uninstall") {
		signal.Ignore(syscall.SIGHUP)
	}
	signals := []os.Signal{os.Interrupt, syscall.SIGTERM}
	if !signal.Ignored(syscall.SIGHUP) {
		signals = append(signals, syscall.SIGHUP)
	}
	return signals
}

// What a join asks of the machine before it writes anything, held in
// variables so a test can answer for a machine it is not on.
var (
	euid         = os.Geteuid
	checkIngress = sixnet.CheckIngress
	checkIPv6    = sixnet.CheckIPv6
	// runClient is the daemon itself, from here on.
	runClient = func(ctx context.Context, c sixnet.Client) error { return c.Run(ctx) }
)

// envSwitch reads a variable that turns a switch on or off. Unset or empty is
// off. Anything that is neither a yes nor a no is a usage error.
func envSwitch(name string) (bool, error) {
	if name == "" {
		return false, nil
	}
	value := os.Getenv(name)
	if value == "" {
		return false, nil
	}
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "1", "true", "yes", "on":
		return true, nil
	case "0", "false", "no", "off":
		return false, nil
	}
	return false, exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
		"%s=%q is neither a yes (1, true, yes, on) nor a no (0, false, no, off)", name, value))
}

func stateDir(explicit string) string {
	if explicit != "" {
		return explicit
	}
	p := sixnet.DefaultProduct()
	if dir := os.Getenv(p.StateDirEnv); dir != "" {
		return dir
	}
	return p.StateDir
}

func help(out io.Writer, name string, f *flag.FlagSet) int {
	fmt.Fprintln(out, name)
	f.SetOutput(out)
	f.PrintDefaults()
	return 0
}

func run(ctx context.Context, args []string, in io.Reader, out, stderr io.Writer) int {
	return runWithDeps(ctx, args, in, out, stderr, thisMachine.owner, defaultAccountDeps(stderr))
}

func runWithDeps(ctx context.Context, args []string, in io.Reader, out, stderr io.Writer, checkOwner func(sixnet.Service) error, acctDeps accountDeps) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" {
		fmt.Fprint(out, usage)
		return 0
	}
	if len(args) >= 2 && args[0] == "net" && args[1] == "check" {
		return netCheck(args[2:], out, stderr)
	}
	var err error
	if isAccountCommand(args[0]) {
		err = runAccountCommand(ctx, args, in, out, stderr, acctDeps)
	} else {
		err = command(ctx, args, in, out, stderr, checkOwner, acctDeps)
	}
	if err == nil {
		return 0
	}
	fmt.Fprintln(stderr, "6net:", err)
	if code, ok := exitcodes.Of(err); ok {
		return code
	}
	return 1
}

func command(ctx context.Context, args []string, in io.Reader, out, stderr io.Writer, checkOwner func(sixnet.Service) error, deps accountDeps) error {
	cmd := args[0]
	f := flag.NewFlagSet(cmd, flag.ContinueOnError)
	f.SetOutput(io.Discard)
	var path, origin, dir, place, head, proxy, proxyPassword, carries string
	var stage, userspace, iface, asJSON, yes, check, pre, shares, forwards, requireFilter, allowUnfiltered bool
	const requireFilterUse = "in interface mode, refuse to run without the overlay ingress filter, in every case"
	const allowUnfilteredUse = "in interface mode, start a joined node without the overlay ingress filter where it cannot be installed, whatever is known of how it last ran"
	bad := exitcodes.Wrap(exitcodes.Usage, errors.New("invalid command or arguments, see 6net --help"))
	switch cmd {
	case "join":
		f.StringVar(&path, "file", "", "private enrollment file or - for stdin")
		f.StringVar(&origin, "origin", "", "trusted origin for device revocation (required)")
		f.BoolVar(&stage, "stage", false, "save enrollment for serve or install")
		f.BoolVar(&userspace, "userspace", false, "run without a system interface")
		f.BoolVar(&yes, "yes", false, "agree to add a device that is on 6net already to the enrollment's organization")
		f.BoolVar(&requireFilter, "require-ingress-filter", false, requireFilterUse)
	case "cleanup":
		f.BoolVar(&iface, "interface", false, "restore system resolver after a daemon exit")
	case "serve", "daemon":
		f.BoolVar(&iface, "interface", false, "use a system interface (default)")
		f.BoolVar(&userspace, "userspace", false, "run without a system interface")
		f.StringVar(&proxy, "socks5", "", "with --userspace: let programs on this machine reach 6net through a SOCKS5 proxy at 127.0.0.1:PORT, [::1]:PORT or unix:/absolute/socket")
		f.StringVar(&proxyPassword, "socks5-password-file", "", "with --socks5: a private file holding the password a program must give, as user 6net")
		f.BoolVar(&shares, "forward-shares", false, "with --userspace: carry each port this device shares to the same port on this machine")
		// A flag that was given and is empty is not a flag that was not
		// given: a unit whose variable is unset must not start a device that
		// forwards nothing. One forward a process, so a second is refused too.
		f.Func("forward", "with --userspace: carry one service the control plane declares on this device to a Unix socket, for its organization's gateway alone: KIND=/absolute/socket for the home organization's, KIND@ORG=/absolute/socket for another's", func(value string) error {
			if forwards {
				return errors.New("--forward is given once")
			}
			carries, forwards = value, true
			return nil
		})
		f.BoolVar(&requireFilter, "require-ingress-filter", false, requireFilterUse)
		f.BoolVar(&allowUnfiltered, "allow-unfiltered-interface", false, allowUnfilteredUse)
	case "status":
		f.BoolVar(&asJSON, "json", false, "emit JSON")
	case "update":
		f.BoolVar(&check, "check", false, "report whether a newer release exists, and install nothing")
		f.BoolVar(&pre, "pre", false, "install a pre-release too")
	case "install":
		f.StringVar(&place, "place-binary", "", "install a root-owned copy at this absolute path")
		f.StringVar(&head, "expect-head", "", "the control server this device is to use, for a device the 6net account has kept until now")
		f.BoolVar(&requireFilter, "require-ingress-filter", false, requireFilterUse)
		f.BoolVar(&allowUnfiltered, "allow-unfiltered-interface", false, allowUnfilteredUse)
	case "leave":
		f.BoolVar(&yes, "yes", false, "remove a device that belongs to more than one organization without asking")
	case "uninstall", "version":
	default:
		return bad
	}
	if cmd != "version" {
		f.StringVar(&dir, "state-dir", "", "device state directory")
	}
	if err := f.Parse(args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			help(out, "6net "+cmd, f)
			return nil
		}
		return bad
	}
	if cmd == "join" && f.NArg() == 1 && path == "" {
		path = f.Arg(0)
	} else if f.NArg() != 0 {
		return bad
	}
	if iface && userspace {
		return bad
	}
	p := sixnet.DefaultProduct()
	p.StateDir = stateDir(dir)
	if !filepath.IsAbs(p.StateDir) || filepath.Clean(p.StateDir) == "/" {
		return errors.New("use an absolute, dedicated state directory")
	}
	// Made plain here, once, and the same path from here on: the directory
	// that is locked, the one the files are in and the one the service is
	// asked about (state.ErrUncleanDir).
	p.StateDir = filepath.Clean(p.StateDir)
	// A staged join runs no node, so the flag would be taken and do nothing:
	// it belongs to the command that finishes the join.
	if cmd == "join" && stage && requireFilter {
		return exitcodes.Wrap(exitcodes.Usage, errors.New(
			"--require-ingress-filter does nothing with --stage, which runs no node: give it to `6net install` or `6net serve`, whichever finishes the join"))
	}
	// Nor has a node in userspace mode the filter.
	if (cmd == "join" || cmd == "serve" || cmd == "daemon") && userspace && requireFilter {
		return exitcodes.Wrap(exitcodes.Usage, errors.New(
			"--require-ingress-filter does nothing with --userspace: a node in that mode has no overlay interface, and no filter"))
	}
	// The two switches for a node whose overlay ingress filter is missing,
	// each a flag or a variable, read only by the commands that have the
	// flag: one makes that fatal in every case, the other starts a joined
	// node regardless. A variable that says neither yes nor no is refused,
	// since a switch somebody meant to set and did not is worse than a
	// command that will not run.
	switch cmd {
	case "serve", "daemon", "install":
		on, err := envSwitch(p.AllowUnfilteredEnv)
		if err != nil {
			return err
		}
		allowUnfiltered = allowUnfiltered || on
		fallthrough
	case "join":
		on, err := envSwitch(p.RequireFilterEnv)
		if err != nil {
			return err
		}
		requireFilter = requireFilter || on
	}
	if requireFilter && allowUnfiltered {
		return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
			"--require-ingress-filter (%s) and --allow-unfiltered-interface (%s) are both set: a node runs only behind the overlay ingress filter, or is allowed to run without it, and not both",
			p.RequireFilterEnv, p.AllowUnfilteredEnv))
	}
	svc := sixnet.Service{Product: p, Output: stderr, ExpectHeadURL: head, RequireIngressFilter: requireFilter, AllowUnfilteredInterface: allowUnfiltered}
	c := sixnet.Client{Product: p, Interface: !userspace, Socks5: proxy, Socks5PasswordFile: proxyPassword, ForwardShares: shares,
		RequireIngressFilter: requireFilter, AllowUnfilteredInterface: allowUnfiltered}
	if forwards {
		// Read before anything is done, so that a mistyped value, or an empty
		// one, starts nothing.
		forward, err := sixnet.ParseForward(carries)
		if err != nil {
			return err
		}
		c.Forward = forward
	}
	// The daemon's way back to how it was before it closed connections whose
	// access was withdrawn, without another build. Read before anything is
	// done, so that a mistyped value starts nothing.
	if cmd == "serve" || cmd == "daemon" || cmd == "join" {
		leave, err := enroll.LeaveWithdrawnOpen(os.LookupEnv)
		if err != nil {
			return err
		}
		c.LeaveWithdrawnOpen = leave
	}
	switch cmd {
	case "version":
		fmt.Fprintln(out, version.String())
		return nil
	case "status":
		status, err := c.Status()
		if err != nil {
			return err
		}
		if asJSON {
			return json.NewEncoder(out).Encode(status)
		}
		_, err = fmt.Fprint(out, sixnet.RenderStatus(status), updateNotice(status))
		return err
	case "update":
		return update(ctx, out, p, c, check, pre)
	case "cleanup":
		if !iface {
			return bad
		}
		return thisMachine.cleanup(svc)
	case "install":
		return deps.install(ctx, in, stderr, svc, place)
	case "uninstall":
		return deps.uninstallService(ctx, svc)
	case "leave":
		// Before the service is touched: a person who says no has changed
		// nothing.
		// The state directory is opened once, here, and what is asked about,
		// withdrawn and deleted is what was opened: the service below may
		// take a while to stop, and the directory's name may lead somewhere
		// else by the end of it (sixnet.Departure).
		c.Log = log.New(out, "", 0).Printf
		departure := c.Depart()
		defer departure.Close()
		if deps.Departing != nil {
			deps.Departing()
		}
		if err := confirmLeave(ctx, departure.Store(), yes, in, stderr, deps); err != nil {
			return err
		}
		// The installed service goes only when it runs this state directory.
		// One that runs another identity's is not this device's, and leaving
		// from a directory of one's own then needs no root.
		// It is asked about the directory that is open, and not about what
		// that directory's name has come to lead to while a person was
		// being asked (sixnet.Service.Of).
		uninstalled, err := sixnet.Release(ctx, departure, installed{deps: deps, svc: svc.Of(departure)}, stderr)
		// The service removed and the resolver not put back after it is no
		// reason to leave the device on 6net: the leave goes on, and ends
		// with that.
		var resolver *sixnet.ResolverError
		if err != nil && !errors.As(err, &resolver) {
			return err
		}
		if err := departure.Leave(ctx); err != nil && uninstalled {
			// The service is gone, and "nothing was removed" is no longer so.
			if resolver != nil {
				return fmt.Errorf("%w\nAnd %w", sixnet.Unfinished(err), resolver)
			}
			return sixnet.Unfinished(err)
		} else if err != nil {
			return err
		}
		if resolver != nil {
			return resolver
		}
		return nil
	}
	// A device that is on 6net already does not join again. It is added to the
	// enrollment's organization as the device it is, and only on a person's
	// say-so. Decided before anything below claims the machine's interface or
	// refuses an installed service, because neither is what is being asked for.
	if cmd == "join" && !stage {
		switch node, err := (&state.Store{Dir: p.StateDir}).LoadNode(); {
		case err == nil:
			return joinAttach(ctx, p, node, path, origin, yes, in, out, stderr, deps)
		case !state.IsNotEnrolled(err):
			// Not "no device here": a device this command could not read,
			// which is not one to join over.
			return unreadIdentity(p.StateDir, err)
		}
	}
	// A userspace session does not claim host routes or DNS.
	if !stage && c.Interface {
		if err := checkOwner(svc); err != nil {
			return err
		}
	}
	if cmd == "join" {
		if path == "" || origin == "" {
			return errors.New("join requires --origin and a private file or - for stdin")
		}
		if !stage && deps.serviceInstalled(svc) {
			return errors.New("6net already installed, use status or leave")
		}
		if path != "-" {
			file, err := openPrivate(path)
			if err != nil {
				return err
			}
			defer file.Close()
			in = file
		}
		e, err := sixnet.DecodeEnrollment(until(ctx, in), origin)
		if err != nil {
			return err
		}
		if !stage && !userspace && euid() != 0 {
			return errors.New("system interface requires root, or use --userspace")
		}
		// A first join in interface mode is refused where the system's IPv6
		// cannot be used, and where the overlay ingress filter cannot be
		// installed. Asked here, before the enrollment is written: a join
		// refused after that would leave it in the state directory, staged for
		// a daemon that would be refused again.
		if !stage && !userspace {
			if err := checkIPv6(); err != nil {
				return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
					"interface mode is refused: %v. Nothing was written and the head was not asked. "+
						"The overlay is IPv6 only: make this system's IPv6 usable and join again, "+
						"or join with --userspace, and start it with `6net serve --userspace` every time after", err))
			}
			if err := checkIngress(p); err != nil {
				return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
					"interface mode is refused: %v. Nothing was written and the head was not asked. "+
						"A node is not joined in interface mode while that check fails: mend what it names and join again, "+
						"or join with --userspace, and start it with `6net serve --userspace` every time after", err))
			}
		}
		if err := c.Stage(e); err != nil {
			return err
		}
		if stage {
			fmt.Fprintln(out, "Enrollment staged. Run 6net install or 6net serve before it expires.")
			return nil
		}
	}
	logger := log.New(stderr, "6net: ", log.LstdFlags)
	if c.LeaveWithdrawnOpen {
		logger.Printf(enroll.WithdrawnLeftOpen, enroll.VarLeaveWithdrawnOpen)
	}
	debug := os.Getenv(p.NetDebugEnv) == "1"
	c.Log = func(format string, args ...any) {
		if debug || !strings.HasPrefix(format, "overlay: ") {
			logger.Printf(format, args...)
		}
	}
	// As root, the engine runs the system's commands from here on, by name and
	// with this process's environment.
	if c.Interface {
		if dropped := sixnet.SettleEnvironment(p, ownVariables(p)...); len(dropped) != 0 {
			logger.Printf("with an interface the system's commands run as root, so the daemon keeps no variable it does not know. Not kept: %q", dropped)
		}
	}
	return toStartAgain(runClient(ctx, c))
}

// toStartAgain adds to a daemon's refusal of its state directory, where that has
// the code a service is not started again on, that it is to be started by hand. An
// install, which is the other way to mend one, starts the service itself.
func toStartAgain(err error) error {
	var other *state.OtherOwnerError
	refused := errors.Is(err, state.ErrStateNotRoots) || errors.Is(err, state.ErrOpenDir) || errors.Is(err, state.ErrLinkedDir) || errors.As(err, &other)
	if code, _ := exitcodes.Of(err); !refused || code != exitcodes.Usage {
		return err
	}
	return fmt.Errorf("%w. Where a service runs this daemon, start it again once that is mended by hand", err)
}

// ownVariables are the variables `6net` has read for its daemon by the time it
// settles the environment. They are kept, so that the log names none of them as
// one that did nothing.
func ownVariables(p sixnet.ProductConfig) []string {
	return []string{p.StateDirEnv, p.RequireFilterEnv, p.AllowUnfilteredEnv, enroll.VarLeaveWithdrawnOpen}
}

// joinAttach is `6net join` on a device that has its identity already.
func joinAttach(ctx context.Context, p sixnet.ProductConfig, node state.Node, path, origin string, yes bool, in io.Reader, out, stderr io.Writer, deps accountDeps) error {
	if path == "" || origin == "" {
		return errors.New("join requires --origin and a private file or - for stdin")
	}
	// Standard input that carries the enrollment cannot also carry a person's
	// answer. There the person is asked on the terminal this command was typed
	// at, when it has one, so that what the enrollment is for is read before it
	// is agreed to; with none, the agreement is --yes or nothing.
	var asked io.Reader
	prompt := stderr
	if path != "-" {
		file, err := openPrivate(path)
		if err != nil {
			return err
		}
		defer file.Close()
		asked, in = in, file
	} else if !yes && deps.OpenTTY != nil {
		if tty, err := deps.OpenTTY(); err == nil {
			defer tty.Close()
			asked, prompt = tty, tty
		}
	}
	e, err := sixnet.DecodeEnrollment(until(ctx, in), origin)
	if err != nil {
		return err
	}

	// The origin is for a machine that is not on 6net yet: it is where that
	// machine would send its credential to leave. This one keeps the origin it
	// has, and the one given is not used and goes no further than this. Where
	// the two differ that is said, before anything is asked.
	kept := keptOrigin(node, e.Origin)
	e.Origin = ""

	// Nobody to ask and no --yes: said now, before the machine is brought up
	// to ask 6net what the enrollment is for.
	if !yes && (asked == nil || deps.IsTerminal == nil || !deps.IsTerminal(asked)) {
		return fmt.Errorf("this machine is on 6net already, and adding it to another organization %w",
			deps.consent(ctx, asked, stderr, false, ""))
	}

	// Asked once 6net itself has said what the enrollment is for, and before
	// the enrollment is used. With --yes the same is said and not asked.
	confirm := func(description attach.Description) error {
		what := fmt.Sprintf("This machine is on 6net already, as device %s.\n%s%s",
			terminal.Text(node.NodeID), kept, describeEnrollment(description))
		if yes {
			fmt.Fprintln(stderr, what)
			return nil
		}
		return deps.consent(ctx, asked, prompt, false, what+"\nAdd this machine to it?")
	}

	logger := log.New(stderr, "6net: ", log.LstdFlags)
	debug := os.Getenv(p.NetDebugEnv) == "1"
	result, err := deps.attach(ctx, attach.Options{
		Product:    p,
		Dir:        p.StateDir,
		NodeID:     node.NodeID,
		Enrollment: e,
		Via:        state.ViaEnrollment,
		Confirm:    confirm,
		Say:        sayTo(stderr),
		Log: func(format string, args ...any) {
			if debug {
				logger.Printf("overlay: "+strings.TrimSuffix(format, "\n"), args...)
			}
		},
	})
	if errors.Is(err, errDeclined) {
		return errors.New("this machine was not added, and the enrollment was not used")
	}
	if err != nil {
		return err
	}

	fmt.Fprintf(out, "This machine (%s) was added to network %s. It keeps what it already belonged to.\n",
		terminal.Text(result.NodeID), terminal.Text(result.NetworkID))
	if result.Daemon {
		fmt.Fprintln(out, "Its new addresses arrive in a moment. `6net status` shows them.")
	} else {
		fmt.Fprintln(out, "No 6net daemon is running here. Run `6net serve` (or `sudo 6net install`) to use the network.")
	}
	return nil
}

// attachGains is what an organization gets when a machine is added to it, said
// before a person agrees.
const attachGains = "Each organization the machine is in sees it there (its name, its address and when it is online),\n" +
	"and its administrators decide which of its members can reach this machine and what this machine\n" +
	"can reach in their network. They can remove it from their organization. The machine keeps its key\n" +
	"and everything it already belongs to."

// attachFollows is what a machine that is given to a person, or to an account,
// goes on to get without anything asking again. The list a person is shown is
// of today: it grows by a membership made later, and by an organization that is
// closed today, and so not on the list, and is reopened.
const attachFollows = "From then on the machine follows those memberships, and nothing asks here again: an organization\n" +
	"joined later reaches this machine too, and so does one that is closed today and is reopened.\n"

// describeEnrollment says what adding the machine with an enrollment agrees
// to, in 6net's own words where it gave them: every network the machine would
// be put in, and, for a person's enrollment, that the machine goes on to follow
// that person.
// keptOrigin is the line that says a machine on 6net keeps its origin, for a
// `--origin` that names another: "" where the one given is the one it has.
// A machine that joined with `6net login` and has been given no configuration
// yet has none, and takes the one in the first it is given.
func keptOrigin(node state.Node, given string) string {
	// Both are written the one way an origin is written: the one given by
	// DecodeEnrollment, and the one held by whatever stored it.
	switch node.Origin {
	case given:
		return ""
	case "":
		return fmt.Sprintf("This machine takes its origin from 6net. The one given (%s) is not used.\n", terminal.Text(given))
	default:
		return fmt.Sprintf("This machine keeps the origin it has (%s). The one given (%s) is not used.\n", terminal.Text(node.Origin), terminal.Text(given))
	}
}

func describeEnrollment(d attach.Description) string {
	home := attach.Network{ID: d.NetworkID, Name: d.NetworkName, Slug: d.NetworkSlug}
	if !d.Person {
		return fmt.Sprintf("6net says this enrollment is a machine's, for %s.\n"+
			"Adding it gives this machine an address in that organization's network, and in no other.\n%s",
			networkLabel(home), attachGains)
	}

	var text strings.Builder
	fmt.Fprintf(&text, "6net says this enrollment is a person's, made in %s.\n", networkLabel(home))
	text.WriteString("Adding it gives this machine to that person. It gets an address in the network of every\n" +
		"organization they belong to that is open, which today is:\n")
	for _, network := range d.Networks {
		fmt.Fprintf(&text, "  %s\n", networkLabel(network))
	}
	text.WriteString(attachFollows)
	text.WriteString(attachGains)
	return text.String()
}

// networkLabel names one network for a person: by what 6net calls its
// organization where it said, and always by its id.
func networkLabel(n attach.Network) string {
	name := n.Name
	if name == "" {
		name = n.Slug
	}
	switch {
	case name == "":
		return fmt.Sprintf("an organization 6net gives no name for (network %s)", terminal.Text(n.ID))
	case n.Slug != "" && n.Slug != name:
		return fmt.Sprintf("the organization %q (%s, network %s)", terminal.Text(name), terminal.Text(n.Slug), terminal.Text(n.ID))
	default:
		return fmt.Sprintf("the organization %q (network %s)", terminal.Text(name), terminal.Text(n.ID))
	}
}

// confirmLeave stands between `6net leave` and a device that more than one
// organization or account may hold.
//
// Leave removes the device everywhere and deletes its key. A device that only
// ever joined one thing has nothing here to ask about. One that may be held by
// more is removed only on somebody's say-so: a person at a terminal is asked,
// and anything else must pass --yes. A script that means to destroy a shared
// identity says so. A device counts as shared when the record of who it was
// added to names more than one, when what the daemon last wrote down names
// more than one organization that holds it, when the record cannot be read
// or holds a claim that was never confirmed, or when there is no record and
// nothing the daemon wrote either. An organization holds the device
// while its sign-in there has lapsed and while the device has no place: both
// take the device off the network and remove nothing (state.Status.Holders).
func confirmLeave(ctx context.Context, store *state.Store, yes bool, in io.Reader, stderr io.Writer, deps accountDeps) error {
	node, err := store.LoadNode()
	if err != nil {
		// Nothing exchanged, or nothing readable: leave says what it always has.
		return nil
	}
	// What the daemon last wrote down. A device that has been revoked is
	// nobody's any more, whatever an older snapshot said.
	organizations, out := 0, 0
	last, statusErr := store.LoadStatus()
	if statusErr == nil && last.State != state.StateRevoked {
		organizations = len(last.Holders())
		out = organizations - len(last.Organizations)
	}
	// "is in" is said only of a device that has its place in every one.
	among := fmt.Sprintf("This machine is in %d organizations", organizations)
	if out > 0 {
		among = fmt.Sprintf("This machine belongs to %d organizations, and is out of %d of them for now "+
			"(a sign-in that expired, or a place it lost; nothing was removed from any)", organizations, out)
	}
	claims, err := store.LoadClaims(node.NodeID)
	unconfirmed := false
	for _, claim := range claims {
		unconfirmed = unconfirmed || claim.Uncertain
	}
	switch {
	case errors.Is(err, state.ErrNoClaims):
		// An identity from before the record existed. What a daemon last wrote
		// down is all there is to go on, and one organization in it is a device
		// that joined once. Where no daemon has written anything, or an install
		// has dropped it, or a daemon ended or waits without a configuration
		// since, nothing says so. A device that was revoked is nobody's.
		if statusErr != nil || (last.State != state.StateRevoked && organizations == 0 && last.Revision == state.NoRevision) {
			among = "Which organizations this machine is in is not known: there is no word of it from its daemon"
		} else if organizations <= 1 {
			return nil
		}
	case err == nil:
		if len(claims) <= 1 && organizations <= 1 && !unconfirmed {
			return nil
		}
	}

	var what string
	switch {
	case errors.Is(err, state.ErrNoClaims):
		what = among + ", and nothing here records who it was added to."
	case err != nil:
		what = "This machine may belong to more than one organization or account: the record of who it was added to cannot be read."
	case len(claims) <= 1 && !unconfirmed:
		what = among + "."
	default:
		holders := make([]string, 0, len(claims))
		for _, claim := range claims {
			switch {
			case claim.Via == state.ViaUnknown:
				holders = append(holders, "whatever it first joined, which was not recorded")
			case claim.Via == state.ViaLogin:
				holders = append(holders, "a 6net account (`6net login`)")
			case claim.NetworkID != "":
				holders = append(holders, "an organization's enrollment (network "+terminal.Text(claim.NetworkID)+")")
			default:
				holders = append(holders, "an organization's enrollment")
			}
		}
		what = fmt.Sprintf("This machine was added to 6net %d times: %s.", len(claims), strings.Join(holders, "; "))
		if unconfirmed {
			what += " One of these was never confirmed, and may or may not stand."
		}
	}
	what += "\nLeave removes it from all of them and deletes its key. `6net logout` takes it out of a 6net account only."

	if yes {
		return nil
	}
	if in == nil || deps.IsTerminal == nil || !deps.IsTerminal(in) {
		return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf("%s\nNothing was removed: there is no terminal to ask on. Pass --yes to remove it everywhere", what))
	}
	if err := deps.consent(ctx, in, stderr, false, what+"\nRemove this machine from 6net everywhere?"); err != nil {
		return errors.New("nothing was removed")
	}
	return nil
}

// Open first, then check that same descriptor. A path supplied by mistake
// might itself contain a secret, so never echo it in a diagnostic.
func openPrivate(path string) (*os.File, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, errors.New("cannot open private enrollment file")
	}
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		f.Close()
		return nil, errors.New("enrollment must be a private regular file (chmod 600)")
	}
	return f, nil
}
