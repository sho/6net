package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"text/tabwriter"
	"time"

	"github.com/sho/6net/client/internal/accountscli"
	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
	"github.com/sho/6net/client/sixnet"
	"golang.org/x/sys/unix"
)

type accountDeps struct {
	HTTPClient       *http.Client
	Now              func() time.Time
	Sleep            func(context.Context, time.Duration) error
	OpenBrowser      func(url string) error
	JoinAndExchange  func(ctx context.Context, env enroll.Env, store *state.Store) (state.Node, error)
	IsTerminal       func(io.Reader) bool
	Hostname         func() (string, error)
	ServiceInstalled func(sixnet.Service) bool
	UninstallService func(context.Context, sixnet.Service) error
	// ServiceSupervises reports whether the installed service is the one that
	// runs the state directory in hand. Nil reads the machine's own unit
	// (sixnet.Service.Supervises).
	ServiceSupervises func(sixnet.Service) (bool, error)
	// ServiceTakeable is an error where another program than the installed service
	// has the state directory in hand. Nil asks the machine
	// (sixnet.Service.CheckTakeable).
	ServiceTakeable func(context.Context, sixnet.Service) error
	// Euid is who is running the command. Nil is os.Geteuid.
	Euid func() int
	// Attach gives this machine, which is on 6net already, to the tenant an
	// enrolment was minted by. Nil is the real network (internal/attach).
	Attach func(ctx context.Context, opts attach.Options) (attach.Result, error)
	// OpenTTY opens the terminal this command was typed at, to ask a person on
	// when standard input is taken up by something else. Nil, or an error, is
	// no terminal.
	OpenTTY func() (io.ReadWriteCloser, error)
	// Departing is told when `leave` has opened the state directory and
	// has not yet read anything from it. Nil in the command: it is how a
	// test changes what the directory's name leads to at that moment.
	Departing func()
	// Owned reports a state directory that is not this account's to write in.
	// Nil is attach.Owned.
	Owned func(dir string) error
}

func (d accountDeps) owned(dir string) error {
	if d.Owned != nil {
		return d.Owned(dir)
	}
	return attach.Owned(dir)
}

func (d accountDeps) attach(ctx context.Context, opts attach.Options) (attach.Result, error) {
	if d.Attach != nil {
		return d.Attach(ctx, opts)
	}
	return attach.Run(ctx, opts, attach.Default(opts.Log))
}

// until reads r for as long as ctx lasts. A read of a terminal or a pipe ends when
// something arrives on it and not when the command is called off, so the command
// waits here for whichever comes first. What it leaves behind is a read with
// nobody waiting for it, in a program that is about to end.
//
// A terminal that is gone reads as one where the person ended what they typed.
// What was typed by then is not all of it, so that is an error here.
//
// A pipe ends when the program that writes to it does, and what calls a command
// off in a terminal ends that program as well. The end of the pipe may be seen
// first, so it is taken for one only once nothing has called the command off for
// a moment after it (settles). A writer that is gone for a reason of its own
// cannot be told from one that has finished.
func until(ctx context.Context, r io.Reader) io.Reader {
	return untilReader{ctx: ctx, r: r, terminal: isTerminalReader(r)}
}

// settles is how long after the end of its input a command waits to hear that it
// was called off.
const settles = 50 * time.Millisecond

// errTerminalGone is the end of what a person typed on a terminal that is gone.
var errTerminalGone = errors.New("the terminal is gone")

type untilReader struct {
	ctx      context.Context
	r        io.Reader
	terminal bool
}

func (u untilReader) Read(p []byte) (int, error) {
	type read struct {
		b   []byte
		err error
	}
	done := make(chan read, 1)
	// Into memory of its own: p is the caller's again as soon as this returns.
	b := make([]byte, len(p))
	go func() {
		n, err := u.r.Read(b)
		done <- read{b[:n], err}
	}()
	select {
	case <-u.ctx.Done():
		return 0, u.ctx.Err()
	case got := <-done:
		// Both may have come: a terminal that closes ends the read as well.
		if err := u.ctx.Err(); err != nil {
			return 0, err
		}
		if got.err == io.EOF && u.terminal && hungUp(u.r) {
			return 0, errTerminalGone
		}
		if got.err == io.EOF && !u.terminal {
			select {
			case <-u.ctx.Done():
				return 0, u.ctx.Err()
			case <-time.After(settles):
			}
		}
		return copy(p, got.b), got.err
	}
}

// errDeclined is a person saying no to a question this program asked.
var errDeclined = errors.New("declined")

// consent asks a person to agree to something that changes what this machine
// belongs to, and answers nil only when they did.
//
// yes is `--yes`, the agreement of whoever wrote the command line. Without it
// the question is asked on a terminal and nowhere else: input that is not a
// person cannot agree to anything, so off a terminal the answer is a refusal
// that names the flag. A command that is called off while it asks has no answer,
// and that is not agreement.
func (d accountDeps) consent(ctx context.Context, in io.Reader, prompt io.Writer, yes bool, question string) error {
	if yes {
		return nil
	}
	if in == nil || d.IsTerminal == nil || !d.IsTerminal(in) {
		return exitcodes.Wrap(exitcodes.Usage, errors.New("this needs agreement and there is no terminal to ask on; pass --yes to agree"))
	}
	fmt.Fprintf(prompt, "%s [y/N] ", question)
	line, err := bufio.NewReader(io.LimitReader(until(ctx, in), 4096)).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return errDeclined
	}
	switch strings.ToLower(strings.TrimSpace(line)) {
	case "y", "yes":
		return nil
	default:
		return errDeclined
	}
}

// thisMachine is the service installed on the machine a command runs on, as
// a command asks about it when it was handed nothing else to ask.
//
// It is a variable so that this package's tests can put a machine with no
// service in its place (TestMain). A test that hands a command no service
// of its own would otherwise read the unit of whatever is installed where
// the tests are run, and three of them failed on any machine with a 6net
// service: a developer's, or a host that runs one.
var thisMachine = struct {
	installed  func(sixnet.Service) bool
	supervises func(sixnet.Service) (bool, error)
	takeable   func(context.Context, sixnet.Service) error
	uninstall  func(context.Context, sixnet.Service) error
	// owner is whether another product's service owns the host, and cleanup
	// puts the machine's resolver back.
	owner   func(sixnet.Service) error
	cleanup func(sixnet.Service) error
}{
	installed:  sixnet.Service.Installed,
	supervises: sixnet.Service.Supervises,
	takeable:   func(ctx context.Context, svc sixnet.Service) error { return svc.CheckTakeable(ctx) },
	uninstall:  func(ctx context.Context, svc sixnet.Service) error { return svc.Uninstall(ctx) },
	owner:      sixnet.Service.CheckOwner,
	cleanup:    sixnet.Service.Cleanup,
}

func (d accountDeps) serviceInstalled(svc sixnet.Service) bool {
	if d.ServiceInstalled != nil {
		return d.ServiceInstalled(svc)
	}
	return thisMachine.installed(svc)
}

// uninstallService stops and removes the installed service.
//
// Stopping the daemon can end the session this command was typed in, when
// that session arrives over the overlay, and a Ctrl-C ends the program its
// output is piped to. The removal goes to its end all the same, and so does
// what the command has left to do after it: neither a hangup nor a closed pipe
// ends it. Interrupt and terminate call it off until it begins
// (supervise.Uninstall).
func (d accountDeps) uninstallService(ctx context.Context, svc sixnet.Service) error {
	signal.Ignore(syscall.SIGHUP, syscall.SIGPIPE)
	if d.UninstallService != nil {
		return d.UninstallService(ctx, svc)
	}
	return thisMachine.uninstall(ctx, svc)
}

func (d accountDeps) serviceSupervises(svc sixnet.Service) (bool, error) {
	if d.ServiceSupervises != nil {
		return d.ServiceSupervises(svc)
	}
	return thisMachine.supervises(svc)
}

func (d accountDeps) serviceTakeable(ctx context.Context, svc sixnet.Service) error {
	if d.ServiceTakeable != nil {
		return d.ServiceTakeable(ctx, svc)
	}
	return thisMachine.takeable(ctx, svc)
}

func (d accountDeps) root() bool {
	if d.Euid != nil {
		return d.Euid() == 0
	}
	return os.Geteuid() == 0
}

// installed is the machine's service as these commands reach it, so that a
// test can stand in for it.
type installed struct {
	deps accountDeps
	svc  sixnet.Service
}

func (i installed) Installed() bool                     { return i.deps.serviceInstalled(i.svc) }
func (i installed) Supervises() (bool, error)           { return i.deps.serviceSupervises(i.svc) }
func (i installed) Uninstall(ctx context.Context) error { return i.deps.uninstallService(ctx, i.svc) }
func (i installed) CheckTakeable(ctx context.Context) error {
	return i.deps.serviceTakeable(ctx, i.svc)
}

// defaultAccountDeps is what a person's command runs with. The service it asks
// is thisMachine's, which is what nothing here means.
func defaultAccountDeps(stderr io.Writer) accountDeps {
	return accountDeps{
		OpenBrowser: defaultOpenBrowser,
		JoinAndExchange: func(ctx context.Context, env enroll.Env, store *state.Store) (state.Node, error) {
			return defaultJoinAndExchange(ctx, env, store, stderr)
		},
		IsTerminal: isTerminalReader,
		OpenTTY:    func() (io.ReadWriteCloser, error) { return os.OpenFile("/dev/tty", os.O_RDWR, 0) },
		Hostname:   os.Hostname,
		Euid:       os.Geteuid,
	}
}

