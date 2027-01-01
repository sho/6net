package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"

	"github.com/sho/6net/client/internal/advert"
	"github.com/sho/6net/client/internal/selfupdate"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/internal/version"
	"github.com/sho/6net/client/sixnet"
)

// Updates: status says when the control plane advertises a newer release,
// `6net update --check` asks the release's signed manifest whether that is
// so, and `6net update` installs it. Nothing is installed without a person
// running that command, and a build with no release key installs nothing.

// updateEnv set to "off" silences the notice that a newer release exists.
// It does not silence "update required": that is the control plane saying it
// will stop supporting this version, which is not a thing to learn late.
const updateEnv = "SIXNET_UPDATE"

func updatesOff() bool { return os.Getenv(updateEnv) == "off" }

// releaseVerifier is what this build verifies a release with, and returns nil
// for a build with no release key. A variable so a test can stand in a key
// made for the test.
var releaseVerifier = selfupdate.Compiled

// releaseHTTP is the client a release is fetched with. Nil is the checker's
// own, which connects only to public addresses; a test stands in one that
// reaches its server. Nothing a person can set changes it.
var releaseHTTP *http.Client

// updateNotice is the lines `6net status` adds about an update, and empty
// when there is nothing to say. They are their own block after everything
// else status prints.
func updateNotice(status sixnet.Status) string {
	notice := selfupdate.Assess(version.Connector, status.Update)
	off := updatesOff()
	// What installed this client is asked only when there is a line to put
	// the answer in: asking can mean running the machine's package manager.
	how := ""
	if notice.Required || (notice.Available && !off) {
		how = howToUpdate(notice, releaseVerifier() != nil)
	}
	return unconfirmedNotice() + renderUpdateNotice(notice, off, how)
}

// unconfirmedNotice is what status says when this binary was put here by an
// update that never saw the daemon come up on it: one that is still running,
// or one the machine went down under. `6net update` finishes it or takes it
// back, or changes nothing and says what stands in the way: a service that is
// not running, or a state directory its daemon would refuse (serviceStarts). It
// is said whatever SIXNET_UPDATE is: it is about this machine, not about a
// release.
func unconfirmedNotice() string {
	self, err := host.self()
	if err != nil {
		return ""
	}
	record, err := selfupdate.ReadPending(self)
	if err != nil || record.To != version.Connector {
		return ""
	}
	return fmt.Sprintf("\nupdate not confirmed\n"+
		"  this is %s, put here at %s by an update from %s that has not seen the daemon come up on it\n"+
		"  unless that update is still running, run: sudo 6net update\n"+
		"  it confirms %s, puts %s back, or says what to do first\n",
		record.To, record.Started.UTC().Format("2006-01-02 15:04 UTC"), record.From, record.To, record.From)
}

func renderUpdateNotice(notice selfupdate.Notice, off bool, how string) string {
	var title, what string
	switch {
	case notice.Required:
		title, what = "update required", required(notice)
	case notice.Available && !off:
		title, what = "update", available(notice)
	default:
		return ""
	}
	return fmt.Sprintf("\n%s\n  %s\n  %s\n", title, what, how)
}

func required(notice selfupdate.Notice) string {
	return fmt.Sprintf("this is %s and the control plane supports %s and newer", notice.Running, notice.Min)
}

func available(notice selfupdate.Notice) string {
	return fmt.Sprintf("%s is available and this is %s", notice.Latest, notice.Running)
}

// howToUpdate names what a person does next, which depends on what put this
// binary here: a package or an image is upgraded by whatever installed it.
func howToUpdate(notice selfupdate.Notice, canVerify bool) string {
	release := "a newer release"
	if notice.Available {
		release = notice.Latest
	}
	if self, err := host.self(); err == nil {
		switch by, err := selfupdate.ManagedBy(self, host.marker, host.owner); {
		case err != nil:
			return "what installed this client cannot be told, so install " + release + " the way this one was installed"
		case by != "":
			return managedCommand(by, notice.Latest)
		}
	}
	if canVerify {
		return "install it with: sudo 6net update"
	}
	return "this build cannot verify updates: install " + release + " the way this one was installed"
}

