package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os/signal"
	"syscall"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/terminal"
	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/supervise"
)

// installService installs the machine's service. A test stands in one that
// answers as the library does.
//
// Stopping the daemon can end the session this command was typed in, when that
// session arrives over the overlay, and the install has the service to start
// after it. So neither a hangup nor a closed pipe ends it, as with an uninstall
// (uninstallService).
var installService = func(ctx context.Context, svc sixnet.Service, placeBinary string) error {
	signal.Ignore(syscall.SIGHUP, syscall.SIGPIPE)
	return svc.Install(ctx, placeBinary)
}

// install is `6net install`. A device that the service user has kept until now
// names its own control server, and root's daemon takes what that server says of
// the network for true. So where nobody has said which to expect, the install is
// refused, and here the person is asked at a terminal and the install is run again
// with the address they agreed to. Off a terminal the answer is a refusal that
// names the flag.
func (d accountDeps) install(ctx context.Context, in io.Reader, prompt io.Writer, svc sixnet.Service, placeBinary string) error {
	err := installService(ctx, svc, placeBinary)
	var unconfirmed *supervise.UnconfirmedHeadError
	if !errors.As(err, &unconfirmed) || unconfirmed.Late {
		return installSays(err)
	}
	if unconfirmed.Expected != "" {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}
	dir, head, account := terminal.Text(unconfirmed.StateDir), terminal.Text(unconfirmed.HeadURL), svc.Product.Resolve().ServiceUser
	what := "The enrollment in " + dir
	if unconfirmed.NodeID != "" {
		what = fmt.Sprintf("The device in %s, node %s,", dir, terminal.Text(unconfirmed.NodeID))
	}
	if d.IsTerminal == nil || !d.IsTerminal(in) {
		return exitcodes.Wrap(exitcodes.Usage, &installRefused{cause: err, said: fmt.Sprintf(
			"%s has been kept by the %s account until now, and names %s as its control server. "+
				"There is no terminal to ask on whether that is the one this machine's network uses, and nothing was changed. "+
				"Ask your admin for the address, and run `sudo 6net install` again with --expect-head and that address",
			what, account, head)})
	}
	fmt.Fprintf(prompt, "%s has been kept by the %s account until now.\n  control server  %s\n", what, account, head)
	fmt.Fprint(prompt, "Your admin can confirm the address. It is also the `head` line of `sudo 6net status` on another device of the same network.\n")
	if err := d.consent(ctx, in, prompt, false, "Run this device as root on that control server?"); err != nil {
		return fmt.Errorf("%w, and nothing was changed", err)
	}
	svc.ExpectHeadURL = unconfirmed.HeadURL
	return installSays(installService(ctx, svc, placeBinary))
}

// installSays words what an install ended with for somebody who typed
// `6net install`.
//
// One refusal is the library's to make and this command's to word: an install
// that would replace the identity the machine holds
// (supervise.WouldReplaceError). The library says what it was not told to do.
// `6net install` has no way to tell it: it stages nothing out of the
// environment or a person's directory, so it has no flag for it, and a
// sentence that named one would send its reader to something they do not
// have. What they do have is `leave` and `logout`, which end the device this
// machine is, and time: the enrollment that is in the way runs out, and the
// same install is then a reinstall that keeps the device.
//
// The enrollment is said to be one that has not run out, which is what was
// read of it. Whether it was used is not known here: a daemon that was
// stopped between exchanging it and clearing it leaves it beside the
// identity it bought.
//
// Where it is known, the library says that instead, and this command words
// that too (supervise.UsedEnrollmentError): the daemon's record of how its
// identity came to be held names the enrollment. There is nothing to wait
// for then, and the copy is deleted.
//
// A third it adds to: a binary another account could replace
// (supervise.ErrUntrustedBinary). The library names the way round it that
// every program has, a copy root owns, and this command has `6net join` too.
//
// Each refusal it words is made by reading, before anything is written or
// stopped, so "nothing was changed" is true of the unit and the directory
// both. Every other error is returned as it is, the library's refusals after
// the daemon was stopped (Late) among them.
func installSays(err error) error {
	var used *supervise.UsedEnrollmentError
	if errors.As(err, &used) && used.Copy != "" && !used.Late {
		beside := "the enrollment that identity was claimed with, which is used up"
		if used.Uncertain {
			beside = "an enrollment that may have been presented for that identity, and may be used up: whether the control plane took it was not recorded"
		}
		return &installRefused{cause: err, said: fmt.Sprintf(
			"%s holds the identity of this device, node %s, and %s (%s). "+
				"A daemon that is stopped between joining and removing its enrollment leaves both. "+
				"`6net install` does not put that enrollment in the device's place, and nothing was changed.\n"+
				"To keep it as the device it is, delete %s and run `sudo 6net install` again.\n"+
				"To make this machine a new device, run `sudo 6net leave` first (or `6net logout`, for a device `6net login` added), "+
				"then enroll it again and run `sudo 6net install`.",
			used.StateDir, terminal.Text(used.NodeID), beside, terminal.Text(used.EnrollmentID), used.Copy)}
	}
	// The install is done, and its daemon is not running: a code of its own.
	var kept *supervise.KeptOutError
	if errors.As(err, &kept) {
		return exitcodes.Wrap(exitcodes.NotRunning, err)
	}
	if errors.Is(err, supervise.ErrUntrustedBinary) {
		return &installRefused{cause: err, said: err.Error() + ", or use `6net join` instead"}
	}
	var would *supervise.WouldReplaceError
	if !errors.As(err, &would) || would.Late {
		return err
	}
	keep := "To keep it as the device it is, run `sudo 6net install` again once that enrollment has run out."
	if would.ExpiresAt != "" {
		keep = fmt.Sprintf("To keep it as the device it is, run `sudo 6net install` again after %s, when that enrollment has run out.", terminal.Text(would.ExpiresAt))
	}
	return &installRefused{cause: err, said: fmt.Sprintf(
		"%s holds the identity of this device, node %s, and an enrollment that has not run out as well. "+
			"`6net install` does not replace a device's identity, and nothing was changed.\n"+
			"To make this machine a new device, run `sudo 6net leave` first (or `6net logout`, for a device `6net login` added), "+
			"then enroll it again and run `sudo 6net install`.\n%s",
		would.StateDir, terminal.Text(would.NodeID), keep)}
}

// installRefused says a refusal in this command's words and is still the
// refusal it was (errors.As), with whatever exit code that carried.
type installRefused struct {
	cause error
	said  string
}

func (e *installRefused) Error() string { return e.said }
func (e *installRefused) Unwrap() error { return e.cause }