func isAccountCommand(cmd string) bool {
	switch cmd {
	case "login", "orgs", "accept", "devices", "share", "unshare", "policy", "tag", "link", "logout":
		return true
	default:
		return false
	}
}

func runAccountCommand(ctx context.Context, args []string, in io.Reader, out, stderr io.Writer, deps accountDeps) error {
	cmd := args[0]
	f := flag.NewFlagSet(cmd, flag.ContinueOnError)
	f.SetOutput(io.Discard)

	var dir, accountsOrigin, label, orgSlug, kind, ifMatch string
	var noBrowser, asJSON, yes bool

	f.StringVar(&dir, "state-dir", "", "device state directory")
	f.StringVar(&accountsOrigin, "accounts-origin", "", "accounts service origin (default https://login.6net.io)")

	switch cmd {
	case "login":
		f.StringVar(&label, "label", "", "device label (defaults to hostname)")
		f.BoolVar(&noBrowser, "no-browser", false, "do not open a browser automatically")
		f.BoolVar(&yes, "yes", false, "agree to add a machine that is on 6net already to this account")
	case "orgs", "devices":
		f.BoolVar(&asJSON, "json", false, "emit JSON")
	case "accept", "logout":
	case "share":
		f.StringVar(&orgSlug, "org", "", "organization slug (required)")
		f.StringVar(&kind, "kind", "", "service kind: ssh, desk, or api (required)")
	case "unshare":
		f.StringVar(&orgSlug, "org", "", "organization slug (required)")
	case "policy":
		f.StringVar(&orgSlug, "org", "", "organization slug (required)")
		f.StringVar(&ifMatch, "if-match", "", "expected ETag for optimistic concurrency")
		f.BoolVar(&asJSON, "json", false, "emit JSON")
	case "tag", "link":
		f.StringVar(&orgSlug, "org", "", "organization slug (required)")
		f.BoolVar(&asJSON, "json", false, "emit JSON")
	}

	bad := exitcodes.Wrap(exitcodes.Usage, errors.New("invalid command or arguments, see 6net --help"))
	positional, err := parseInterspersed(f, args[1:])
	if err != nil {
		if errors.Is(err, flag.ErrHelp) {
			help(out, "6net "+cmd, f)
			return nil
		}
		return bad
	}

	// Refuse invite link or token positional arguments before doing anything else.
	if cmd == "accept" && len(positional) > 0 {
		return exitcodes.Wrap(exitcodes.Usage, errors.New("accept does not take an invite link or token as a command-line argument (arguments appear in shell history and process lists); run `6net accept` and paste it when prompted or pipe it on stdin"))
	}
	if cmd == "link" && len(positional) > 1 && positional[0] == "accept" {
		return exitcodes.Wrap(exitcodes.Usage, errors.New("link accept does not take a link token as a command-line argument (arguments appear in shell history and process lists); run `6net link accept --org <slug>` and paste it when prompted or pipe it on stdin"))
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

	switch cmd {
	case "login":
		if len(positional) != 0 {
			return bad
		}
		return cmdLogin(ctx, p, accountsOrigin, label, noBrowser, yes, in, out, stderr, deps)
	case "orgs":
		if len(positional) != 0 {
			return bad
		}
		return cmdOrgs(ctx, p, accountsOrigin, asJSON, out, deps)
	case "accept":
		return cmdAccept(ctx, p, accountsOrigin, in, out, stderr, deps)
	case "devices":
		if len(positional) != 0 {
			return bad
		}
		return cmdDevices(ctx, p, accountsOrigin, asJSON, out, deps)
	case "share":
		if len(positional) != 1 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net share <port> --org <slug> --kind <ssh|desk|api>"))
		}
		return cmdShare(ctx, p, accountsOrigin, positional[0], orgSlug, kind, out, deps)
	case "unshare":
		if len(positional) != 1 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net unshare <port> --org <slug>"))
		}
		return cmdUnshare(ctx, p, accountsOrigin, positional[0], orgSlug, out, deps)
	case "policy":
		return cmdPolicy(ctx, p, accountsOrigin, positional, orgSlug, ifMatch, asJSON, in, out, stderr, deps)
	case "tag":
		return cmdTag(ctx, p, accountsOrigin, positional, orgSlug, asJSON, out, deps)
	case "link":
		return cmdLink(ctx, p, accountsOrigin, positional, orgSlug, asJSON, in, out, stderr, deps)
	case "logout":
		if len(positional) != 0 {
			return bad
		}
		return cmdLogout(ctx, p, accountsOrigin, out, stderr, deps)
	default:
		return bad
	}
}

func newAccountsClient(baseURL, token string, deps accountDeps) *accountscli.Client {
	return &accountscli.Client{
		BaseURL:    baseURL,
		Token:      token,
		HTTPClient: deps.HTTPClient,
		Now:        deps.Now,
		Sleep:      deps.Sleep,
	}
}

func cmdLogin(ctx context.Context, p sixnet.ProductConfig, accountsOriginFlag, labelFlag string, noBrowser, yes bool, in io.Reader, out, stderr io.Writer, deps accountDeps) error {
	authStore := &accountscli.AuthStore{Dir: p.StateDir}
	nodeStore := &state.Store{Dir: p.StateDir}

	var storedOrigin string
	if existingCreds, err := authStore.Load(); err == nil {
		storedOrigin = existingCreds.Origin
	}
	baseOrigin, err := accountscli.ResolveOrigin(accountsOriginFlag, os.Getenv(accountscli.EnvOrigin), storedOrigin)
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}

	var deviceLabel string
	if labelFlag != "" {
		deviceLabel, err = accountscli.ValidateLabel(labelFlag)
		if err != nil {
			return exitcodes.Wrap(exitcodes.Usage, err)
		}
	} else {
		host := ""
		if deps.Hostname != nil {
			host, _ = deps.Hostname()
		}
		deviceLabel = accountscli.SanitizeDefaultLabel(host)
	}

	// Check whether this device is already joined locally.
	var existingNodeID string
	switch node, err := nodeStore.LoadNode(); {
	case err == nil:
		existingNodeID = node.NodeID
	case !state.IsNotEnrolled(err):
		return unreadIdentity(p.StateDir, err)
	}

	// On a fresh login, refuse leftover tailscale/ or staged enrollment state
	// under the exclusive state-dir lock before starting OAuth or enrolling,
	// so an interrupted join cannot silently reuse a stale tsnet node key.
	if existingNodeID == "" {
		if err := exclusiveStateDir(p.StateDir, checkCleanFreshState); err != nil {
			return err
		}
	}

	client := newAccountsClient(baseOrigin, "", deps)
	auth, err := client.StartDeviceAuth(ctx, deviceLabel, existingNodeID)
	if err != nil {
		return err
	}

	fmt.Fprintf(out, "Open this URL to approve the login:\n  %s\nCode: %s\n",
		terminal.Text(auth.VerificationURI),
		terminal.Text(auth.UserCode),
	)
	if auth.VerificationURIComplete != "" {
		fmt.Fprintf(out, "Direct link: %s\n", terminal.Text(auth.VerificationURIComplete))
	}

	if !noBrowser && deps.OpenBrowser != nil {
		target := auth.VerificationURIComplete
		if target == "" {
			target = auth.VerificationURI
		}
		// Only auto-open URLs belonging to the normalized trusted accounts origin.
		if strings.HasPrefix(target, baseOrigin+"/") {
			_ = deps.OpenBrowser(target)
		}
	}

	tok, err := client.WaitForToken(ctx, auth)
	if err != nil {
		// Called off with a poll on its way that got no answer: whether that gave a
		// token, and ended the login that is saved here, is not known.
		var answer *accountscli.APIError
		if ctx.Err() != nil && err != ctx.Err() && !errors.As(err, &answer) {
			return fmt.Errorf("the login was called off: %w; the accounts service did not say whether it had been approved. If it had, run `6net login` again", ctx.Err())
		}
		return err
	}

	creds := accountscli.Credentials{
		Origin:      baseOrigin,
		Token:       tok.AccessToken,
		DeviceLabel: deviceLabel,
		NodeID:      existingNodeID,
	}
	client.Token = tok.AccessToken

	// Already-joined device: re-login rebinds on the server without re-enrolling.
	if existingNodeID != "" {
		me, err := client.Me(ctx)
		if ctx.Err() != nil {
			// Called off since it was approved. Where the account has this machine,
			// the approval ended the login that is saved here, and the new one is in
			// its place: that is written down as it would have been a moment later.
			// Any other is ended, and the saved one stays. So does one saved here
			// from another accounts service, which this approval did not end.
			ending, cancel := afterCallOff(ctx)
			defer cancel()
			if err != nil {
				me, err = client.Me(ending)
			}
			if err == nil {
				creds.NodeID = me.Token.NodeID
			}
			saved, loadErr := authStore.Load()
			elsewhere := loadErr == nil && saved.Origin != baseOrigin
			if err != nil || me.Token.NodeID != existingNodeID || elsewhere {
				undone := endLogin(ending, client, authStore, creds)
				if err != nil && loadErr == nil && !elsewhere {
					undone += ". The account did not say whether it has this machine. If it has, the approval ended the login saved here: run `6net login` again"
				}
				return fmt.Errorf("the login was called off: %w; %s", ctx.Err(), undone)
			}
		}
		if err != nil {
			// The login was approved and what it is for is not known yet. It is
			// kept, so that running the command again finds out.
			if saveErr := authStore.Save(creds); saveErr != nil {
				return saveErr
			}
			return err
		}
		switch me.Token.NodeID {
		case existingNodeID:
			if err := authStore.Save(creds); err != nil {
				return err
			}
			fmt.Fprintf(out, "Logged in as %s (device %s rebound).\n", formatAccountName(me.Account), terminal.Text(existingNodeID))
			renderOrgsSummary(out, me.Orgs)
			return nil

		case "":
			// On 6net, and not as a device of this account: another tenant
			// enrolled it. It joins this account as the device it is, if the
			// person here agrees. Until they do the new login is held here and
			// not written: the login this machine had stays as it was.
			creds.NodeID = ""
			return loginAttach(ctx, p, client, authStore, creds, me, existingNodeID, yes, in, out, stderr, deps)

		default:
			creds.NodeID = me.Token.NodeID
			_ = authStore.Save(creds)
			return fmt.Errorf("logged in, but this login is for another device (%s) and not for this machine's (%s); run `6net logout`, then `6net login` again", terminal.Text(me.Token.NodeID), terminal.Text(existingNodeID))
		}
	}

	// Called off since it was approved: nothing was made with it, and a login that
	// was saved here before stays.
	if ctx.Err() != nil {
		ending, cancel := afterCallOff(ctx)
		defer cancel()
		return fmt.Errorf("the login was called off: %w; %s", ctx.Err(), endLogin(ending, client, authStore, creds))
	}

	// Fresh device: enroll, perform in-memory Join+Exchange (never writing enrollment.json), and bind token.
	if err := authStore.Save(creds); err != nil {
		return err
	}
	enrolResp, err := client.Enrol(ctx, deviceLabel)
	if err != nil {
		var apiErr *accountscli.APIError
		if errors.As(err, &apiErr) && apiErr.StatusCode == http.StatusConflict && apiErr.Code == "enrolment_held" {
			return exitcodes.Wrap(exitcodes.Temporary, apiErr)
		}
		return err
	}

	var joinedNode state.Node
	err = exclusiveStateDir(p.StateDir, func(store *state.Store) error {
		if err := checkCleanFreshState(store); err != nil {
			return err
		}
		env, err := enroll.EnvFromEnrollment(enrolResp.Enrollment, enroll.EnrollmentOptions{
			Hostname: deviceLabel,
			StateDir: store.Dir,
		})
		if err != nil {
			return err
		}
		env.Product = p
		env.Interface = false
		// 6net's own accounts made this identity, which is what lets
		// `6net logout` say later that nobody else holds it.
		env.Via = state.ViaLogin
		joinedNode, err = deps.JoinAndExchange(ctx, env, store)
		return err
	})
	if err != nil {
		return err
	}

	if err := client.BindDevice(ctx, joinedNode.NodeID); err != nil {
		return fmt.Errorf("device joined as %s, but binding the CLI token failed (%w); run `6net login` again to bind", terminal.Text(joinedNode.NodeID), err)
	}

	creds.NodeID = joinedNode.NodeID
	if err := authStore.Save(creds); err != nil {
		return err
	}

	fmt.Fprintf(out, "Logged in and joined as %s (%s).\n", terminal.Text(deviceLabel), terminal.Text(joinedNode.NodeID))
	renderEnrolledNetworks(out, enrolResp.Networks)
	fmt.Fprintln(out, "Run `6net serve` (or `sudo 6net install`) to keep the network connection running.")
	return nil
}