// managedCommand is how a client that something else installed is upgraded.
// latest is the release to name, and may be empty.
//
// The line is one a person may paste into a root shell, so a version that is
// not one by the grammar is not put in it, wherever it came from.
func managedCommand(by, latest string) string {
	if !version.Valid(latest) {
		latest = "<version>"
	}
	switch by {
	case selfupdate.ByDeb:
		return fmt.Sprintf("install the release's package: sudo dpkg -i 6net_%s_linux_%s.deb", latest, runtime.GOARCH)
	case selfupdate.ByRPM:
		return fmt.Sprintf("install the release's package: sudo rpm -U 6net_%s_linux_%s.rpm", latest, runtime.GOARCH)
	case selfupdate.ByImage:
		return fmt.Sprintf("pull ghcr.io/sho/6net:%s and recreate the container", latest)
	default:
		return "upgrade it with Homebrew: brew upgrade sixnet"
	}
}

// updateHost is what `6net update` asks of the machine it runs on. A test
// stands in each part.
type updateHost struct {
	// self is this binary, with its symlinks resolved.
	self func() (string, error)
	// marker is where a package or an image says it installed the client.
	marker string
	// owner asks the machine's package manager whether a package owns a file.
	owner func(path string) (string, error)
	euid  func() int
	// trusted refuses a binary root should not replace where it stands.
	trusted func(binary string) error
	// installed says whether the service's unit is on this machine.
	installed func(sixnet.ProductConfig) bool
	// runs says whether that unit starts binary against the product's state
	// directory.
	runs func(p sixnet.ProductConfig, binary string) error
	// starts is the error that unit's daemon would refuse its state directory
	// with if it were started now.
	starts func(p sixnet.ProductConfig) error
	// service is the installed service, to restart and to watch come up.
	service func(p sixnet.ProductConfig, out io.Writer) selfupdate.Service
}

var host = updateHost{
	self: func() (string, error) {
		exe, err := os.Executable()
		if err != nil {
			return "", err
		}
		return filepath.EvalSymlinks(exe)
	},
	marker: selfupdate.MarkerPath,
	owner:  selfupdate.PackageOwner(supervise.Tool),
	euid:   os.Geteuid,
	// Root downloads a binary into the directory of the one it replaces, and
	// runs it there once before the swap. In a directory another account can
	// write, that account could put its own file in the way, and a binary
	// another account owns or can write is that account's to change under
	// root. So root updates only a binary `6net install` would have accepted
	// for a root daemon: a regular file that is root's and writable by nobody
	// else, in directories of which the same is true all the way up.
	trusted: func(binary string) error {
		if os.Geteuid() != 0 {
			return nil
		}
		if err := supervise.CheckBinary(binary); err != nil {
			return fmt.Errorf("root does not update a binary another account could replace: %w", err)
		}
		return nil
	},
	installed: func(p sixnet.ProductConfig) bool {
		return supervise.UnitInstalled(runtime.GOOS, "/", p.Resolve().Label)
	},
	runs: func(p sixnet.ProductConfig, binary string) error {
		if !supervise.UnitRuns(runtime.GOOS, "/", p.Resolve().Label, binary) {
			return fmt.Errorf("the installed 6net service runs another binary than this one (%s): "+
				"run update with the binary the service runs", binary)
		}
		if owns, err := supervise.OwnsState(supervise.Options{Product: p}); err != nil || !owns {
			return errors.New("the installed 6net service uses a different state directory, specify its --state-dir")
		}
		return nil
	},
	starts: serviceStarts,
	service: func(p sixnet.ProductConfig, out io.Writer) selfupdate.Service {
		return supervised{
			options: supervise.Options{Product: p, Out: out},
			runner:  supervise.Exec{Stderr: out},
			store:   &state.Store{Dir: p.StateDir},
			starts:  func() error { return serviceStarts(p) },
		}
	},
}

// serviceStarts asks the daemon's own look at its state directory of the
// installed service's (supervise.CheckStart), which has an interface or not as
// its unit says. It takes nothing and writes nothing, so the daemon runs on
// meanwhile.
func serviceStarts(p sixnet.ProductConfig) error {
	return supervise.CheckStart(supervise.Options{
		Product:   p,
		Interface: supervise.UnitIsInterface(runtime.GOOS, unitRoot, p.Resolve().Label),
	})
}