// afterCallOff is ctx for what a login still has to ask of the account when it was
// called off, which is not for long: ten seconds, with what the answer to its
// approval may have taken.
func afterCallOff(ctx context.Context) (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second-accountscli.PollSettles)
}

// endLogin ends a new login that nothing has written down, creds, and says what
// became of it.
func endLogin(ctx context.Context, client *accountscli.Client, authStore *accountscli.AuthStore, creds accountscli.Credentials) string {
	if err := client.EndToken(ctx); err == nil {
		return "the new login was ended"
	}
	// The only copy of the token is this one. Where this machine had no login it
	// is written down, so that `6net logout` can end it. Where it had one, that
	// one is not replaced by a login nobody agreed to.
	if _, err := authStore.Load(); err != nil {
		if err := authStore.Save(creds); err == nil {
			// A logout removes the device its login is bound to, which this may be.
			if creds.NodeID != "" {
				return "the new login could not be ended at the accounts service, and was saved; run `6net login` again to settle it"
			}
			return "the new login could not be ended at the accounts service; run `6net logout` to end it"
		}
	}
	return "the new login could not be ended at the accounts service; end it from the account's page, or it expires on its own"
}

// loginAttach adds a machine that is on 6net already to the account that just
// logged in. The machine keeps its key, its credential and whatever it belongs
// to, and gains an address in each of the account's organisations.
//
// The browser approval said who the account is. This is the machine's side of
// it: the person at this machine agreeing that it joins that account, asked
// here because only now is it known that the account does not have the
// machine. Without that agreement the new login is ended and nothing is
// attached. creds is the new login, which nothing has written down yet: it
// replaces whatever login this machine had only once the person has agreed.
func loginAttach(
	ctx context.Context,
	p sixnet.ProductConfig,
	client *accountscli.Client,
	authStore *accountscli.AuthStore,
	creds accountscli.Credentials,
	me accountscli.MeResponse,
	nodeID string,
	yes bool,
	in io.Reader,
	out, stderr io.Writer,
	deps accountDeps,
) error {
	account := formatAccountName(me.Account)

	// Before anything is asked, written or made: the login is not written into
	// a directory that is another account's, and no enrolment is made for a
	// machine this command cannot add.
	if err := deps.owned(p.StateDir); err != nil {
		undone := "the new login was ended"
		if endErr := client.EndToken(ctx); endErr != nil {
			undone = "the new login could not be ended at the accounts service; end it from the account's page, or it expires on its own"
		}
		return fmt.Errorf("%w; %s", err, undone)
	}

	// What is agreed to is said first: every organization the machine would be
	// put in, and that it goes on to follow the account. With --yes the same
	// is said and not asked.
	what := describeAccount(nodeID, account, creds.DeviceLabel, me.Orgs)
	if yes {
		fmt.Fprintln(stderr, what)
	}
	if err := deps.consent(ctx, in, stderr, yes, what+"\nAdd this machine to that account?"); err != nil {
		// Nothing was agreed to, so the new login is ended: left behind it
		// would be a token nobody is using. It was never written here, so the
		// login this machine had before, if it had one, is untouched.
		// That is asked of the account also when this command was called off
		// at the question, and not for long then.
		ending, cancel := afterCallOff(ctx)
		defer cancel()
		undone := endLogin(ending, client, authStore, creds)
		if errors.Is(err, errDeclined) {
			return fmt.Errorf("this machine was not added to %s, and nothing about it was changed; %s", account, undone)
		}
		return fmt.Errorf("this machine is on 6net already and was not added to %s: %w; %s", account, err, undone)
	}
	if err := authStore.Save(creds); err != nil {
		return err
	}

	enrolResp, err := client.Enrol(ctx, creds.DeviceLabel)
	if err != nil {
		var apiErr *accountscli.APIError
		if errors.As(err, &apiErr) && apiErr.StatusCode == http.StatusConflict && apiErr.Code == "enrolment_held" {
			return exitcodes.Wrap(exitcodes.Temporary, apiErr)
		}
		return err
	}

	result, err := deps.attach(ctx, attach.Options{
		Product:    p,
		Dir:        p.StateDir,
		NodeID:     nodeID,
		Enrollment: enrolResp.Enrollment,
		Via:        state.ViaLogin,
		Say:        sayTo(stderr),
	})
	if err != nil {
		return fmt.Errorf("logged in, but this machine was not added to the account: %w", err)
	}

	if err := bindAfterAttach(ctx, client, result.NodeID, stderr, deps); err != nil {
		return fmt.Errorf("this machine was added to the account as %s, but binding the CLI token failed (%w); run `6net login` again to bind", terminal.Text(result.NodeID), err)
	}
	creds.NodeID = result.NodeID
	if err := authStore.Save(creds); err != nil {
		return err
	}

	fmt.Fprintf(out, "Logged in as %s. This machine (%s) was added to the account as %s and keeps what it already belonged to.\n",
		account, terminal.Text(result.NodeID), terminal.Text(creds.DeviceLabel))
	renderEnrolledNetworks(out, enrolResp.Networks)
	return nil
}

// describeAccount says what adding the machine to an account agrees to: the
// organizations the account belongs to today, by name, and that the machine
// goes on to follow the account.
func describeAccount(nodeID, account, label string, orgs []accountscli.OrgSummary) string {
	var text strings.Builder
	fmt.Fprintf(&text, "This machine is on 6net already, as device %s, and not as a device of %s.\n",
		terminal.Text(nodeID), account)
	fmt.Fprintf(&text, "Adding it gives this machine to that account, as %q. It gets an address in the network of every\n"+
		"organization the account belongs to that is open. The account's organizations today are:\n", terminal.Text(label))
	if len(orgs) == 0 {
		text.WriteString("  (none that the accounts service names)\n")
	}
	for _, org := range orgs {
		name := terminal.Text(org.Name)
		if name == "" {
			name = "an organization with no name"
		}
		if org.Personal {
			name += " (personal)"
		}
		status := "pending"
		if org.InForce {
			status = "active"
		} else if org.Status != "" {
			status = terminal.Text(org.Status)
		}
		fmt.Fprintf(&text, "  %s (%s)  [%s]\n", name, terminal.Text(org.Slug), status)
	}
	text.WriteString(attachFollows)
	text.WriteString(attachGains)
	return text.String()
}

func renderEnrolledNetworks(out io.Writer, networks []accountscli.EnrolledNetwork) {
	if len(networks) == 0 {
		return
	}
	fmt.Fprintln(out, "Organizations:")
	for _, n := range networks {
		prefix := terminal.Text(n.Prefix)
		if prefix == "" {
			prefix = "(pending)"
		}
		status := "active"
		if n.Pending {
			status = "pending"
		}
		fmt.Fprintf(out, "  %s (%s)  %s  [%s]\n", terminal.Text(n.Name), terminal.Text(n.Slug), prefix, status)
	}
}

func loadAuthenticatedClient(stateDir, accountsOriginFlag string, deps accountDeps) (*accountscli.Client, accountscli.Credentials, error) {
	authStore := &accountscli.AuthStore{Dir: stateDir}
	creds, err := authStore.Load()
	if err != nil {
		return nil, accountscli.Credentials{}, err
	}
	baseOrigin, err := accountscli.ResolveStoredOrigin(creds, accountsOriginFlag, os.Getenv(accountscli.EnvOrigin))
	if err != nil {
		return nil, accountscli.Credentials{}, exitcodes.Wrap(exitcodes.Usage, err)
	}
	return newAccountsClient(baseOrigin, creds.Token, deps), creds, nil
}

func cmdOrgs(ctx context.Context, p sixnet.ProductConfig, accountsOriginFlag string, asJSON bool, out io.Writer, deps accountDeps) error {
	client, _, err := loadAuthenticatedClient(p.StateDir, accountsOriginFlag, deps)
	if err != nil {
		return err
	}
	me, err := client.Me(ctx)
	if err != nil {
		return err
	}
	if asJSON {
		return json.NewEncoder(out).Encode(me)
	}
	if len(me.Orgs) == 0 {
		fmt.Fprintln(out, "No organizations.")
		return nil
	}
	renderOrgsSummary(out, me.Orgs)
	return nil
}

func renderOrgsSummary(out io.Writer, orgs []accountscli.OrgSummary) {
	if len(orgs) == 0 {
		return
	}
	tw := tabwriter.NewWriter(out, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "NAME\tSLUG\tROLE\tPREFIX\tSTATUS")
	for _, o := range orgs {
		name := terminal.Text(o.Name)
		if o.Personal {
			name += " (personal)"
		}
		prefix := terminal.Text(o.Prefix)
		if prefix == "" {
			prefix = "-"
		}
		status := "pending"
		if o.InForce {
			status = "active"
		} else if o.Status != "" {
			status = terminal.Text(o.Status)
		}
		fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%s\n", name, terminal.Text(o.Slug), terminal.Text(o.Role), prefix, status)
	}
	_ = tw.Flush()
}

func cmdAccept(ctx context.Context, p sixnet.ProductConfig, accountsOriginFlag string, in io.Reader, out, stderr io.Writer, deps accountDeps) error {
	client, _, err := loadAuthenticatedClient(p.StateDir, accountsOriginFlag, deps)
	if err != nil {
		return err
	}
	if in == nil {
		return exitcodes.Wrap(exitcodes.Usage, errors.New("no invite link or token provided"))
	}
	if deps.IsTerminal != nil && deps.IsTerminal(in) {
		// The page asks which devices come in. A CLI login may speak for its
		// own device alone, so here the person is told and not asked.
		fmt.Fprint(stderr, "All your devices join the organization with you, except any you keep out of it or that it has taken out.\n"+
			"To leave one out first, open the invite link in a browser instead.\n"+
			"Paste invite link or token: ")
	}

	reader := bufio.NewReader(io.LimitReader(until(ctx, in), 4096))
	line, readErr := reader.ReadString('\n')
	if readErr != nil && !errors.Is(readErr, io.EOF) {
		return errors.New("failed to read invite link or token")
	}

	token, err := accountscli.ExtractInviteToken(line)
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}

	resp, err := client.AcceptInvite(ctx, token)
	if err != nil {
		return err
	}

	orgName := terminal.Text(resp.Org.Name)
	orgSlug := terminal.Text(resp.Org.Slug)
	if resp.Result == "already_member" {
		fmt.Fprintf(out, "Already a member of %s (%s).\n", orgName, orgSlug)
		return nil
	}
	if resp.InForce {
		fmt.Fprintf(out, "Joined %s (%s).\n", orgName, orgSlug)
	} else {
		fmt.Fprintf(out, "Joined %s (%s) (taking effect).\n", orgName, orgSlug)
	}
	switch {
	case resp.Devices == nil:
		// The service does not say which devices are in, or whether owners let
		// each one in there.
		fmt.Fprintf(out, "All your devices come in with you, except any you keep out of %s or that %s has taken out. If its owners let devices in themselves, each of yours waits for that.\n", orgName, orgName)
	case len(resp.Devices) == 0:
		fmt.Fprintln(out, "6net knows of no devices of yours.")
	default:
		fmt.Fprintln(out, "Your devices, as they stand now. One that joined 6net only a moment ago may not be listed.")
		named := map[string]int{}
		for _, d := range resp.Devices {
			named[terminal.Text(d.Name)]++
		}
		for _, d := range resp.Devices {
			fmt.Fprintf(out, "  %s: %s\n", arrivalName(d, named[terminal.Text(d.Name)] > 1), arrivalText(d.State, orgName))
		}
	}
	fmt.Fprintf(out, "You can keep a device out later, on the device's own page at %s\n", client.BaseURL)
	return nil
}

// arrivalName is what a device is called where a person is told how it stands:
// its name, or its id where it has none. One that shares its name with another is
// told by both, the id as `6net devices` prints it.
func arrivalName(d accountscli.Arrival, shared bool) string {
	name, id := terminal.Text(d.Name), terminal.Text(d.NodeID)
	var about []string
	if name == "" {
		name = id
	} else if shared {
		about = append(about, "id "+id)
	}
	if d.ThisDevice {
		about = append(about, "this device")
	}
	if len(about) > 0 {
		name += " (" + strings.Join(about, ", ") + ")"
	}
	return name
}

// arrivalText is how a device stands in the organization its person has just
// joined. A word from a later service is told as one that could not be told.
func arrivalText(state, org string) string {
	switch state {
	case accountscli.ArrivalKeptOut:
		return "you keep it out of " + org + "."
	case accountscli.ArrivalExpired:
		return "its sign-in has expired. Sign in on it again."
	case accountscli.ArrivalIn:
		return "it is in " + org + "."
	case accountscli.ArrivalTakenOut:
		return "an owner of " + org + " took it out. It stays out until an owner lets it in."
	case accountscli.ArrivalWaiting:
		return "it waits for an owner of " + org + " to let it in."
	case accountscli.ArrivalNotYet:
		return "it is not in " + org + " yet. It has not finished joining 6net, or its place there is still being made."
	default:
		return "6net could not tell how it stands in " + org + "."
	}
}

func cmdDevices(ctx context.Context, p sixnet.ProductConfig, accountsOriginFlag string, asJSON bool, out io.Writer, deps accountDeps) error {
	client, _, err := loadAuthenticatedClient(p.StateDir, accountsOriginFlag, deps)
	if err != nil {
		return err
	}
	devices, err := client.Devices(ctx)
	if err != nil {
		return err
	}
	if asJSON {
		return json.NewEncoder(out).Encode(map[string]any{"devices": devices})
	}
	if len(devices) == 0 {
		fmt.Fprintln(out, "No devices.")
		return nil
	}
	for i, d := range devices {
		if i > 0 {
			fmt.Fprintln(out)
		}
		name := terminal.Text(d.Name)
		if name == "" {
			name = "(unnamed)"
		}
		var tags []string
		if d.ThisDevice {
			tags = append(tags, "this device")
		}
		if d.Removing {
			tags = append(tags, "removing")
		}
		if d.Expired {
			tags = append(tags, "sign-in expired")
		}
		if d.NeedsAttention {
			tags = append(tags, "needs attention: 6net could not remove it")
		}
		header := fmt.Sprintf("%s  %s", name, terminal.Text(d.NodeID))
		if len(tags) > 0 {
			header += "  [" + strings.Join(tags, ", ") + "]"
		}
		fmt.Fprintln(out, header)
		if d.LastSeenAt != "" {
			fmt.Fprintf(out, "  last seen: %s\n", terminal.Text(d.LastSeenAt))
		}
		switch {
		case d.Expired && d.SignInExpiresAt != "":
			fmt.Fprintf(out, "  sign-in expired: %s; run `6net login` on it to sign in again\n", terminal.Text(d.SignInExpiresAt))
		case d.Expired:
			fmt.Fprintln(out, "  sign-in expired; run `6net login` on it to sign in again")
		case d.SignInExpiresAt != "":
			fmt.Fprintf(out, "  signed in until: %s\n", terminal.Text(d.SignInExpiresAt))
		}
		for _, a := range d.Addresses {
			fmt.Fprintf(out, "  %s: %s\n", terminal.Text(a.Slug), terminal.Text(a.Address))
		}
		if len(d.Shares) > 0 {
			var parts []string
			for _, s := range d.Shares {
				parts = append(parts, fmt.Sprintf("%s:%d (%s)", terminal.Text(s.Slug), s.Port, terminal.Text(s.Kind)))
			}
			fmt.Fprintf(out, "  shares: %s\n", strings.Join(parts, ", "))
		}
	}
	return nil
}