// unitRoot is where the supervisor's directories are, for serviceStarts. A test
// stands in a directory of its own.
var unitRoot = "/"

// supervised is the installed service as the updater sees it.
type supervised struct {
	options supervise.Options
	runner  supervise.Runner
	store   *state.Store
	// starts is the error the daemon would refuse its state directory with.
	// Nil is a service that is not asked.
	starts func() error
	// sustain is how long the daemon must stay up; zero is the updater's own.
	sustain time.Duration
}

func (s supervised) Stopped(ctx context.Context) (bool, error) {
	service, err := supervise.State(ctx, s.options, s.runner)
	return service.Stopped, err
}

func (s supervised) Instance(ctx context.Context) string {
	service, err := supervise.State(ctx, s.options, s.runner)
	if err != nil || !service.Running {
		return ""
	}
	return service.Instance
}

func (s supervised) Restart(ctx context.Context) error {
	return supervise.Restart(ctx, s.options, s.runner)
}

func (s supervised) RestartCommand() string { return supervise.RestartCommand(s.options) }

// Healthy waits for the restarted daemon to show it runs the version and goes
// on running it: its status, twice, a heartbeat apart, from one process the
// supervisor says is running throughout. While it waits it asks, every few
// seconds, whether the supervisor has given up spawning the daemon, which
// launchd can do to a job whose binary was replaced under it; restarting
// such a job once is what brings it back, and is tried before the update is
// called a failure. A daemon that did not come up because it refuses its state
// directory is said to, with what to do: the status is no place to read that,
// since a daemon that refuses writes none.
func (s supervised) Healthy(ctx context.Context, version string, since time.Time) error {
	looks, recovered := 0, false
	err := selfupdate.AwaitHealthy(ctx, selfupdate.Watch{
		Store:   s.store,
		Sustain: s.sustain,
		Instance: func(ctx context.Context) (string, bool) {
			service, err := supervise.State(ctx, s.options, s.runner)
			return service.Instance, err == nil && service.Running
		},
		Each: func() {
			looks++
			if recovered || looks%6 != 0 || !supervise.Wedged(ctx, s.options, s.runner) {
				return
			}
			recovered = true
			supervise.Restart(ctx, s.options, s.runner)
		},
	}, version, since)
	if err == nil || s.starts == nil {
		return err
	}
	if refused := s.starts(); refused != nil {
		return fmt.Errorf("%w. It refuses its state directory: %w", err, refused)
	}
	return err
}

// update is `6net update`. With --check it reports and changes nothing.
//
// Whatever it fails with is shown escaped: an error can carry a server's
// words, and a server does not get to move the cursor of whoever reads them.
func update(ctx context.Context, out io.Writer, p sixnet.ProductConfig, c sixnet.Client, check, pre bool) (err error) {
	defer func() { err = advert.Shown(err) }()
	verify := releaseVerifier()
	if !check {
		return install(ctx, out, p, c, verify, pre)
	}
	status, err := c.Status()
	if err != nil {
		return err
	}
	if updatesOff() {
		// Off asks nobody anything, and still says what status says.
		if notice := selfupdate.Assess(version.Connector, status.Update); notice.Required {
			fmt.Fprintf(out, "update required: %s\n", required(notice))
		}
		_, err := fmt.Fprintf(out, "update checks are switched off (%s=off)\n", updateEnv)
		return err
	}
	if status.Update == nil {
		reason := "the control plane advertises no update"
		switch status.State {
		case sixnet.StateLive:
		case sixnet.StateStopped:
			reason = "the daemon is not running, and what it last wrote down advertises no update"
		default:
			reason = "the daemon has written no status, so what the control plane advertises is not known"
		}
		_, err := fmt.Fprintf(out, "6net %s: %s\n", version.Connector, reason)
		return err
	}

	notice, err := selfupdate.Checker{Verify: verify, HTTP: releaseHTTP}.Check(ctx, version.Connector, status.Update)
	if err != nil {
		return err
	}
	_, err = io.WriteString(out, renderCheck(notice, verify != nil, status.Update.ManifestURL))
	return err
}