// toAskAgain is whether err is the accounts service's answer that it could not
// find out what it had to know. A share, an unshare and whatever only reads have
// changed nothing then, and the same request can be made again. A change that
// the service passes on may have been made all the same: see mayBeDone.
func toAskAgain(err error) bool {
	var answered *accountscli.APIError
	return errors.As(err, &answered) && answered.StatusCode == http.StatusServiceUnavailable && answered.Code == "retry"
}

func cmdShare(ctx context.Context, p sixnet.ProductConfig, accountsOriginFlag, portArg, orgFlag, kindFlag string, out io.Writer, deps accountDeps) error {
	port, err := accountscli.ValidatePort(portArg)
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}
	orgSlug, err := accountscli.ValidateShareOrg(orgFlag)
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}
	if err := accountscli.ValidateShareKind(kindFlag); err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}

	client, _, err := loadAuthenticatedClient(p.StateDir, accountsOriginFlag, deps)
	if err != nil {
		return err
	}
	resp, err := client.SharePort(ctx, orgSlug, port, kindFlag)
	if toAskAgain(err) {
		return fmt.Errorf("could not share port %d in %s: 6net could not find out whether this device has an address there, and changed nothing (%w)\n"+
			"Run the same command again in a moment", port, orgSlug, err)
	}
	if err != nil {
		return err
	}

	shownPort := resp.Port
	if shownPort == 0 {
		shownPort = port
	}
	orgName := terminal.Text(resp.Org.Name)
	if orgName == "" {
		orgName = terminal.Text(resp.Org.Slug)
	}
	if orgName == "" {
		orgName = terminal.Text(orgSlug)
	}

	if resp.GatewayAccess || kindFlag == "api" {
		fmt.Fprintf(out, "Port %d is open to your other devices in %s, and to 6net's gateway. %s's other members cannot reach it.\n", shownPort, orgName, orgName)
	} else {
		fmt.Fprintf(out, "Port %d is open to your other devices in %s. %s's other members and 6net's gateway cannot reach it.\n", shownPort, orgName, orgName)
	}
	if !resp.InForce {
		fmt.Fprintln(out, "Change queued and taking effect.")
	}
	return nil
}

func cmdUnshare(ctx context.Context, p sixnet.ProductConfig, accountsOriginFlag, portArg, orgFlag string, out io.Writer, deps accountDeps) error {
	port, err := accountscli.ValidatePort(portArg)
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}
	orgSlug, err := accountscli.ValidateShareOrg(orgFlag)
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}

	client, _, err := loadAuthenticatedClient(p.StateDir, accountsOriginFlag, deps)
	if err != nil {
		return err
	}
	resp, err := client.UnsharePort(ctx, orgSlug, port)
	if toAskAgain(err) {
		return fmt.Errorf("port %d may still be open in %s: 6net could not find out what is open there, and changed nothing (%w)\n"+
			"Run the same command again in a moment", port, orgSlug, err)
	}
	if err != nil {
		return err
	}

	shownPort := resp.Port
	if shownPort == 0 {
		shownPort = port
	}
	orgName := terminal.Text(resp.Org.Name)
	if orgName == "" {
		orgName = terminal.Text(resp.Org.Slug)
	}
	if orgName == "" {
		orgName = terminal.Text(orgSlug)
	}

	fmt.Fprintf(out, "Port %d is no longer shared in %s.\n", shownPort, orgName)
	if !resp.InForce {
		fmt.Fprintln(out, "Change queued and taking effect.")
	}
	return nil
}

const maxPolicyFileBytes = 256 * 1024

func cmdPolicy(ctx context.Context, p sixnet.ProductConfig, accountsOriginFlag string, positional []string, orgFlag, ifMatch string, asJSON bool, in io.Reader, out, stderr io.Writer, deps accountDeps) error {
	policyUsage := exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net policy <get|validate|set|clear> --org <slug> [file|-]"))
	if len(positional) == 0 {
		return policyUsage
	}
	sub := positional[0]
	orgSlug, err := accountscli.ValidateShareOrg(orgFlag)
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}

	client, _, err := loadAuthenticatedClient(p.StateDir, accountsOriginFlag, deps)
	if err != nil {
		return err
	}

	switch sub {
	case "get":
		if len(positional) != 1 {
			return policyUsage
		}
		resp, err := client.GetPolicy(ctx, orgSlug)
		if err != nil {
			return nothingChanged(err)
		}
		if asJSON {
			enc := json.NewEncoder(out)
			enc.SetIndent("", "  ")
			return enc.Encode(resp)
		}
		if resp.Policy == nil || *resp.Policy == "" {
			fmt.Fprintln(out, "// No access policy configured (default-deny).")
		} else {
			fmt.Fprint(out, *resp.Policy)
			if !strings.HasSuffix(*resp.Policy, "\n") {
				fmt.Fprintln(out)
			}
		}
		fmt.Fprintf(stderr, "etag: %s (revision %d)\n", terminal.Text(resp.ETag), resp.Revision)
		return nil

	case "validate":
		if len(positional) != 2 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net policy validate --org <slug> <file|->"))
		}
		raw, err := readPolicySource(ctx, positional[1], in)
		if err != nil {
			return err
		}
		resp, err := client.ValidatePolicy(ctx, orgSlug, raw)
		if err != nil {
			return nothingChanged(err)
		}
		if asJSON {
			enc := json.NewEncoder(out)
			enc.SetIndent("", "  ")
			return enc.Encode(resp)
		}
		fmt.Fprintf(out, "Valid policy (%d tests passed, %d compiled rules).\n", resp.TestsPassed, resp.CompiledRules)
		printPolicyWarnings(stderr, resp.Warnings)
		return nil

	case "set":
		if len(positional) != 2 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net policy set --org <slug> [--if-match ETAG] <file|->"))
		}
		raw, err := readPolicySource(ctx, positional[1], in)
		if err != nil {
			return err
		}
		resp, err := client.SetPolicy(ctx, orgSlug, raw, ifMatch)
		if err != nil {
			return mayBeDone(err, "The policy may have been saved. Before you set it again, see what is there: `6net policy get --org %s`", orgSlug)
		}
		if asJSON {
			enc := json.NewEncoder(out)
			enc.SetIndent("", "  ")
			return enc.Encode(resp)
		}
		tests := 0
		if resp.TestsPassed != nil {
			tests = *resp.TestsPassed
		}
		fmt.Fprintf(out, "Policy saved (revision %d, etag %s, %d tests passed).\n", resp.Revision, terminal.Text(resp.ETag), tests)
		printPolicyWarnings(stderr, resp.Warnings)
		return nil

	case "clear":
		if len(positional) != 1 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net policy clear --org <slug> [--if-match ETAG]"))
		}
		resp, err := client.ClearPolicy(ctx, orgSlug, ifMatch)
		if err != nil {
			return mayBeDone(err, "The policy may have been cleared. Before you clear it again, see what is there: `6net policy get --org %s`", orgSlug)
		}
		if asJSON {
			enc := json.NewEncoder(out)
			enc.SetIndent("", "  ")
			return enc.Encode(resp)
		}
		fmt.Fprintf(out, "Policy cleared (revision %d, reverted to default-deny).\n", resp.Revision)
		return nil

	default:
		return policyUsage
	}
}

// nothingChanged adds to an error of a command that only reads that the same
// command can be run again, where the service's answer says to ask again.
func nothingChanged(err error) error {
	if !toAskAgain(err) {
		return err
	}
	return fmt.Errorf("%w\nNothing was changed. Run the same command again in a moment", err)
}

// mayBeDone adds to an error of a change what the person should know and do if
// the change was made all the same: no answer came, or one that does not say. A
// refusal says that it was not made, and so does a service that is not ready to
// be asked or was never reached.
func mayBeDone(err error, format string, args ...any) error {
	var answered *accountscli.APIError
	if errors.As(err, &answered) && (answered.StatusCode < 500 || answered.Code == "not_ready") {
		return err
	}
	var reached *net.OpError
	if errors.As(err, &reached) && reached.Op == "dial" {
		return err
	}
	return fmt.Errorf("%w\n%s", err, fmt.Sprintf(format, args...))
}

func printPolicyWarnings(stderr io.Writer, warnings []accountscli.PolicyWarning) {
	for _, w := range warnings {
		fmt.Fprintf(stderr, "warning [%s] %s: %s\n", terminal.Text(w.Code), terminal.Text(w.Path), terminal.Text(w.Message))
	}
}