// renderCheck is what `6net update --check` prints: what is known, then how
// far it can be trusted.
func renderCheck(notice selfupdate.Notice, canVerify bool, manifestURL string) string {
	var b strings.Builder
	if notice.Required {
		fmt.Fprintf(&b, "update required: %s\n", required(notice))
	}
	_, release := version.Compare(notice.Running, notice.Running)
	switch {
	case notice.Available:
		fmt.Fprintf(&b, "%s\n", available(notice))
	case notice.Latest == "":
		fmt.Fprintf(&b, "this is %s and the control plane names no newer release\n", notice.Running)
	case !release:
		fmt.Fprintf(&b, "this build (%s) is not a release, and the newest release is %s\n", notice.Running, notice.Latest)
	default:
		fmt.Fprintf(&b, "this is %s and the newest release is %s: nothing to install\n", notice.Running, notice.Latest)
	}
	switch {
	case notice.Verified:
		fmt.Fprintf(&b, "verified: the signed manifest at %s says so\n", manifestURL)
	case !canVerify:
		b.WriteString("unverified: this build cannot verify updates, so this is only what the control plane says\n")
	default:
		b.WriteString("unverified: the control plane named no manifest, so this is only what it says\n")
	}
	return b.String()
}

// install is `6net update` without --check: the act.
//
// Each refusal comes before anything is fetched, in the order a person can do
// something about it: a binary something else owns, a build that can verify
// nothing, an account that may not, a service this binary is not the one for, a
// state directory the daemon would not start on again. The last is asked before
// an update that was cut short is looked at too: that one also ends in a start,
// or has ended in one that was refused, and what puts the directory right is the
// install, which starts the daemon as well.
func install(ctx context.Context, out io.Writer, p sixnet.ProductConfig, c sixnet.Client, verify selfupdate.Verifier, pre bool) error {
	self, err := host.self()
	if err != nil {
		return fmt.Errorf("finding this binary: %w", err)
	}
	status, err := c.Status()
	if err != nil {
		return err
	}
	installed := host.installed(p)

	by, err := selfupdate.ManagedBy(self, host.marker, host.owner)
	if err != nil {
		return fmt.Errorf("%w. Nothing was changed: 6net update replaces only a client that no package, image or Homebrew installed", err)
	}
	if by != "" {
		latest := ""
		if status.Update != nil {
			latest = status.Update.LatestVersion
		}
		advice := fmt.Sprintf("%s was not installed by 6net update, and is not replaced by it. Nothing was changed. To update, %s",
			self, managedCommand(by, latest))
		if installed && by != selfupdate.ByImage {
			advice += ", then restart the service: " + supervise.RestartCommand(supervise.Options{Product: p})
		}
		return errors.New(advice)
	}
	if verify == nil {
		return selfupdate.ErrCannotVerify
	}
	if err := selfupdate.MayReplace(self, host.euid(), installed); err != nil {
		return err
	}
	if err := host.trusted(self); err != nil {
		return err
	}
	var service selfupdate.Service
	if installed {
		if err := host.runs(p, self); err != nil {
			return err
		}
		// A daemon that runs now may be one that would not start again, and
		// an update ends in a start.
		if err := host.starts(p); err != nil {
			return fmt.Errorf("nothing was updated, because the daemon would refuse its state directory when it is started again: %w", err)
		}
		service = host.service(p, out)
	}
	// With no manifest named there is nothing to install, and an update the
	// machine went down under is still finished or taken back.
	manifestURL := ""
	if status.Update != nil {
		manifestURL = status.Update.ManifestURL
	}

	// Restarting the daemon can end the session this command was typed in,
	// when that session arrives over the overlay. The update must still run to
	// its end, and to its rollback if it comes to that, so a hangup and a
	// closed terminal do not stop it. Interrupt and terminate still do, and
	// roll back.
	signal.Ignore(syscall.SIGHUP, syscall.SIGPIPE)

	installer := selfupdate.Installer{
		Checker: selfupdate.Checker{Verify: verify, HTTP: releaseHTTP},
		Binary:  self,
		Running: version.Connector,
		GOOS:    runtime.GOOS,
		GOARCH:  runtime.GOARCH,
		Pre:     pre,
		Service: service,
		Out:     out,
	}
	return installer.Install(ctx, manifestURL)
}