func cmdTag(ctx context.Context, p sixnet.ProductConfig, accountsOriginFlag string, positional []string, orgFlag string, asJSON bool, out io.Writer, deps accountDeps) error {
	tagUsage := exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net tag <set|clear> --org <slug> <node-id> [tag:name...]"))
	if len(positional) < 2 {
		return tagUsage
	}
	sub := positional[0]
	nodeID := strings.TrimSpace(positional[1])
	if nodeID == "" {
		return tagUsage
	}
	orgSlug, err := accountscli.ValidateShareOrg(orgFlag)
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}

	var tags []string
	switch sub {
	case "set":
		if len(positional) < 3 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net tag set --org <slug> <node-id> <tag:name> [tag:name...]"))
		}
		tags = positional[2:]
	case "clear":
		if len(positional) != 2 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net tag clear --org <slug> <node-id>"))
		}
		tags = []string{}
	default:
		return tagUsage
	}

	client, _, err := loadAuthenticatedClient(p.StateDir, accountsOriginFlag, deps)
	if err != nil {
		return err
	}
	resp, err := client.SetNodeTags(ctx, orgSlug, nodeID, tags)
	if err != nil {
		// No command shows a node's tags. The list replaces the one before it,
		// so the same command again is the way to be sure.
		done, then := "set", "these tags and no others"
		if len(tags) == 0 {
			done, then = "cleared", "no tags"
		}
		return mayBeDone(err, "The tags on node %s may have been %s. It is safe to run the same command again: the node then has %s", terminal.Text(nodeID), done, then)
	}
	if asJSON {
		enc := json.NewEncoder(out)
		enc.SetIndent("", "  ")
		return enc.Encode(resp)
	}
	if len(resp.Tags) == 0 {
		fmt.Fprintf(out, "Cleared tags on node %s in %s.\n", terminal.Text(resp.NodeID), terminal.Text(orgSlug))
		return nil
	}
	safeTags := make([]string, len(resp.Tags))
	for i, t := range resp.Tags {
		safeTags[i] = terminal.Text(t)
	}
	fmt.Fprintf(out, "Tags on node %s in %s: %s\n", terminal.Text(resp.NodeID), terminal.Text(orgSlug), strings.Join(safeTags, ", "))
	return nil
}

func cmdLink(ctx context.Context, p sixnet.ProductConfig, accountsOriginFlag string, positional []string, orgFlag string, asJSON bool, in io.Reader, out, stderr io.Writer, deps accountDeps) error {
	linkUsage := exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net link <list|offer|accept|revoke> --org <slug> [target]"))
	if len(positional) == 0 {
		return linkUsage
	}
	sub := positional[0]
	orgSlug, err := accountscli.ValidateShareOrg(orgFlag)
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}

	client, _, err := loadAuthenticatedClient(p.StateDir, accountsOriginFlag, deps)
	if err != nil {
		return err
	}

	switch sub {
	case "list":
		if len(positional) != 1 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net link list --org <slug>"))
		}
		resp, err := client.ListLinks(ctx, orgSlug)
		if err != nil {
			return nothingChanged(err)
		}
		if asJSON {
			enc := json.NewEncoder(out)
			enc.SetIndent("", "  ")
			return enc.Encode(resp)
		}
		if len(resp.Outgoing) == 0 && len(resp.Incoming) == 0 {
			fmt.Fprintln(out, "No cross-organization links.")
			return nil
		}
		tw := tabwriter.NewWriter(out, 0, 0, 2, ' ', 0)
		fmt.Fprintln(tw, "DIRECTION\tORG\tSTATUS\tID")
		for _, l := range resp.Outgoing {
			fmt.Fprintf(tw, "outgoing\t%s\t%s\t%s\n", terminal.Text(l.Consumer.Slug), terminal.Text(l.Status), terminal.Text(l.ID))
		}
		for _, l := range resp.Incoming {
			fmt.Fprintf(tw, "incoming\t%s\t%s\t%s\n", terminal.Text(l.Provider.Slug), terminal.Text(l.Status), terminal.Text(l.ID))
		}
		_ = tw.Flush()
		return nil

	case "offer":
		if len(positional) != 2 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net link offer --org <slug> <consumer-slug>"))
		}
		consumerSlug, err := accountscli.ValidateShareOrg(positional[1])
		if err != nil {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("invalid consumer organization slug"))
		}
		resp, err := client.OfferLink(ctx, orgSlug, consumerSlug)
		if err != nil {
			// The service keeps no token it could show again, and refuses a
			// second offer while the first is open.
			return mayBeDone(err, "The link may have been offered. Before you offer it again, see what is there: `6net link list --org %[1]s`\n"+
				"If it shows an outgoing link to %[2]s that is pending and that no other owner offered, its token cannot be shown again: "+
				"revoke it with `6net link revoke --org %[1]s <link-id>`, then offer the link again", orgSlug, consumerSlug)
		}
		if asJSON {
			enc := json.NewEncoder(out)
			enc.SetIndent("", "  ")
			return enc.Encode(resp)
		}
		fmt.Fprintf(out, "Link offer created (id %s) for %s.\n", terminal.Text(resp.Link.ID), terminal.Text(consumerSlug))
		fmt.Fprintf(out, "One-time token: %s\n", terminal.Text(resp.Token))
		fmt.Fprintf(out, "An owner of %s can accept with:\n  6net link accept --org %s\n", terminal.Text(consumerSlug), terminal.Text(consumerSlug))
		return nil

	case "accept":
		if len(positional) != 1 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net link accept --org <slug> (paste token when prompted or pipe on stdin)"))
		}
		if in == nil {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("no link token provided"))
		}
		if deps.IsTerminal != nil && deps.IsTerminal(in) {
			fmt.Fprint(stderr, "Paste link token: ")
		}
		reader := bufio.NewReader(io.LimitReader(until(ctx, in), 4096))
		line, readErr := reader.ReadString('\n')
		if readErr != nil && !errors.Is(readErr, io.EOF) {
			return errors.New("failed to read link token")
		}
		token := strings.TrimSpace(line)
		if token == "" || strings.ContainsAny(token, " \t\r\n") {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("link token must be a single non-empty token without spaces"))
		}
		link, err := client.AcceptLink(ctx, orgSlug, token)
		if err != nil {
			return mayBeDone(err, "The link may have been accepted, and a token is accepted only once. Before you try it again, see what is there: `6net link list --org %s`\n"+
				"An incoming link that was accepted is active", orgSlug)
		}
		if asJSON {
			enc := json.NewEncoder(out)
			enc.SetIndent("", "  ")
			return enc.Encode(link)
		}
		fmt.Fprintf(out, "Linked %s -> %s (id %s, status %s).\n",
			terminal.Text(link.Provider.Slug),
			terminal.Text(link.Consumer.Slug),
			terminal.Text(link.ID),
			terminal.Text(link.Status),
		)
		return nil

	case "revoke":
		if len(positional) != 2 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net link revoke --org <slug> <link-id>"))
		}
		linkID := strings.TrimSpace(positional[1])
		if linkID == "" {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("usage: 6net link revoke --org <slug> <link-id>"))
		}
		link, err := client.RevokeLink(ctx, orgSlug, linkID)
		if err != nil {
			return mayBeDone(err, "The link may have been revoked. Before you revoke it again, see what is there: `6net link list --org %s`\n"+
				"A link that was revoked is not in the list", orgSlug)
		}
		if asJSON {
			enc := json.NewEncoder(out)
			enc.SetIndent("", "  ")
			return enc.Encode(link)
		}
		fmt.Fprintf(out, "Revoked link %s (%s -> %s).\n",
			terminal.Text(link.ID),
			terminal.Text(link.Provider.Slug),
			terminal.Text(link.Consumer.Slug),
		)
		return nil

	default:
		return linkUsage
	}
}

// namedReader is a file that its first read opens, for until: the name may be a
// pipe's, as a shell's <(command) is, and to open one waits for its writer. Or it
// is a terminal's, as /dev/stdin may be, and that may be gone. It is read and no
// more: it does not become the program's own terminal, whose closing ends it. The
// file is closed at its end, or with the program.
type namedReader struct {
	path     string
	file     *os.File
	terminal bool
}

func (n *namedReader) Read(p []byte) (int, error) {
	if n.file == nil {
		file, err := os.OpenFile(n.path, os.O_RDONLY|unix.O_NOCTTY, 0)
		if err != nil {
			return 0, err
		}
		n.file, n.terminal = file, isTerminalReader(file)
	}
	read, err := n.file.Read(p)
	if err == io.EOF && n.terminal && hungUp(n.file) {
		err = errTerminalGone
	}
	if err != nil {
		n.file.Close()
	}
	return read, err
}

func readPolicySource(ctx context.Context, path string, in io.Reader) (string, error) {
	if path != "-" {
		in = &namedReader{path: path}
	}
	raw, err := io.ReadAll(io.LimitReader(until(ctx, in), maxPolicyFileBytes+1))
	if err != nil {
		return "", err
	}
	if len(raw) > maxPolicyFileBytes {
		return "", fmt.Errorf("policy exceeds maximum size of %d bytes", maxPolicyFileBytes)
	}
	return string(raw), nil
}

func checkCleanFreshState(store *state.Store) error {
	if _, err := os.Lstat(filepath.Join(store.Dir, "enrollment.json")); err == nil {
		return errors.New("state directory already holds a staged enrollment; run `6net serve` to finish joining or `6net leave` to discard it before running `6net login`")
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if _, err := os.Lstat(filepath.Join(store.Dir, state.TSNetDir)); err == nil {
		return errors.New("state directory contains leftover tailscale state from an incomplete join; clear the leftover state (or use a fresh --state-dir) before running `6net login`")
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if store.HoldsMachine() {
		return errors.New("state directory already contains leftover device state; run `6net leave` (or clear the leftover state) before running `6net login`")
	}
	return nil
}

func cmdLogout(ctx context.Context, p sixnet.ProductConfig, accountsOriginFlag string, out, stderr io.Writer, deps accountDeps) error {
	// Validate any explicit origin override before loading state or touching
	// any system service.
	if explicit := strings.TrimSpace(accountsOriginFlag); explicit != "" {
		if _, err := accountscli.ResolveOrigin(explicit, "", ""); err != nil {
			return exitcodes.Wrap(exitcodes.Usage, err)
		}
	} else if envOrigin := strings.TrimSpace(os.Getenv(accountscli.EnvOrigin)); envOrigin != "" {
		if _, err := accountscli.ResolveOrigin("", envOrigin, ""); err != nil {
			return exitcodes.Wrap(exitcodes.Usage, err)
		}
	}

	authStore := &accountscli.AuthStore{Dir: p.StateDir}

	creds, err := authStore.Load()
	if errors.Is(err, accountscli.ErrNotLoggedIn) {
		if (&state.Store{Dir: p.StateDir}).HoldsMachine() {
			return errors.New("no saved account login found, but local device identity exists; nothing was removed (use `6net leave` to revoke a standalone device)")
		}
		fmt.Fprintln(out, "Already logged out.")
		return nil
	}
	if err != nil {
		return err
	}

	// There is a login here, and from this point the command asks the
	// account to end it and then deletes it. So the state directory is taken
	// now, on every path through what follows, and held open until the
	// command has finished with it: one that is a symbolic link, one that is
	// another account's, root asking or not, and one that others may write
	// in are each refused before the account has been asked anything. Found
	// afterwards, any of those would leave a login ended, or a device removed
	// from the account, with nothing here to show for it. A link earlier in
	// the path is followed.
	//
	// Everything the command then reads of the device, asks the machine's
	// service about, and deletes is the directory that was opened, and not
	// whatever its name leads to at the time (state.Hold), as it is for
	// `leave`: the identity, who else the device was given to, whether it was
	// revoked, and whether the service is this directory's.
	nodeStore, err := state.Hold(p.StateDir)
	if err != nil {
		return fmt.Errorf("%w. Nothing was removed, here or from your account", err)
	}
	defer nodeStore.Close()
	held := nodeStore.Directory()
	opened, err := nodeStore.Info()
	if err != nil {
		return fmt.Errorf("%w. Nothing was removed, here or from your account", err)
	}
	// The login is deleted from the directory that was checked, by way of it
	// and not by its name: the account may be a long time answering, and the
	// name may lead to somebody else's directory, and their login, by then.
	clearLogin := func() error { return authStore.ClearIn(held) }

	baseOrigin, err := accountscli.ResolveStoredOrigin(creds, accountsOriginFlag, os.Getenv(accountscli.EnvOrigin))
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}

	var localNodeID string
	var hasLocalNode bool
	switch node, err := nodeStore.LoadNode(); {
	case err == nil:
		localNodeID = node.NodeID
		hasLocalNode = true
	case state.IsNotEnrolled(err):
	default:
		return err
	}

	client := newAccountsClient(baseOrigin, creds.Token, deps)

	// Unbound CLI token with no local device identity: only end the token.
	if !hasLocalNode && creds.NodeID == "" {
		if err := client.EndToken(ctx); err != nil {
			return fmt.Errorf("could not confirm logout with accounts service; local credentials were kept: %w", err)
		}
		if err := clearLogin(); err != nil {
			return err
		}
		fmt.Fprintln(out, "Logged out. Local CLI token was deleted.")
		return nil
	}

	// What becomes of the installed service is settled before the account is
	// asked for anything. The account's answer cannot be taken back, so
	// whatever would stop this command afterwards is found now: a unit that
	// cannot be read, and a service to remove without being root. The service
	// is this machine's and may run another identity's directory, in which
	// case it is nothing to do with this logout and is left as it is. It is
	// asked about the directory that is open, by device and inode
	// (sixnet.Service.On), here and when it is removed.
	svc := sixnet.Service{Product: p, Output: stderr}.On(opened).Probing(nodeStore.Free)
	supervised := false
	if hasLocalNode {
		if supervised, err = deps.serviceSupervises(svc); err != nil {
			return fmt.Errorf("%w. Nothing was removed, here or from your account", err)
		}
		if supervised && nodeStore.OnlyLogin(localNodeID) && !deps.root() {
			return errors.New("the installed service runs on this state directory, and logging out removes it, which needs root. Nothing was removed, here or from your account. Run `sudo 6net logout`")
		}
	}

	// The directory's lock is taken before the account is asked, wherever
	// this command is the one that takes it. The account's answer cannot be
	// taken back, so a directory something else is running the device on is
	// found busy now, with nothing removed anywhere, and not after the
	// account has removed the device, which left a device gone from the
	// account and its key kept. The lock is then held until the command ends.
	//
	// It is taken here only by a logout that goes on to delete the key
	// (OnlyLogin): one that keeps the key deletes the login and nothing
	// else, and does that beside a running daemon as it always has. And it
	// is not taken here where the installed service runs this directory:
	// the service's daemon is what holds it, and the service is stopped
	// only once the account has answered, so the lock is taken after that.
	// What is asked there is whether another program than the service is
	// known to have the directory, which stopping the service would not free
	// (sixnet.Service.CheckTakeable). Where that is not known the logout
	// goes on, and the lock is asked at the end.
	locked, asked := false, false
	if hasLocalNode && nodeStore.OnlyLogin(localNodeID) {
		if supervised {
			asked = true
			if err = deps.serviceTakeable(ctx, svc); !errors.Is(err, state.ErrBusy) {
				err = nil
			}
		} else {
			err = nodeStore.Lock()
		}
		if err != nil {
			if creds.RemovedNodeID == localNodeID {
				again := "to finish"
				if errors.Is(err, state.ErrBusy) {
					again = "once that other program has stopped"
				}
				return fmt.Errorf("%w. Your account removed this device when logout was last run, and nothing was removed on this machine. Run `6net logout` again %s", err, again)
			}
			return fmt.Errorf("%w. Nothing was removed, here or from your account", err)
		}
		locked = !supervised
	}

	// Confirm removal with the accounts service BEFORE uninstalling any system
	// service or deleting local node keys.
	var resp accountscli.RemoveDeviceResponse
	if hasLocalNode && creds.RemovedNodeID == localNodeID {
		// An earlier logout was told by the account that this device is
		// removed, and stopped before it had finished here. The login ended
		// with the device, so the account cannot be asked again, and need not
		// be.
		resp = accountscli.RemoveDeviceResponse{Removed: localNodeID, InForce: true}
		fmt.Fprintln(out, "Your account removed this device when logout was last run. Finishing here.")
	} else if resp, err = client.RemoveDevice(ctx); err != nil {
		var refused *accountscli.APIError
		if !errors.As(err, &refused) || refused.StatusCode != http.StatusUnauthorized {
			return fmt.Errorf("could not confirm device removal with accounts service; local credentials and device keys were kept: %w", err)
		}
		// The saved login is over: the account does not know its token. That
		// happens when the device was removed, by an earlier logout or on the
		// account's devices page, and also when the token ended by itself for
		// want of use, with the device still the account's and still on 6net.
		// Which it is cannot be asked.
		switch {
		case !hasLocalNode:
			// No device here for the login to be about.
			if err := clearLogin(); err != nil {
				return err
			}
			fmt.Fprintln(out, "Logged out. The saved login had already ended, and was deleted.")
			return nil
		case !revoked(nodeStore):
			return fmt.Errorf("the saved login has already ended, so your account cannot be asked to remove this device (%s). Nothing was removed.\n"+
				"`6net login` signs this machine in again, and `6net logout` then removes it from your account.\n"+
				"`sudo 6net leave` removes it from 6net everywhere and deletes its key", terminal.Text(localNodeID))
		}
		// This machine's own daemon was told the device is revoked, which
		// leaves nobody holding it: there is nothing left to ask the account.
		resp = accountscli.RemoveDeviceResponse{Removed: localNodeID, InForce: true}
		fmt.Fprintln(out, "The saved login had already ended, and this device has been revoked. Finishing here.")
	}

	// Written down before anything else is done here, so that a logout that
	// is stopped after this point can be run again and finish.
	if hasLocalNode && resp.Removed == localNodeID && creds.RemovedNodeID != localNodeID {
		creds.RemovedNodeID = localNodeID
		// Written into the directory that was checked before the account was
		// asked, by way of it and not by its name: the account may have been
		// a long time answering, and the name may lead somewhere else by now.
		// Unwritten, a logout that is stopped is one with a login that has
		// ended and nothing written down, which is handled above.
		_ = authStore.SaveIn(held, creds)
	}
	// What is done to the device from here on is done in the directory that
	// is open. A name that has come to lead to another directory is not
	// followed there, and the directory that is open is not emptied under a
	// name that no longer leads to it.
	if hasLocalNode && !state.SameDir(held, p.StateDir) {
		if resp.Removed != "" {
			return fmt.Errorf("the state directory, %s, was replaced by another while your account was being asked. Your account removed device %s, and nothing was removed on this machine. Run `6net logout` again on the directory that holds the device", p.StateDir, terminal.Text(resp.Removed))
		}
		return fmt.Errorf("the state directory, %s, was replaced by another while your account was being asked. Nothing was removed on this machine. Run `6net logout` again", p.StateDir)
	}

	// Only uninstall the system service and clear local node state when the
	// server explicitly confirms removal of THIS machine's local node ID.
	if resp.Removed == "" || !hasLocalNode || resp.Removed != localNodeID {
		if err := clearLogin(); err != nil {
			return err
		}
		switch {
		case resp.Removed == "" && hasLocalNode:
			fmt.Fprintf(out, "Logged out. Local CLI token was deleted, but this device (%s) was not bound to the token and was not removed.\n", terminal.Text(localNodeID))
		case resp.Removed == "":
			fmt.Fprintln(out, "Logged out. Local CLI token was deleted; no device was removed.")
		case hasLocalNode:
			fmt.Fprintf(out, "Logged out. Local CLI token was deleted and account device %s was removed, but this machine's local device (%s) did not match and was kept.\n", terminal.Text(resp.Removed), terminal.Text(localNodeID))
		default:
			fmt.Fprintf(out, "Logged out. Account device %s was removed and local CLI token was deleted.\n", terminal.Text(resp.Removed))
			if !resp.InForce {
				fmt.Fprintln(out, "Removal is taking effect.")
			}
		}
		return nil
	}

	// The account has let go of this machine. Whether the machine itself goes
	// depends on who else has it, and only this machine's own record can say:
	// the key is deleted only when that record says, positively, that 6net's
	// accounts are all it was ever given to. A machine joined before the
	// record existed, or one whose record cannot be read, may be another
	// organisation's too, and deleting its key would take it from them.
	const kept = "Logged out. This machine was removed from your account's organizations and the local CLI token was deleted.\n" +
		"Its key was kept, because it may also belong to an organization that added it another way, and it stays on 6net for that one.\n" +
		"`sudo 6net leave` removes this machine from 6net everywhere."
	if !nodeStore.OnlyLogin(localNodeID) {
		if err := clearLogin(); err != nil {
			return err
		}
		fmt.Fprintln(out, kept)
		return nil
	}

	stopped := false
	// resolver is the service removed and the system's resolver not put
	// back after it. The logout goes on to delete the key and the login,
	// and ends with it (finish).
	var resolver *sixnet.ResolverError
	finish := func(err error) error {
		switch {
		case resolver == nil:
			return err
		case err == nil:
			return resolver
		}
		return fmt.Errorf("%w\nAnd %w", err, resolver)
	}
	if supervised {
		// A logout that began as one that keeps the key did not ask who has the
		// directory. The record may have changed since: a daemon takes back what it
		// wrote down of an enrolment that was then refused (state.Store.DropClaim).
		if !asked {
			if err := deps.serviceTakeable(ctx, svc); errors.Is(err, state.ErrBusy) {
				return fmt.Errorf("%w. Device %s was removed from your account, and nothing was removed on this machine. Run `6net logout` again once that other program has stopped", err, terminal.Text(resp.Removed))
			}
		}
		if err := deps.uninstallService(ctx, svc); err != nil && !errors.As(err, &resolver) {
			return fmt.Errorf("device %s was removed from your account, but uninstalling the system service failed: %w. Run `6net logout` again to finish", terminal.Text(resp.Removed), err)
		}
		stopped = true
	} else if deps.serviceInstalled(svc) {
		fmt.Fprintln(stderr, "The installed service runs on another state directory, and is left as it is.")
	}

	// The directory that was opened is locked, where it was not before the
	// account was asked, and emptied through what was opened. Its name is asked about first: a name that has come to lead to
	// another directory, while the service was being stopped, is not followed
	// there, and the directory that is held is not emptied under a name that
	// no longer leads to it.
	keptAfterAll := false
	if err := func(store *state.Store) error {
		if !locked {
			if err := store.Lock(); err != nil {
				return err
			}
		}
		if err := store.Held(); err != nil {
			was := ""
			if stopped {
				was = " The system service was removed."
			}
			return fmt.Errorf("%w, as the system service was being seen to. Your account removed device %s.%s The device's key and the login were kept, in the directory this command opened. Run `6net logout` again on the directory that holds the device", err, terminal.Text(resp.Removed), was)
		}
		if cur, loadErr := store.LoadNode(); loadErr == nil && cur.NodeID != resp.Removed {
			return clearLogin()
		}
		// Asked again now that nothing else can be writing the record: a
		// daemon may have been adding this machine to an organization while
		// the question was first asked.
		if !store.OnlyLogin(resp.Removed) {
			keptAfterAll = true
			return clearLogin()
		}
		if err := store.ClearIdentity(); err != nil {
			return err
		}
		if err := store.ClearEnrollment(); err != nil {
			return err
		}
		return clearLogin()
	}(nodeStore); err != nil {
		return finish(err)
	}
	if keptAfterAll {
		fmt.Fprintln(out, kept)
		if stopped {
			fmt.Fprintln(out, "The system service was removed before that was known. Run `sudo 6net install` to start it again.")
		}
		return finish(nil)
	}

	fmt.Fprintln(out, "Logged out. This device has been removed from all organizations and local credentials were deleted.")
	if !resp.InForce {
		fmt.Fprintln(out, "Removal is taking effect.")
	}
	return finish(nil)
}

// revoked reports whether this machine's own daemon wrote down that the device
// was revoked. A revoked device is nobody's.
func revoked(store *state.Store) bool {
	last, err := store.LoadStatus()
	return err == nil && last.State == state.StateRevoked
}

func formatAccountName(a accountscli.AccountInfo) string {
	if a.Email != "" {
		return terminal.Text(a.Email)
	}
	if a.Label != "" {
		return terminal.Text(a.Label)
	}
	return terminal.Text(a.ID)
}

func exclusiveStateDir(dir string, fn func(*state.Store) error) error {
	return state.Exclusive(dir, fn)
}

// sayTo prints each thing it is told on a line of its own.
func sayTo(w io.Writer) func(string, ...any) {
	return func(format string, args ...any) { fmt.Fprintln(w, terminal.Text(fmt.Sprintf(format, args...))) }
}

// joinOnce is enroll.Join, where a test can stand in for it.
var joinOnce = enroll.Join

func defaultJoinAndExchange(ctx context.Context, env enroll.Env, store *state.Store, stderr io.Writer) (state.Node, error) {
	debug := os.Getenv(env.Product.Resolve().NetDebugEnv) == "1"
	logger := log.New(stderr, "6net: ", log.LstdFlags)
	logf := func(format string, args ...any) {
		if debug {
			logger.Printf("overlay: "+strings.TrimSuffix(format, "\n"), args...)
		}
	}

	tsNode, addresses, err := joinOnce(ctx, env, logf)
	if err != nil {
		return state.Node{}, err
	}
	defer tsNode.Close()

	// A wait for the network to name its gateway is said to the person, who sees
	// nothing else meanwhile. It ends when the gateway is named, when they stop
	// the command, or when the enrollment runs out.
	ctx = enroll.WithGatewayWait(ctx, enroll.GatewayWait{Say: sayTo(stderr)})
	base, httpClient, err := enroll.Mothership(ctx, &env, state.Node{}, tsNode, addresses)
	if err != nil {
		return state.Node{}, err
	}
	defer httpClient.CloseIdleConnections()

	return enroll.Exchange(enroll.WithLog(ctx, logf), httpClient.Client(), base, env, store)
}

// isTerminalReader reports whether r is a terminal: a file the kernel answers
// a terminal's question for. A character device is not enough. /dev/null is
// one, and nobody is sitting at it.
func isTerminalReader(r io.Reader) bool {
	f, ok := r.(*os.File)
	if !ok {
		return false
	}
	_, err := unix.IoctlGetTermios(int(f.Fd()), ioctlGetTermios)
	return err == nil
}

// hungUp reports whether the terminal r is has gone: its window closed, or the
// connection it came over was lost.
func hungUp(r io.Reader) bool {
	f, ok := r.(*os.File)
	if !ok {
		return false
	}
	// macOS says so only to a question about input.
	fds := []unix.PollFd{{Fd: int32(f.Fd()), Events: unix.POLLIN}}
	n, err := unix.Poll(fds, 0)
	return err == nil && n == 1 && fds[0].Revents&unix.POLLHUP != 0
}

func defaultOpenBrowser(targetURL string) error {
	if os.Getenv("SSH_CONNECTION") != "" || os.Getenv("SSH_TTY") != "" || os.Getenv("SSH_CLIENT") != "" {
		return nil
	}
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "darwin":
		cmd = exec.Command("open", targetURL)
	case "linux":
		if os.Getenv("DISPLAY") == "" && os.Getenv("WAYLAND_DISPLAY") == "" {
			return nil
		}
		cmd = exec.Command("xdg-open", targetURL)
	default:
		return nil
	}
	return cmd.Start()
}

// parseInterspersed parses flags mixed with positional arguments (e.g.
// `6net share 22 --org acme --kind ssh`), without echoing unknown flag text.
func parseInterspersed(f *flag.FlagSet, args []string) ([]string, error) {
	type boolFlag interface {
		IsBoolFlag() bool
	}
	var positional []string
	for i := 0; i < len(args); {
		arg := args[i]
		if arg == "--" {
			positional = append(positional, args[i+1:]...)
			break
		}
		if len(arg) < 2 || arg[0] != '-' {
			positional = append(positional, arg)
			i++
			continue
		}
		var name string
		if strings.HasPrefix(arg, "--") {
			name = arg[2:]
		} else {
			name = arg[1:]
		}
		hasEq := false
		if eq := strings.IndexByte(name, '='); eq >= 0 {
			name = name[:eq]
			hasEq = true
		}
		if name == "h" || name == "help" {
			if err := f.Parse(args[i : i+1]); err != nil {
				return nil, err
			}
			i++
			continue
		}
		fl := f.Lookup(name)
		if fl == nil {
			return nil, errors.New("unknown flag")
		}
		isBool := false
		if bf, ok := fl.Value.(boolFlag); ok && bf.IsBoolFlag() {
			isBool = true
		}
		end := i + 1
		if !isBool && !hasEq {
			if end >= len(args) {
				return nil, errors.New("missing flag value")
			}
			end = i + 2
		}
		if err := f.Parse(args[i:end]); err != nil {
			return nil, err
		}
		i = end
	}
	return positional, nil
}
